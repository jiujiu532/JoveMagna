package jmgo

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/cookiejar"
	"net/url"
	"strings"
	"unicode"
	"unicode/utf8"

	"github.com/PuerkitoBio/goquery"
)

// Session 是一次本人登录产生的内存会话。复制 Session 仍共享同一份状态，关闭任一副本即全部失效。
type Session struct {
	state *sessionState
}

type sessionState struct {
	gate   chan struct{}
	client *Client
	web    *http.Client
	user   string
}

// 只复用连接和超时、跳转策略，公开请求和每次登录均不继承其他会话。
func (c *Client) accountHTTP() *http.Client {
	return &http.Client{Transport: c.web.Transport, Timeout: c.web.Timeout, CheckRedirect: c.web.CheckRedirect}
}

// Login 使用本人提供的账号和口令登录一次。成功前会核对实际身份，不保存口令，也不改变 Client 的公开读取。
func (c *Client) Login(ctx context.Context, username string, password []byte) (*Session, error) {
	username = strings.TrimSpace(username)
	if c == nil || c.web == nil || username == "" || username == "." || username == ".." || len(username) > 256 ||
		!utf8.ValidString(username) || strings.ContainsAny(username, `/\`) || strings.IndexFunc(username, unicode.IsControl) >= 0 ||
		len(password) == 0 || len(password) > 8192 || !utf8.Valid(password) {
		return nil, ErrInvalid
	}
	web := c.accountHTTP()
	web.Jar, _ = cookiejar.New(nil)
	raw, err := accountRequest(ctx, web, "/login", url.Values{
		"username": {username}, "password": {string(password)}, "submit_login": {""},
		"id_remember": {"on"}, "login_remember": {"on"},
	})
	if err == ErrIdentity {
		return nil, ErrRejected
	}
	if err != nil {
		return nil, err
	}
	var result struct {
		Status *int `json:"status"`
	}
	if json.Unmarshal(raw, &result) != nil || result.Status == nil {
		return nil, ErrUnavailable
	}
	if *result.Status != 1 {
		return nil, ErrRejected
	}
	// 登录时固定白名单和匿名读取使用的传输，调用方替换 Client 不影响已建会话。
	public := &Client{web: c.accountHTTP(), writes: c.writes}
	a := &sessionState{gate: make(chan struct{}, 1), client: public, web: web, user: username}
	if err := a.verify(ctx); err != nil {
		return nil, err
	}
	return &Session{state: a}, nil
}

// 检查、提交和复核整体串行；等待另一操作时仍可响应调用方取消。
func (s *Session) lock(ctx context.Context) (*sessionState, error) {
	if s == nil || s.state == nil {
		return nil, ErrIdentity
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	a := s.state
	select {
	case <-ctx.Done():
		return nil, ctx.Err()
	case a.gate <- struct{}{}:
		if a.web == nil {
			a.unlock()
			return nil, ErrIdentity
		}
		return a, nil
	}
}

func (a *sessionState) unlock() { <-a.gate }

func (a *sessionState) expire() error {
	a.user, a.web, a.client = "", nil, nil
	return ErrIdentity
}

// Username 返回上次核实的账号。关闭或确认身份失效后返回空字符串，不发起请求。
func (s *Session) Username() string {
	a, err := s.lock(context.Background())
	if err != nil {
		return ""
	}
	defer a.unlock()
	return a.user
}

// Close 等待本次操作结束后丢弃本地会话，可重复调用，不向来源发送登出请求。
func (s *Session) Close() {
	a, err := s.lock(context.Background())
	if err == nil {
		a.expire()
		a.unlock()
	}
}

// Verify 重新核实当前身份。临时网络故障不会清除会话。
func (s *Session) Verify(ctx context.Context) error {
	a, err := s.lock(ctx)
	if err != nil {
		return err
	}
	defer a.unlock()
	return a.verify(ctx)
}

// 空动作只读；未获准的写操作在任何网络请求前拒绝。
func (s *Session) begin(ctx context.Context, action string) (*sessionState, error) {
	a, err := s.lock(ctx)
	if err != nil {
		return nil, err
	}
	if action != "" && !a.client.Allows(action) {
		a.unlock()
		return nil, ErrUnsupported
	}
	if err := a.verify(ctx); err != nil {
		a.unlock()
		return nil, err
	}
	return a, nil
}

func hasAccountSession(c *http.Client, u *url.URL) bool {
	for _, cookie := range c.Jar.Cookies(u) {
		if cookie.Name == "AVS" && cookie.Value != "" {
			return true
		}
	}
	return false
}

// 只发一次固定来源请求。公开评论的首屏分页也是表单，但不带私人会话。
func accountRequest(ctx context.Context, c *http.Client, path string, form url.Values) ([]byte, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	method := http.MethodGet
	var body io.Reader
	if form != nil {
		method, body = http.MethodPost, strings.NewReader(form.Encode())
	}
	req, err := http.NewRequestWithContext(ctx, method, webOrigin+path, body)
	if err != nil {
		return nil, ErrInvalid
	}
	if form != nil {
		req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
		req.GetBody = nil
	}
	private := c.Jar != nil && path != "/login"
	if private && !hasAccountSession(c, req.URL) {
		return nil, ErrIdentity
	}
	res, err := c.Do(req)
	if err != nil {
		return nil, transportError(ctx, err)
	}
	defer res.Body.Close()
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if res.ContentLength > htmlLimit || res.Header.Get("Content-Range") != "" || strings.EqualFold(res.Header.Get("Cf-Mitigated"), "challenge") {
		return nil, ErrUnavailable
	}
	// 包括非 200 响应，先识别挑战页，不能把它当作已确认的身份失效或业务拒绝。
	raw, err := io.ReadAll(io.LimitReader(res.Body, htmlLimit+1))
	if err != nil || ctx.Err() != nil {
		return nil, transportError(ctx, err)
	}
	if len(raw) > htmlLimit || (res.ContentLength >= 0 && int64(len(raw)) != res.ContentLength) || !utf8.Valid(raw) || accountChallenge.Match(raw) {
		return nil, ErrUnavailable
	}
	if private && res.StatusCode >= 300 && res.StatusCode < 400 {
		if u, err := req.URL.Parse(res.Header.Get("Location")); err == nil && u.Scheme == req.URL.Scheme &&
			u.Host == req.URL.Host && u.User == nil && strings.TrimSuffix(u.Path, "/") == "/login" {
			return nil, ErrIdentity
		}
	}
	switch res.StatusCode {
	case http.StatusOK:
		if private && !hasAccountSession(c, req.URL) {
			// 成功响应同时撤销了会话，不能据此断言刚才的提交被拒绝。
			if form != nil {
				return nil, errors.Join(ErrIdentity, ErrUnknown)
			}
			return nil, ErrIdentity
		}
		if len(raw) == 0 {
			return nil, ErrUnavailable
		}
		return raw, nil
	case http.StatusUnauthorized:
		if c.Jar == nil {
			return nil, ErrUnavailable
		}
		return nil, ErrIdentity
	case http.StatusBadRequest, http.StatusUnprocessableEntity:
		return nil, ErrRejected
	case http.StatusNotFound, http.StatusMethodNotAllowed, http.StatusNotImplemented:
		return nil, ErrUnsupported
	default:
		return nil, ErrUnavailable
	}
}

func (a *sessionState) request(ctx context.Context, path string, form url.Values) ([]byte, error) {
	raw, err := accountRequest(ctx, a.web, path, form)
	if errors.Is(err, ErrIdentity) {
		a.expire()
	}
	return raw, err
}

func (a *sessionState) page(ctx context.Context, path string) (*goquery.Document, error) {
	raw, err := a.request(ctx, path, nil)
	if err != nil {
		return nil, err
	}
	doc, err := nativeHTML(raw)
	if err != nil {
		return nil, err
	}
	doc.Find("script,style,template").Remove()
	// 个人页必须给出身份。其他页面可以没有页头，但若已明确切换账号，不再返回数据或继续提交。
	// 宽窄屏页头可能同时存在。所有明确标识必须一致，不能按文档顺序选取身份。
	var user string
	links := doc.Find(".header-username a[href*='/user/']")
	for _, link := range links.EachIter() {
		name := accountSegment(link, "/user/")
		if name == "" || (user != "" && name != user) {
			return nil, ErrUnavailable
		}
		user = name
	}
	if doc.Find(".header-username,.header-profile-rows").Length() != 0 {
		for _, label := range doc.Find(".header-right-username").EachIter() {
			text := strings.TrimSpace(label.Text())
			if links.Length() != 0 && !strings.HasPrefix(text, "@") {
				continue // 有账号链接时，普通昵称不是账号凭据。
			}
			name := strings.TrimPrefix(text, "@")
			if name == "" || (user != "" && name != user) {
				return nil, ErrUnavailable
			}
			user = name
		}
	}
	if user == "" && path == a.profilePath() {
		return nil, ErrUnavailable
	}
	if user != "" && user != a.user {
		return nil, a.expire()
	}
	return doc, nil
}

// 只识别同站链接的首段标识，不把网页链接作为请求目标。
func accountSegment(link *goquery.Selection, prefix string) string {
	u, err := url.Parse(link.AttrOr("href", ""))
	if err != nil || u.User != nil || ((u.IsAbs() || u.Host != "") && u.Scheme+"://"+u.Host != webOrigin) {
		return ""
	}
	path, ok := strings.CutPrefix(u.EscapedPath(), prefix)
	if !ok {
		return ""
	}
	first, _, _ := strings.Cut(path, "/")
	id, err := url.PathUnescape(first)
	if err != nil || strings.ContainsAny(id, `/\`) {
		return ""
	}
	return id
}

func (a *sessionState) profilePath() string { return "/user/" + url.PathEscape(a.user) }

func (a *sessionState) verify(ctx context.Context) error {
	_, err := a.page(ctx, a.profilePath())
	return err
}

// 写入开始后，中断必须同时保留“不确定”和取消原因，调用者不得据此自动重发。
func unknownWrite(err error) error {
	if err == context.Canceled || err == context.DeadlineExceeded {
		return errors.Join(ErrUnknown, err)
	}
	return ErrUnknown
}

func (a *sessionState) submit(ctx context.Context, path string, form url.Values, dst any) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	raw, err := a.request(ctx, path, form)
	switch err {
	case ErrIdentity, ErrRejected, ErrUnsupported:
		return err
	}
	if err != nil || json.Unmarshal(raw, dst) != nil {
		return unknownWrite(err)
	}
	return nil
}

func (a *sessionState) confirm(ctx context.Context, matched bool, err error) error {
	if err != nil || !matched {
		return unknownWrite(err)
	}
	if err := a.verify(ctx); err != nil {
		return unknownWrite(err)
	}
	return nil
}
