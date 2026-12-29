package jmgo

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"slices"
	"testing"
)

const (
	accountBook   = `<span class="number">编号：JM12</span>`
	accountMarked = `<a id="album_favorite_12" class="btn btn-primary"></a>`
	accountEmpty  = `<a id="album_favorite_12" class="btn btn-default"></a>`
)

func TestSessionFavorites(t *testing.T) {
	ctx := t.Context()
	query := "folder=7&page=2"
	body := `總數 : 2 / 100 <select class="user-select" name="movefolder-fid"><option value="0">全部</option><option value="7">分组</option></select>
		<div id="favorites_album_12"><a href="/album/0012/name"></a><div class="video-title title-truncate">书 &amp; 画</div></div>
		<div id="favorites_album_13"><a href="/album/13/name"></a></div>`
	c := accountFixture(t, nil, map[string]http.HandlerFunc{
		"/user/reader/favorite/albums": func(w http.ResponseWriter, r *http.Request) {
			if r.URL.RawQuery != query {
				t.Error("未使用指定收藏夹和页码")
			}
			fmt.Fprint(w, body)
		},
	})
	s := loginFixture(t, c)
	page, err := s.Favorites(ctx, "7", 2)
	if err != nil || !slices.Equal(page.Folders, []Folder{{ID: "7", Name: "分组"}}) || !slices.Equal(page.Items, []Favorite{
		{ID: "12", Title: "书 & 画", State: "available"}, {ID: "13", State: "review"},
	}) {
		t.Fatal(page, err)
	}
	query = "folder=8&page=1"
	if _, err := s.Favorites(ctx, "8", 1); err != ErrInvalid {
		t.Fatal("接受了不存在的收藏夹", err)
	}
	query = "folder=0&page=1"
	const list = `<select class="user-select" name="movefolder-fid"></select>`
	for _, body = range []string{"总数 : 2 / 100 " + list, list, "总数 : 0 / 100", "<form id='challenge-form'></form>"} {
		if _, err := s.Favorites(ctx, "", 1); err != ErrUnavailable {
			t.Fatal("残缺收藏页不能当成空页", err)
		}
	}
	body = "总数 : 0 / 100 " + list
	page, err = s.Favorites(ctx, "", 1)
	if err != nil || page.Folders == nil || page.Items == nil || len(page.Items) != 0 {
		t.Fatal("明确的空收藏页应可识别", err)
	}
}

func TestSessionSetFavorite(t *testing.T) {
	ctx := t.Context()
	button, writes := accountEmpty, 0
	routes := map[string]http.HandlerFunc{
		"/album/12/": func(w http.ResponseWriter, _ *http.Request) { fmt.Fprint(w, accountBook+button) },
	}
	for _, path := range []string{"/ajax/favorite_album", "/ajax/delete_favorite_album"} {
		routes[path] = func(w http.ResponseWriter, r *http.Request) {
			writes++
			add := path == "/ajax/favorite_album"
			if r.PostForm.Get("album_id") != "12" || r.PostForm.Has("fid") != add || (add && r.PostForm.Get("fid") != "0") {
				t.Error("收藏操作目标或动作不符")
			}
			button = accountEmpty
			if add {
				button = accountMarked
			}
			fmt.Fprint(w, `{"status":1}`)
		}
	}
	s := loginFixture(t, accountFixture(t, []string{"favorite", "unfavorite"}, routes))
	for _, want := range []bool{true, false} {
		if err := s.SetFavorite(ctx, "0012", want); err != nil {
			t.Fatal(err)
		}
		if state, err := s.Favorited(ctx, "12"); err != nil || state == nil || *state != want {
			t.Fatal("未核实实际收藏状态", err)
		}
		if err := s.SetFavorite(ctx, "12", want); err != ErrRejected {
			t.Fatal("已达目标时不能再次提交", err)
		}
	}
	for _, button = range []string{"", accountEmpty + accountMarked, `<a id="album_favorite_12" class="btn-primary btn-default"></a>`,
		`<a id="album_favorite_12" class="btn-default disabled"></a>`, `<div class="related">` + accountEmpty + `</div>`} {
		if state, err := s.Favorited(ctx, "12"); err != nil || state != nil {
			t.Fatal("不能把未知按钮状态判作未收藏", err)
		}
		if err := s.SetFavorite(ctx, "12", true); err != ErrUnavailable {
			t.Fatal("未知状态不能提交", err)
		}
	}
	button = `<span class="number">编号：JM13</span>` + accountEmpty
	if err := s.SetFavorite(ctx, "12", true); err != ErrUnavailable || writes != 2 {
		t.Fatal("作品冲突仍提交或未复核实际状态", err, writes)
	}
}

