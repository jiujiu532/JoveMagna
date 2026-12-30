package jm

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"testing"
)

// 只在进程内处理合成请求，任何未声明的请求都直接失败。
type accountTransport func(*http.Request) (*http.Response, error)

func (f accountTransport) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func accountFixture(t *testing.T, allow map[string]bool, routes map[string]http.HandlerFunc) *nativeAccount {
	t.Helper()
	return accountClient(t, allow, routes).native.account
}

func accountClient(t *testing.T, allow map[string]bool, routes map[string]http.HandlerFunc) *Client {
	t.Helper()
	var writes []string
	for action, enabled := range allow {
		if enabled {
			writes = append(writes, action)
		}
	}
	client, err := NewNative(NativeOptions{AllowWrite: strings.Join(writes, ","), Transport: accountTransport(func(r *http.Request) (*http.Response, error) {
		if r.Body != nil {
			defer r.Body.Close()
		}
		if r.URL.Scheme != "https" || r.URL.Host != "18comic.vip" || r.Header.Get("Authorization") != "" {
			t.Error("意外的主机或授权信息")
			return nil, errors.New("unexpected endpoint")
		}
		path := r.URL.Path
		if path == "/login" || path == "/ajax/album_pagination" {
			if r.Header.Get("Cookie") != "" {
				t.Error("登录或公开读取携带了旧身份")
			}
		} else if cookie, err := r.Cookie("AVS"); err != nil || cookie.Value != "test-only" {
			t.Error("未使用专属会话")
		}
		if path == "/login" || (strings.HasPrefix(path, "/ajax/") && path != "/ajax/user_daily_event") {
			if r.Method != "POST" || r.GetBody != nil || r.URL.RawQuery != "" || r.ParseForm() != nil {
				t.Error("请求可重放或表单格式错误")
			}
		} else if r.Method != "GET" {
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
	})})
	if err != nil {
		t.Fatal(err)
	}
	return client
}

func connectAccount(t *testing.T, n *nativeAccount) string {
	t.Helper()
	ctx := t.Context()
	if err := n.login(ctx, "reader", []byte("fixture&+=")); err != nil {
		t.Fatal(err)
	}
	s, err := n.status(ctx)
	if err != nil || s.State != "unlinked" || s.Account != "reader" || !slices.Equal(s.Capabilities, []string{"link"}) {
		t.Fatalf("未得到待确认的身份 %+v %v", s, err)
	}
	if marked, _ := n.albumState(ctx, "12"); marked != nil {
		t.Fatal("关联前泄露收藏状态")
	}
	epoch, err := n.action(ctx, Action{Action: "link", OperationID: "connect", Epoch: s.Epoch})
	if err != nil || !token.MatchString(epoch) || epoch == s.Epoch {
		t.Fatalf("关联未成功换代 %v", err)
	}
	return epoch
}

func TestNativeAccountLifecycle(t *testing.T) {
	ctx := t.Context()
	routes := map[string]http.HandlerFunc{}
	allow := map[string]bool{}
	n := accountFixture(t, allow, routes)
	allow["favorite"] = true
	initial, err := n.status(ctx)
	if err != nil || initial.State != "unlinked" || initial.Account != "" || len(initial.Capabilities) != 0 {
		t.Fatal(initial, err)
	}
	epoch := connectAccount(t, n)
	s, err := n.status(ctx)
	if err != nil || s.State != "linked" || s.Epoch != epoch || s.CheckedIn != nil || !slices.Equal(s.Capabilities, []string{"unlink", "favorites"}) {
		t.Fatal(s, err)
	}
	for _, a := range []Action{{Action: "checkin"}, {Action: "favorite", ID: "12"}, {Action: "comment", ID: "12", Text: "测试"}} {
		a.Epoch, a.OperationID = epoch, a.Action
		if _, err := n.action(ctx, a); err != ErrUnsupported {
			t.Fatalf("不应开放 %s: %v", a.Action, err)
		}
	}
	if _, err := n.favorites(ctx, "", 1, initial.Epoch); err != ErrIdentity {
		t.Fatal("旧代次读取了私人收藏")
	}
	routes["/user/reader"] = func(w http.ResponseWriter, _ *http.Request) { http.Error(w, "synthetic-private", 503) }
	if s, err := n.status(ctx); err != ErrUnavailable || s.State != "unavailable" || s.Account != "" {
		t.Fatal("断网不应冒充过期", s, err)
	}
	delete(routes, "/user/reader")
	if s, err := n.status(ctx); err != nil || s.Epoch != epoch {
		t.Fatal("断网恢复后代次不应改变", err)
	}
	routes["/user/reader"] = func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Location", "/login")
		w.WriteHeader(302)
	}
	s, err = n.status(ctx)
	if err != nil || s.State != "expired" || s.Epoch == epoch || s.Account != "" {
		t.Fatal(s, err)
	}
	if _, err := n.action(ctx, Action{Action: "unlink", Epoch: epoch, OperationID: "old"}); err != ErrIdentity {
		t.Fatal("旧客户端不应能断开新一代")
	}
	if next, err := n.action(ctx, Action{Action: "unlink", Epoch: s.Epoch, OperationID: "clear"}); err != nil || next == s.Epoch {
		t.Fatal("未清除过期身份", err)
	}
	delete(routes, "/user/reader")
	if connectAccount(t, n) == epoch {
		t.Fatal("再次登录复用了旧代次")
	}
	routes["/user/reader"] = func(w http.ResponseWriter, _ *http.Request) {
		fmt.Fprint(w, `<div class="header-profile-rows"></div><b class="header-right-username">@other</b>`)
	}
	if s, err := n.status(ctx); err != nil || s.State != "expired" || s.Account != "" {
		t.Fatal("账号不符时应撤销关联", s, err)
	}
}

