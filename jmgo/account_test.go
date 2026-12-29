package jmgo

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"net/http/cookiejar"
	"net/http/httptest"
	"net/url"
	"strings"
	"sync"
	"testing"
	"testing/synctest"
)

// 所有请求只经过进程内的合成传输；未声明的请求直接报错。
type accountTransport func(*http.Request) (*http.Response, error)

func (f accountTransport) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func accountFixture(t *testing.T, allow []string, routes map[string]http.HandlerFunc) *Client {
	t.Helper()
	tr := accountTransport(func(r *http.Request) (*http.Response, error) {
		if r.Body != nil {
			defer r.Body.Close()
		}
		if r.URL.Scheme+"://"+r.URL.Host != webOrigin || r.Header.Get("Authorization") != "" {
			t.Error("意外的主机或授权信息")
			return nil, errors.New("unexpected endpoint")
		}
		path := r.URL.Path
		if path == "/login" || path == "/ajax/album_pagination" {
			if r.Header.Get("Cookie") != "" {
				t.Error("登录或公开读取不应携带身份")
			}
		} else if c, err := r.Cookie("AVS"); err != nil || c.Value != "test-only" {
			t.Error("未使用独立的本人会话")
		}
		if path == "/login" || (strings.HasPrefix(path, "/ajax/") && path != "/ajax/user_daily_event") {
			if r.Method != http.MethodPost || r.GetBody != nil || r.URL.RawQuery != "" || r.ParseForm() != nil {
				t.Error("请求可重放或表单格式错误")
			}
		} else if r.Method != http.MethodGet {
			t.Error("只读页面不应提交表单")
		}
		w := httptest.NewRecorder()
		if handler := routes[path]; handler != nil {
			handler(w, r)
		} else {
			switch path {
			case "/login":
				if r.PostForm.Get("username") != "reader" || r.PostForm.Get("password") != "fixture&+=" || !r.PostForm.Has("submit_login") {
					t.Error("登录表单未正确编码")
				}
				http.SetCookie(w, &http.Cookie{Name: "AVS", Value: "test-only", Secure: true, Path: "/"})
				fmt.Fprint(w, `{"status":1}`)
			case "/user/reader":
				fmt.Fprint(w, `<div class="header-username"><a href="/user/reader">昵称</a></div>`)
			default:
				t.Errorf("未预期的请求 %s", path)
				return nil, errors.New("unexpected route")
			}
		}
		return w.Result(), nil
	})
	c, err := NewClient(Options{Transport: tr, AllowWrite: allow})
	if err != nil {
		t.Fatal(err)
	}
	// 即使调用方另有会话，登录和公开评论也不能使用或覆盖它。
	c.web.Jar, _ = cookiejar.New(nil)
	u, _ := url.Parse(webOrigin)
	c.web.Jar.SetCookies(u, []*http.Cookie{{Name: "AVS", Value: "unrelated"}})
	return c
}

func loginFixture(t *testing.T, c *Client) *Session {
	t.Helper()
	s, err := c.Login(t.Context(), " reader ", []byte("fixture&+="))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(s.Close)
	if s.Username() != "reader" {
		t.Fatal("未核实预期身份")
	}
	return s
}

func TestSessionReadonlyAndExpiry(t *testing.T) {
	ctx := t.Context()
	routes := map[string]http.HandlerFunc{}
	c := accountFixture(t, nil, routes)
	s := loginFixture(t, c)
	copyOfSession := *s
	routes["/user/reader"] = func(http.ResponseWriter, *http.Request) { t.Error("未授权的操作发出了请求") }
	for _, err := range []error{
		s.Checkin(ctx), s.SetFavorite(ctx, "12", true), s.SetFavorite(ctx, "12", false),
		s.PostComment(ctx, "12", "测试", ""), s.PostComment(ctx, "12", "测试", "7"),
	} {
		if err != ErrUnsupported {
			t.Fatal("默认写权限应关闭", err)
		}
	}
	routes["/user/reader"] = func(w http.ResponseWriter, _ *http.Request) { http.Error(w, "synthetic-private", 503) }
	if err := s.Verify(ctx); err != ErrUnavailable || s.Username() != "reader" {
		t.Fatal("断网不能冒充过期", err)
	}
	delete(routes, "/user/reader")
	if err := s.Verify(ctx); err != nil {
		t.Fatal("临时故障后不能恢复", err)
	}
	routes["/user/reader"] = func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Location", "/login")
		w.WriteHeader(http.StatusFound)
	}
	if err := s.Verify(ctx); err != ErrIdentity || copyOfSession.Username() != "" {
		t.Fatal("过期后未清空所有副本", err)
	}
	delete(routes, "/user/reader")
	newSession := loginFixture(t, c)
	if _, err := copyOfSession.Favorites(ctx, "", 1); err != ErrIdentity {
		t.Fatal("旧会话读取了新身份", err)
	}
	routes["/user/reader"] = func(w http.ResponseWriter, _ *http.Request) {
		fmt.Fprint(w, `<div class="header-profile-rows"></div><b class="header-right-username">@other</b>`)
	}
	if err := newSession.Verify(ctx); err != ErrIdentity || newSession.Username() != "" {
		t.Fatal("确认账号改变时未撤销会话", err)
	}
}

