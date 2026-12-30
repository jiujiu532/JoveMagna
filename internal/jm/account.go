package jm

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/json"
	"net/url"
	"regexp"
	"slices"
	"strings"
	"time"
)

// Status 的 Epoch 仅供本站客户端检测身份变化，不是凭据，也不是提供方代次。
type Status struct {
	Enabled      bool     `json:"enabled"`
	State        string   `json:"state"`
	Account      string   `json:"account"`
	Epoch        string   `json:"epoch"`
	Capabilities []string `json:"capabilities"`
	CheckedIn    *bool    `json:"checked_in"`
}

type identity struct {
	state, account, remote string
}

var token = regexp.MustCompile(`^[A-Za-z0-9._:-]{1,128}$`)

func (c *Client) Status(ctx context.Context) Status {
	if !c.Enabled() {
		return Status{State: "disabled", Capabilities: []string{}}
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	s := c.statusLocked(ctx)
	if c.IsNative() && s.State == "linked" {
		checked, err := c.native.account.checkedIn(ctx, c.identity.remote)
		if err == ErrIdentity {
			return c.statusLocked(ctx)
		}
		s.CheckedIn = checked
	}
	return s
}

// 每次操作都核对提供方的真实身份。关联、断开、过期、服务重启都使旧客户端失效。
func (c *Client) statusLocked(ctx context.Context) Status {
	unavailable := Status{Enabled: true, State: "unavailable", Capabilities: []string{}}
	var s Status
	var err error
	localOnly := false
	if c.IsNative() {
		s, err = c.native.account.status(ctx)
		// 网络故障不能拦住本人撤销本机绑定，也不能让上次核实的身份继续在线操作。
		if err != nil {
			s = c.native.account.localStatus()
			if s.State != "linked" {
				return unavailable
			}
			localOnly, err = true, nil
		}
		s.Capabilities = append(s.Capabilities, "search", "popular", "latest", "category", "tag", "weekly", "ranking", "id", "detail", "chapters", "album")
		if c.native.media {
			s.Capabilities = append(s.Capabilities, "images")
		}
	} else {
		err = c.request(ctx, "/status", nil, nil, &s)
	}
	if err != nil || !token.MatchString(s.Epoch) || s.Capabilities == nil {
		return unavailable
	}
	s.Account = strings.TrimSpace(s.Account)
	switch s.State {
	case "linked":
		if s.Account == "" {
			return unavailable
		}
	case "unlinked", "expired":
		s.CheckedIn = nil
	default:
		return unavailable
	}
	id := identity{s.State, s.Account, s.Epoch}
	// 达到上限后换代而非淘汰单个操作号，避免旧投稿被当作新操作重放。
	if c.identity != id || len(c.attempts) >= 4096 {
		c.identity, c.epoch = id, rand.Text()
		c.attempts = make(map[string]attempt)
		c.previews = make(map[string]preview)
	}
	if localOnly {
		unavailable.Epoch, unavailable.Capabilities = c.epoch, []string{"unlink"}
		return unavailable
	}
	s.Enabled, s.Epoch = true, c.epoch
	s.Capabilities = labels(s.Capabilities)
	return s
}

func (s Status) allows(capability, epoch string) error {
	if s.State == "unavailable" {
		return ErrUnavailable
	}
	if s.Epoch != epoch {
		return ErrIdentity
	}
	switch capability {
	case "link":
		if s.State != "unlinked" && s.State != "expired" {
			return ErrIdentity
		}
	case "unlink":
		if s.State != "linked" && s.State != "expired" {
			return ErrIdentity
		}
	default:
		if s.State != "linked" {
			return ErrIdentity
		}
	}
	if !slices.Contains(s.Capabilities, capability) {
		return ErrUnsupported
	}
	return nil
}

type Comment struct {
	ID            string `json:"id"`
	Author        string `json:"author"`
	Text          string `json:"text"`
	ReplyDisabled bool   `json:"reply_disabled,omitempty"`
}

type Album struct {
	Authors             []string  `json:"authors"`
	Characters          []string  `json:"characters"`
	Originals           []string  `json:"originals"`
	Tags                []string  `json:"tags"`
	Categories          []string  `json:"categories"`
	Favorited           *bool     `json:"favorited"`
	Comments            []Comment `json:"comments"`
	CommentsUnavailable bool      `json:"comments_unavailable,omitempty"`
}

func (c *Client) Album(ctx context.Context, id string) (Album, error) {
	id = number(id)
	if id == "" {
		return Album{}, ErrInvalid
	}
	var res struct {
		Album
		ID    string `json:"id"`
		Epoch string `json:"epoch"`
	}
	if c.IsNative() {
		a, err := c.native.detail(ctx, id)
		if err != nil {
			return Album{}, err
		}
		res.ID = a.ID
		res.Authors, res.Characters, res.Originals = a.Authors, a.Characters, a.Originals
		res.Tags, res.Categories = a.Tags, a.Categories
		res.Comments, err = c.native.account.comments(ctx, id)
		res.CommentsUnavailable = err != nil
		res.Favorited, res.Epoch = c.native.account.albumState(ctx, id)
	} else if err := c.request(ctx, "/album", url.Values{"id": {id}}, nil, &res); err != nil {
		return Album{}, err
	}
	if number(res.ID) != id {
		return Album{}, ErrUnavailable
	}
	res.Authors, res.Characters, res.Originals = labels(res.Authors), labels(res.Characters), labels(res.Originals)
	res.Tags, res.Categories = labels(res.Tags), labels(res.Categories)
	if res.Comments == nil {
		res.Comments = []Comment{}
	}
	for _, comment := range res.Comments {
		if !token.MatchString(comment.ID) || strings.TrimSpace(comment.Author) == "" || strings.TrimSpace(comment.Text) == "" {
			return Album{}, ErrUnavailable
		}
	}
	// 公共作者和标签不依赖账号；只要不能证明收藏状态属于本代账号，就保留未知。
	if res.Favorited != nil {
		c.mu.Lock()
		if c.statusLocked(ctx).State != "linked" || res.Epoch != c.identity.remote {
			res.Favorited = nil
		}
		c.mu.Unlock()
	}
	return res.Album, nil
}

type Action struct {
	Action      string `json:"action"`
	Epoch       string `json:"epoch"`
	OperationID string `json:"operation_id"`
	ID          string `json:"id,omitempty"`
	Text        string `json:"text,omitempty"`
	ReplyTo     string `json:"reply_to,omitempty"`
}

func (a *Action) valid() bool {
	if !token.MatchString(a.Epoch) || !token.MatchString(a.OperationID) {
		return false
	}
	switch a.Action {
	case "link", "unlink", "checkin":
		return a.ID == "" && a.Text == "" && a.ReplyTo == ""
	case "favorite", "unfavorite":
		a.ID = number(a.ID)
		return a.ID != "" && a.Text == "" && a.ReplyTo == ""
	case "comment", "reply":
		a.ID, a.Text = number(a.ID), strings.TrimSpace(a.Text)
		if a.ID == "" || a.Text == "" || len(a.Text) > 8192 {
			return false
		}
		if a.Action == "reply" {
			return token.MatchString(a.ReplyTo)
		}
		return a.ReplyTo == ""
	}
	return false
}

type attempt struct {
	digest [32]byte
	at     time.Time
	err    error
}

// Action 只处理已逐次确认的请求。相同操作号返回原结果（含未知），不会再次投稿。
func (c *Client) Action(ctx context.Context, a Action) error {
	if !c.Enabled() {
		return ErrDisabled
	}
	if !a.valid() {
		return ErrInvalid
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	var s Status
	if c.IsNative() && a.Action == "unlink" {
		// 断开仅销毁本地会话，先核对本站代次；账号锁内还会核对内部代次。
		s = Status{State: c.identity.state, Epoch: c.epoch, Capabilities: []string{"unlink"}}
	} else {
		s = c.statusLocked(ctx)
	}
	if err := s.allows(a.Action, a.Epoch); err != nil {
		return err
	}
	// 摘要只绑定动作和目标；不保存评论原文。即使双击产生了新操作号也不重复投稿。
	key := a.OperationID
	a.OperationID = ""
	content, _ := json.Marshal(a)
	digest := sha256.Sum256(content)
	if prev, ok := c.attempts[key]; ok {
		if prev.digest != digest {
			return ErrOperation
		}
		return prev.err
	}
	// 原生模式在账号锁内读取活动号、当天状态和连续天数，直接用同一份快照提交。
	if !c.IsNative() && a.Action == "checkin" && (s.CheckedIn == nil || *s.CheckedIn) {
		return ErrCheckin
	}
	if a.Action == "comment" || a.Action == "reply" {
		for _, prev := range c.attempts {
			if prev.digest == digest && time.Since(prev.at) < 30*time.Second {
				return ErrOperation
			}
		}
	}
	if ctx.Err() != nil {
		return ErrUnavailable
	}
	a.OperationID, a.Epoch = key, c.identity.remote
	var ack struct {
		OK          bool   `json:"ok"`
		OperationID string `json:"operation_id"`
		Epoch       string `json:"epoch"`
	}
	var err error
	if c.IsNative() {
		ack.Epoch, err = c.native.account.action(ctx, a)
		ack.OperationID, ack.OK = key, err == nil
	} else {
		body, _ := json.Marshal(a)
		err = c.request(ctx, "/action", nil, body, &ack)
	}
	change := a.Action == "link" || a.Action == "unlink"
	switch err {
	case nil:
		if !ack.OK || ack.OperationID != key || !token.MatchString(ack.Epoch) || (ack.Epoch != a.Epoch) != change {
			err = ErrUnknown
		} else if change {
			// 即使随后读到延迟的旧状态，也不能再接受先前客户端发来的操作。
			c.identity = identity{}
			clear(c.previews)
		}
	case ErrIdentity, ErrUnsupported, ErrRejected, ErrCheckin:
	default:
		err = ErrUnknown
	}
	c.attempts[key] = attempt{digest: digest, at: time.Now(), err: err}
	return err
}