func TestSessionFavoriteWriteNoReplay(t *testing.T) {
	for _, tc := range []struct {
		code int
		want error
	}{
		{200, ErrUnknown}, {302, ErrUnknown}, {307, ErrUnknown}, {503, ErrUnknown},
		{401, ErrIdentity}, {422, ErrRejected}, {501, ErrUnsupported},
	} {
		t.Run(http.StatusText(tc.code), func(t *testing.T) {
			writes := 0
			c := accountFixture(t, []string{"favorite"}, map[string]http.HandlerFunc{
				"/album/12/": func(w http.ResponseWriter, _ *http.Request) { fmt.Fprint(w, accountBook+accountEmpty) },
				"/ajax/favorite_album": func(w http.ResponseWriter, _ *http.Request) {
					writes++
					w.Header().Set("Location", "/ajax/favorite_album")
					w.WriteHeader(tc.code)
					fmt.Fprint(w, `{"status":1}`)
				},
			})
			s := loginFixture(t, c)
			if err := s.SetFavorite(t.Context(), "12", false); err != ErrUnsupported {
				t.Fatal("添加权限不能用于删除", err)
			}
			if err := s.SetFavorite(t.Context(), "12", true); err != tc.want || writes != 1 {
				t.Fatal("提交未变更、未确认或被重发", writes, err)
			}
			if (s.Username() == "") != (tc.want == ErrIdentity) {
				t.Fatal("身份清理条件错误")
			}
		})
	}
}

func TestSessionChangedDuringFavorite(t *testing.T) {
	const other = `<div class="header-username"><a href="/user/other">昵称</a></div>`
	for _, phase := range []string{"list", "before", "after", "revoked"} {
		t.Run(phase, func(t *testing.T) {
			writes := 0
			c := accountFixture(t, []string{"favorite"}, map[string]http.HandlerFunc{
				"/user/reader/favorite/albums": func(w http.ResponseWriter, _ *http.Request) {
					fmt.Fprint(w, other+`总数 : 0 / 100 <select class="user-select" name="movefolder-fid"></select>`)
				},
				"/album/12/": func(w http.ResponseWriter, _ *http.Request) {
					if phase == "before" || writes != 0 {
						fmt.Fprint(w, other)
					}
					if writes == 0 {
						fmt.Fprint(w, accountBook+accountEmpty)
					} else {
						fmt.Fprint(w, accountBook+accountMarked)
					}
				},
				"/ajax/favorite_album": func(w http.ResponseWriter, _ *http.Request) {
					writes++
					if phase == "revoked" {
						http.SetCookie(w, &http.Cookie{Name: "AVS", Path: "/", MaxAge: -1})
					}
					fmt.Fprint(w, `{"status":1}`)
				},
			})
			s := loginFixture(t, c)
			if phase == "list" {
				if page, err := s.Favorites(t.Context(), "", 1); err != ErrIdentity || page.Items != nil {
					t.Fatal("返回了其他账号的收藏夹", err)
				}
			} else {
				want, count := ErrIdentity, 0
				if phase == "after" || phase == "revoked" {
					want, count = ErrUnknown, 1
				}
				if err := s.SetFavorite(t.Context(), "12", true); err != want || writes != count {
					t.Fatal("身份变化未阻止提交或被当成成功", err, writes)
				}
			}
			if s.Username() != "" || s.Verify(t.Context()) != ErrIdentity {
				t.Fatal("发现身份变化后未清理会话")
			}
		})
	}
}

func TestSessionInterruptedWrite(t *testing.T) {
	for _, mode := range []string{"offline", "canceled", "deadline", "confirm"} {
		t.Run(mode, func(t *testing.T) {
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			writes := 0
			c := accountFixture(t, []string{"favorite"}, map[string]http.HandlerFunc{
				"/album/12/": func(w http.ResponseWriter, _ *http.Request) {
					if writes > 0 {
						cancel()
					}
					fmt.Fprint(w, accountBook+accountEmpty)
				},
				"/ajax/favorite_album": func(w http.ResponseWriter, _ *http.Request) { fmt.Fprint(w, `{"status":1}`) },
			})
			base := c.web.Transport
			c.web.Transport = accountTransport(func(r *http.Request) (*http.Response, error) {
				if r.URL.Path == "/ajax/favorite_album" {
					writes++
					if mode != "confirm" {
						r.Body.Close()
						if mode == "canceled" {
							cancel()
						}
						if mode == "deadline" {
							return nil, context.DeadlineExceeded
						}
						return nil, errors.New("synthetic-private")
					}
				}
				return base.RoundTrip(r)
			})
			s := loginFixture(t, c)
			err := s.SetFavorite(ctx, "12", true)
			if !errors.Is(err, ErrUnknown) || writes != 1 || s.Verify(t.Context()) != nil {
				t.Fatal("写入中断不可重试或冒充过期", writes, err)
			}
			if mode == "offline" && err != ErrUnknown || mode == "deadline" && !errors.Is(err, context.DeadlineExceeded) ||
				(mode == "canceled" || mode == "confirm") && !errors.Is(err, context.Canceled) {
				t.Fatal("未脱敏或未保留取消原因", err)
			}
		})
	}
}