func TestSessionConflictingHeaders(t *testing.T) {
	const reader = `<div class="header-username"><a href="/user/reader">读者</a></div>`
	const other = `<div class="header-username"><a href="/user/other">其他</a></div>`
	const fallback = `<div class="header-profile-rows"></div><b class="header-right-username">@reader</b>`
	for _, header := range []string{reader + other, other + reader, reader + `<b class="header-right-username">@other</b>`, fallback + `<b class="header-right-username">@other</b>`} {
		requests := 0
		routes := map[string]http.HandlerFunc{
			"/album/12/": func(w http.ResponseWriter, _ *http.Request) {
				requests++
				fmt.Fprint(w, accountBook+accountEmpty)
			},
			"/ajax/favorite_album": func(w http.ResponseWriter, _ *http.Request) {
				requests++
				fmt.Fprint(w, `{"status":1}`)
			},
		}
		s := loginFixture(t, accountFixture(t, []string{"favorite"}, routes))
		routes["/user/reader"] = func(w http.ResponseWriter, _ *http.Request) { fmt.Fprint(w, header) }
		if err := s.SetFavorite(t.Context(), "12", true); err != ErrUnavailable || requests != 0 {
			t.Errorf("身份冲突时不得继续操作：%v，请求 %d 次", err, requests)
		}
		routes["/user/reader"] = func(w http.ResponseWriter, _ *http.Request) { fmt.Fprint(w, reader+reader) }
		if err := s.Verify(t.Context()); err != nil {
			t.Errorf("相同身份重复页头应正常复核：%v", err)
		}
	}
}

func TestSessionIndependentLogins(t *testing.T) {
	ctx := t.Context()
	tr := accountTransport(func(r *http.Request) (*http.Response, error) {
		w := httptest.NewRecorder()
		if r.URL.Path == "/login" {
			defer r.Body.Close()
			if r.Header.Get("Cookie") != "" || r.ParseForm() != nil {
				t.Error("登录前存在其他身份")
			}
			http.SetCookie(w, &http.Cookie{Name: "AVS", Value: r.PostForm.Get("username"), Path: "/", Secure: true})
			fmt.Fprint(w, `{"status":1}`)
		} else {
			cookie, err := r.Cookie("AVS")
			if err != nil || r.URL.Path != "/user/"+cookie.Value {
				t.Error("账号会话交叉或请求了非预期目标")
				return nil, ErrUnavailable
			}
			fmt.Fprintf(w, `<div class="header-username"><a href="/user/%s">昵称</a></div>`, cookie.Value)
		}
		return w.Result(), nil
	})
	c, err := NewClient(Options{Transport: tr})
	if err != nil {
		t.Fatal(err)
	}
	first, err := c.Login(ctx, "reader", []byte("fixture"))
	if err != nil {
		t.Fatal(err)
	}
	second, err := c.Login(ctx, "other", []byte("fixture"))
	if err != nil {
		t.Fatal(err)
	}
	defer second.Close()
	if err := first.Verify(ctx); err != nil {
		t.Fatal(err)
	}
	alias := *first
	alias.Close()
	first.Close()
	if first.Username() != "" || alias.Verify(ctx) != ErrIdentity || first.Checkin(ctx) != ErrIdentity {
		t.Fatal("浅拷贝绕过关闭")
	}
	if err := second.Verify(ctx); err != nil || second.Username() != "other" {
		t.Fatal("关闭一份会话影响了另一份", err)
	}
}

func TestSessionLoginNoReplay(t *testing.T) {
	for _, tc := range []struct {
		name string
		code int
		body string
		want error
	}{
		{"拒绝", 200, `{"status":0,"msg":"synthetic-private"}`, ErrRejected},
		{"未授权", 401, "", ErrRejected},
		{"缺少会话", 200, `{"status":1}`, ErrIdentity},
		{"重定向", 307, "", ErrUnavailable},
		{"挑战", 200, `<title>Just a moment...</title>`, ErrUnavailable},
		{"超长", 200, `{"status":1}` + strings.Repeat(" ", htmlLimit), ErrUnavailable},
	} {
		t.Run(tc.name, func(t *testing.T) {
			calls := 0
			c := accountFixture(t, nil, map[string]http.HandlerFunc{"/login": func(w http.ResponseWriter, _ *http.Request) {
				calls++
				w.Header().Set("Location", "https://other.invalid/private")
				w.WriteHeader(tc.code)
				fmt.Fprint(w, tc.body)
			}})
			s, err := c.Login(t.Context(), "reader", []byte("fixture&+="))
			if s != nil || err != tc.want || calls != 1 {
				t.Fatal("失败登录被接受、重试或错误未脱敏", err, calls)
			}
		})
	}
}

