package jm

import (
	"context"
	"crypto/rand"
	"slices"
	"sync"
	"unicode/utf8"

	"jmgo.invalid/jmgo"
)

// 站点只持有一份候选或关联身份。代次核对、使用和断开整体串行，公开读取不持锁。
type nativeAccount struct {
	sdk    *jmgo.Client
	linked []string

	mu      sync.Mutex
	session *jmgo.Session
	state   string
	epoch   string
}

func newNativeAccount(sdk *jmgo.Client) *nativeAccount {
	n := &nativeAccount{sdk: sdk, state: "unlinked", epoch: rand.Text(), linked: []string{"unlink", "favorites"}}
	for _, action := range []string{"checkin", "comment", "reply", "favorite", "unfavorite"} {
		if sdk.Allows(action) {
			n.linked = append(n.linked, action)
		}
	}
	return n
}

func (n *nativeAccount) login(ctx context.Context, username string, password []byte) error {
	n.mu.Lock()
	defer n.mu.Unlock()
	if n.session != nil {
		return ErrIdentity
	}
	session, err := n.sdk.Login(ctx, username, password)
	if err != nil {
		return nativeError(err)
	}
	n.session, n.state, n.epoch = session, "unlinked", rand.Text()
	return nil
}

func (n *nativeAccount) detach(state string) {
	if n.session != nil {
		n.session.Close()
	}
	n.session, n.state, n.epoch = nil, state, rand.Text()
}

// 复核时可能既失去身份又不能确认写入。撤销旧绑定，仍把本次操作标为未知。
func (n *nativeAccount) finish(err error) error {
	if err != nil && n.session != nil && n.session.Username() == "" {
		n.detach("expired")
	}
	return nativeError(err)
}

func (n *nativeAccount) snapshot() Status {
	s := Status{Enabled: true, State: n.state, Epoch: n.epoch, Capabilities: []string{}}
	if n.session != nil {
		s.Account = n.session.Username()
	}
	switch n.state {
	case "linked":
		s.Capabilities = slices.Clone(n.linked)
	case "expired":
		s.Capabilities = []string{"unlink"}
	case "unlinked":
		if n.session != nil {
			s.Capabilities = []string{"link"}
		}
	}
	return s
}

func (n *nativeAccount) localStatus() Status {
	n.mu.Lock()
	defer n.mu.Unlock()
	return n.snapshot()
}

func (n *nativeAccount) status(ctx context.Context) (Status, error) {
	n.mu.Lock()
	defer n.mu.Unlock()
	if n.session != nil {
		if err := n.finish(n.session.Verify(ctx)); err != nil && err != ErrIdentity {
			return Status{Enabled: true, State: "unavailable", Capabilities: []string{}}, err
		}
	}
	return n.snapshot(), nil
}

func (n *nativeAccount) action(ctx context.Context, a Action) (string, error) {
	n.mu.Lock()
	defer n.mu.Unlock()
	if !a.valid() || !utf8.ValidString(a.Text) {
		return "", ErrInvalid
	}
	if err := n.snapshot().allows(a.Action, a.Epoch); err != nil {
		return "", err
	}
	var err error
	switch a.Action {
	case "unlink":
		n.detach("unlinked")
	case "link":
		if err = n.session.Verify(ctx); err == nil {
			n.state, n.epoch = "linked", rand.Text()
		}
	case "checkin":
		err = n.session.Checkin(ctx)
	case "favorite", "unfavorite":
		err = n.session.SetFavorite(ctx, a.ID, a.Action == "favorite")
	case "comment", "reply":
		err = n.session.PostComment(ctx, a.ID, a.Text, a.ReplyTo)
	default:
		return "", ErrUnsupported
	}
	if err != nil {
		return "", n.finish(err)
	}
	return n.epoch, nil
}