func TestNativeAccountNoLoginReplay(t *testing.T) {
	for _, tc := range []struct {
		name string
		code int
		body string
	}{
		{"拒绝", 200, `{"status":0,"msg":"synthetic-private"}`},
		{"缺少会话", 200, `{"status":1}`},
		{"重定向", 307, ""},
		{"挑战", 200, `<title>Just a moment...</title>`},
		{"超长", 200, `{"status":1}` + strings.Repeat(" ", 2<<20)},
	} {
		t.Run(tc.name, func(t *testing.T) {
			calls := 0
			n := accountFixture(t, nil, map[string]http.HandlerFunc{"/login": func(w http.ResponseWriter, _ *http.Request) {
				calls++
				w.Header().Set("Location", "https://other.invalid/private")
				w.WriteHeader(tc.code)
				fmt.Fprint(w, tc.body)
			}})
			err := n.login(t.Context(), "reader", []byte("fixture&+="))
			if err == nil || calls != 1 || strings.Contains(err.Error(), "synthetic-private") {
				t.Fatal("错误登录被接受、重试或泄露了响应")
			}
			if s, err := n.status(t.Context()); err != nil || s.Account != "" || len(s.Capabilities) > 0 {
				t.Fatal("失败登录残留了候选身份")
			}
		})
	}
}

const accountBook = `<span class="number">编号：JM12</span>`