func TestSessionValidationAndCancellation(t *testing.T) {
	ctx := t.Context()
	routes := map[string]http.HandlerFunc{}
	c := accountFixture(t, []string{"comment", "reply", "favorite", "checkin"}, routes)
	s := loginFixture(t, c)
	for _, path := range []string{"/login", "/user/reader", "/ajax/album_pagination"} {
		routes[path] = func(http.ResponseWriter, *http.Request) { t.Error("无效或已取消的请求仍被发送") }
	}
	for _, name := range []string{" ", ".", "..", "a/b", "a\\b", "a\x00b", "\xff", strings.Repeat("x", 257)} {
		if _, err := c.Login(ctx, name, []byte("fixture")); err != ErrInvalid {
			t.Error("接受了无效账号", err)
		}
	}
	for _, password := range [][]byte{nil, {0xff}, make([]byte, 8193)} {
		if _, err := c.Login(ctx, "reader", password); err != ErrInvalid {
			t.Error("接受了无效口令", err)
		}
	}
	_, invalidFolder := s.Favorites(ctx, "../", 1)
	_, invalidPage := s.Favorites(ctx, "", 0)
	_, invalidAlbum := s.Favorited(ctx, "0")
	_, invalidComments := c.Comments(ctx, "1/2")
	for _, err := range []error{invalidFolder, invalidPage, invalidAlbum, invalidComments,
		s.SetFavorite(ctx, "00", true), s.PostComment(ctx, "12", " ", ""), s.PostComment(ctx, "12", "\xff", ""),
		s.PostComment(ctx, "12", strings.Repeat("x", 8193), ""), s.PostComment(ctx, "12", "答", "/"),
	} {
		if err != ErrInvalid {
			t.Fatal("未在发送前拒绝无效参数", err)
		}
	}
	ctx, cancel := context.WithCancel(ctx)
	cancel()
	_, loginErr := c.Login(ctx, "reader", []byte("fixture"))
	_, commentErr := c.Comments(ctx, "12")
	_, stateErr := s.CheckedIn(ctx)
	_, favoriteErr := s.Favorited(ctx, "12")
	_, listErr := s.Favorites(ctx, "", 1)
	for _, err := range []error{loginErr, commentErr, stateErr, favoriteErr, listErr, s.Verify(ctx), s.Checkin(ctx),
		s.SetFavorite(ctx, "12", true), s.PostComment(ctx, "12", "评论", "")} {
		if err != context.Canceled {
			t.Fatal("发送前的取消不能成为未知写入", err)
		}
	}
}

func TestSessionQueuedCancellation(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		routes := map[string]http.HandlerFunc{}
		c := accountFixture(t, []string{"checkin"}, routes)
		s := loginFixture(t, c)
		started, release := make(chan struct{}), make(chan struct{})
		routes["/user/reader"] = func(w http.ResponseWriter, _ *http.Request) {
			close(started)
			<-release
			fmt.Fprint(w, `<div class="header-username"><a href="/user/reader">昵称</a></div>`)
		}
		reading, queued := make(chan error, 1), make(chan error, 1)
		go func() { reading <- s.Verify(t.Context()) }()
		<-started
		ctx, cancel := context.WithCancel(t.Context())
		go func() { queued <- s.Checkin(ctx) }()
		synctest.Wait()
		cancel()
		synctest.Wait()
		select {
		case err := <-queued:
			if err != context.Canceled {
				t.Error("排队取消时尚未写入", err)
			}
		default:
			t.Error("会话串行等待未响应取消")
		}
		close(release)
		if err := <-reading; err != nil {
			t.Fatal("取消排队操作不应中断正在进行的请求", err)
		}
	})
}

func TestSessionConcurrentClose(t *testing.T) {
	ctx := t.Context()
	c := accountFixture(t, nil, map[string]http.HandlerFunc{
		"/album/12/":             func(w http.ResponseWriter, _ *http.Request) { fmt.Fprint(w, accountBook+accountMarked) },
		"/ajax/album_pagination": func(w http.ResponseWriter, _ *http.Request) { fmt.Fprint(w, `{"code":""}`) },
	})
	s := loginFixture(t, c)
	alias := *s
	var wg sync.WaitGroup
	for range 8 {
		wg.Go(func() {
			if rows, err := c.Comments(ctx, "12"); err != nil || rows == nil {
				t.Error("关闭不应影响公开评论", err)
			}
			if state, err := alias.Favorited(ctx, "12"); (err != nil && err != ErrIdentity) || (err == nil && (state == nil || !*state)) {
				t.Error("并发关闭时返回了错误状态", err)
			}
		})
	}
	s.Close()
	wg.Wait()
	if state, err := alias.Favorited(ctx, "12"); err != ErrIdentity || state != nil {
		t.Fatal("关闭后仍能查询收藏状态", err)
	}
}
