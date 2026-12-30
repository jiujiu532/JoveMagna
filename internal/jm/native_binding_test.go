package jm

import (
	"fmt"
	"net/http"
	"testing"

	"jovecomic/internal/store"
)

func TestNativeExpiryDuringWrite(t *testing.T) {
	writes := 0
	c := accountClient(t, map[string]bool{"favorite": true}, map[string]http.HandlerFunc{
		"/": func(w http.ResponseWriter, _ *http.Request) { fmt.Fprint(w, `<div>无活动</div>`) },
		"/album/12/": func(w http.ResponseWriter, _ *http.Request) {
			fmt.Fprint(w, accountBook+`<a id="album_favorite_12" class="btn-default"></a>`)
		},
		"/ajax/favorite_album": func(w http.ResponseWriter, _ *http.Request) {
			writes++
			http.SetCookie(w, &http.Cookie{Name: "AVS", Path: "/", MaxAge: -1})
			fmt.Fprint(w, `{"status":1}`)
		},
	})
	connectAccount(t, c.native.account)
	linked := c.Status(t.Context())
	a := Action{Action: "favorite", ID: "12", Epoch: linked.Epoch, OperationID: "one"}
	if err := c.Action(t.Context(), a); err != ErrUnknown {
		t.Fatal("写入后失去身份不能断言已拒绝或已成功", err)
	}
	expired := c.Status(t.Context())
	if expired.State != "expired" || expired.Account != "" || expired.Epoch == linked.Epoch {
		t.Fatal("应即时撤销身份并换代", expired)
	}
	if err := c.Action(t.Context(), a); err != ErrIdentity || writes != 1 {
		t.Fatal("过期代次不得再次投稿", err, writes)
	}
}

func TestNativeSharedBindingAndImport(t *testing.T) {
	ctx := t.Context()
	calls := 0
	routes := map[string]http.HandlerFunc{
		"/": func(w http.ResponseWriter, _ *http.Request) { fmt.Fprint(w, `<div>未开放签到</div>`) },
		"/user/reader/favorite/albums": func(w http.ResponseWriter, _ *http.Request) {
			fmt.Fprint(w, `总数 : 1 / 200 <select class="user-select" name="movefolder-fid"><option value="7">分组</option></select><div id="favorites_album_12"><a href="/album/12/title"></a><div class="video-title title-truncate">已确认作品</div></div>`)
		},
		"/album/12/": func(w http.ResponseWriter, _ *http.Request) {
			fmt.Fprint(w, accountBook+`<a id="album_favorite_12" class="btn btn-default"></a>`)
		},
		"/ajax/favorite_album": func(w http.ResponseWriter, _ *http.Request) {
			calls++
			w.WriteHeader(http.StatusServiceUnavailable)
		},
	}
	c := accountClient(t, map[string]bool{"favorite": true}, routes)
	if err := c.Login(ctx, "reader", []byte("fixture&+=")); err != nil {
		t.Fatal(err)
	}
	candidate := c.Status(ctx)
	if candidate.State != "unlinked" || candidate.Account != "reader" {
		t.Fatal("尚未确认身份", candidate)
	}
	if _, err := c.Favorites(ctx, "7", 1); err != ErrIdentity {
		t.Fatal("关联前不应读取私人收藏", err)
	}
	if err := c.Action(ctx, Action{Action: "link", Epoch: candidate.Epoch, OperationID: "web"}); err != nil {
		t.Fatal(err)
	}
	device := c.Status(ctx)
	if device.State != "linked" || device.Epoch == candidate.Epoch || device.CheckedIn != nil {
		t.Fatal(device)
	}
	shelf := store.NewFavoritesStore(t.TempDir())
	query := ImportRequest{Action: "preview", Page: 1, Group: "待看", Folder: "7", Epoch: device.Epoch}
	preview, err := c.Import(ctx, query, shelf)
	if err != nil || preview.Added != 1 || shelf.Count() != 0 || preview.Items[0].Cover != "" {
		t.Fatal("目录模式的预览不应写入或带出封面", preview, err)
	}
	confirm := query
	confirm.Action, confirm.PreviewID = "confirm", preview.PreviewID
	if result, err := c.Import(ctx, confirm, shelf); err != nil || result.Added != 1 || shelf.Count() != 1 || calls != 0 {
		t.Fatal("只追加本地书架", result, err)
	}
	preview, err = c.Import(ctx, query, shelf)
	if err != nil || preview.Duplicate != 1 {
		t.Fatal(preview, err)
	}
	confirm.PreviewID = preview.PreviewID
	for range 2 {
		if err := c.Action(ctx, Action{Action: "favorite", Epoch: device.Epoch, OperationID: "same", ID: "12"}); err != ErrUnknown {
			t.Fatal("中断未保留为未知", err)
		}
	}
	if calls != 1 {
		t.Fatal("重放了写入", calls)
	}
	// 来源离线时仍可凭当前代次在服务器本地撤销绑定，但不开放任何外站动作。
	checks := 0
	routes["/user/reader"] = func(w http.ResponseWriter, _ *http.Request) {
		checks++
		w.WriteHeader(http.StatusServiceUnavailable)
	}
	down := c.Status(ctx)
	if down.State != "unavailable" || down.Epoch != device.Epoch || len(down.Capabilities) != 1 || down.Capabilities[0] != "unlink" {
		t.Fatal("离线应只保留本地断开", down)
	}
	if err := c.Action(ctx, Action{Action: "unlink", Epoch: candidate.Epoch, OperationID: "stale"}); err != ErrIdentity {
		t.Fatal("过时代次不应断开当前关联", err)
	}
	if err := c.Action(ctx, Action{Action: "unlink", Epoch: device.Epoch, OperationID: "phone"}); err != nil || checks != 1 {
		t.Fatal("断开不应再次请求外站", err, checks)
	}
	if _, err := c.Import(ctx, confirm, shelf); err != ErrIdentity || shelf.Count() != 1 || c.Status(ctx).Account != "" {
		t.Fatal("断开未使另一端预览失效或影响了书架", err)
	}
}