func TestNativeAccountFavorites(t *testing.T) {
	ctx := t.Context()
	button, writes := "btn btn-default", 0
	routes := map[string]http.HandlerFunc{
		"/user/reader/favorite/albums": func(w http.ResponseWriter, r *http.Request) {
			if q := r.URL.Query(); q.Get("page") != "2" || q.Get("folder") != "7" {
				t.Error("未使用指定收藏夹和页码")
			}
			fmt.Fprint(w, `總數 : 2 / 100 <select class="user-select" name="movefolder-fid"><option value="0">全部</option><option value="7">分组</option></select>
			<div id="favorites_album_12"><a href="/album/0012/name"></a><div class="video-title title-truncate">书 &amp; 画</div></div>
			<div id="favorites_album_13"><a href="/album/13/name"></a></div>`)
		},
		"/album/12/": func(w http.ResponseWriter, _ *http.Request) {
			fmt.Fprint(w, accountBook)
			if button != "" {
				fmt.Fprintf(w, `<a id="album_favorite_12" class="%s"></a>`, button)
			}
		},
	}
	for _, path := range []string{"/ajax/favorite_album", "/ajax/delete_favorite_album"} {
		routes[path] = func(w http.ResponseWriter, r *http.Request) {
			writes++
			add := path == "/ajax/favorite_album"
			if r.PostForm.Get("album_id") != "12" || r.PostForm.Has("fid") != add || (add && r.PostForm.Get("fid") != "0") {
				t.Error("收藏操作目标或动作不符")
			}
			button = "btn btn-default"
			if add {
				button = "btn btn-primary"
			}
			fmt.Fprint(w, `{"status":1}`)
		}
	}
	n := accountFixture(t, map[string]bool{"favorite": true, "unfavorite": true}, routes)
	e := connectAccount(t, n)
	p, err := n.favorites(ctx, "7", 2, e)
	if err != nil || p.Epoch != e || !slices.Equal(p.Folders, []Folder{{ID: "7", Name: "分组"}}) || len(p.Items) != 2 ||
		p.Items[0].ID != "12" || p.Items[0].Cover != "nc-12.jpg" || p.Items[0].Title != "书 & 画" || p.Items[1].State != "review" {
		t.Fatal(p, err)
	}
	for _, action := range []string{"favorite", "unfavorite"} {
		if next, err := n.action(ctx, Action{Action: action, ID: "12", Epoch: e, OperationID: action}); err != nil || next != e {
			t.Fatal(action, err)
		}
		if value, epoch := n.albumState(ctx, "12"); epoch != e || value == nil || *value != (action == "favorite") {
			t.Fatal("未核实实际收藏状态")
		}
	}
	for _, ambiguous := range []string{"btn", "btn disabled", "btn btn-default disabled", "btn-primary btn-default"} {
		button = ambiguous
		if value, _ := n.albumState(ctx, "12"); value != nil {
			t.Fatal("未确认按钮状态不得当作未收藏", button)
		}
	}
	button = ""
	if value, _ := n.albumState(ctx, "12"); value != nil {
		t.Fatal("无按钮不能判断未收藏")
	}
	if _, err := n.action(ctx, Action{Action: "favorite", ID: "12", Epoch: e, OperationID: "ambiguous"}); err == nil || writes != 2 {
		t.Fatal("未知状态不能提交")
	}
}

func TestNativeAccountInterruptedWrite(t *testing.T) {
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	writes := 0
	n := accountFixture(t, map[string]bool{"favorite": true}, map[string]http.HandlerFunc{
		"/album/12/": func(w http.ResponseWriter, _ *http.Request) {
			fmt.Fprint(w, accountBook+`<a id="album_favorite_12" class="btn btn-default"></a>`)
		},
		"/ajax/favorite_album": func(w http.ResponseWriter, _ *http.Request) {
			writes++
			cancel()
			w.WriteHeader(http.StatusServiceUnavailable)
		},
	})
	epoch := connectAccount(t, n)
	if _, err := n.action(ctx, Action{Action: "favorite", ID: "12", Epoch: epoch, OperationID: "once"}); err != ErrUnknown || writes != 1 {
		t.Fatal("断线应脱敏、保留未知且不重发", writes, err)
	}
	if s, err := n.status(t.Context()); err != nil || s.Epoch != epoch || s.State != "linked" {
		t.Fatal("断线不能冒充身份过期")
	}
}

func TestNativeAccountUnknownWrite(t *testing.T) {
	for _, code := range []int{200, 302, 307, 503} {
		t.Run(http.StatusText(code), func(t *testing.T) {
			writes := 0
			n := accountFixture(t, map[string]bool{"favorite": true}, map[string]http.HandlerFunc{
				"/album/12/": func(w http.ResponseWriter, _ *http.Request) {
					fmt.Fprint(w, accountBook+`<a id="album_favorite_12" class="btn btn-default"></a>`)
				},
				"/ajax/favorite_album": func(w http.ResponseWriter, _ *http.Request) {
					writes++
					w.Header().Set("Location", "/ajax/favorite_album")
					w.WriteHeader(code)
					fmt.Fprint(w, `{"status":1}`)
				},
			})
			e := connectAccount(t, n)
			if _, err := n.action(t.Context(), Action{Action: "favorite", ID: "12", Epoch: e, OperationID: "once"}); err != ErrUnknown || writes != 1 {
				t.Fatal("未变更、跳转或中断不能成功或重发", writes, err)
			}
		})
	}
}
