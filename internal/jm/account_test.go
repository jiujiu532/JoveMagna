package jm

import (
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"jovecomic/internal/store"
)

// 测试身份完全由回环模拟端控制，不建立任何真实关联。
type provider struct {
	mu       sync.Mutex
	status   Status
	posts    []Action
	page     string
	reads    int
	album    string
	response string
}

func linked(t *testing.T) (*Client, *provider) {
	t.Helper()
	p := &provider{status: Status{
		State: "linked", Account: "模拟账号", Epoch: "remote1",
		Capabilities: []string{"link", "unlink", "checkin", "favorite", "unfavorite", "comment", "reply", "favorites"},
	}}
	c := mockClient(t, func(w http.ResponseWriter, r *http.Request) {
		p.mu.Lock()
		defer p.mu.Unlock()
		switch r.URL.Path {
		case "/v1/status":
			_ = json.NewEncoder(w).Encode(p.status)
		case "/v1/album":
			fmt.Fprint(w, p.album)
		case "/v1/favorites":
			q := r.URL.Query()
			if r.Method != "GET" || q.Get("epoch") != p.status.Epoch || q.Get("folder") != "f" || q.Get("page") != "1" {
				t.Error("未按本代账号读取选定的收藏页")
			}
			p.reads++
			fmt.Fprint(w, p.page)
		case "/v1/action":
			var a Action
			if r.Method != "POST" || r.Header.Get("Content-Type") != "application/json" || json.NewDecoder(r.Body).Decode(&a) != nil || a.Epoch != p.status.Epoch {
				t.Error("未按提供方协议确认操作")
			}
			p.posts = append(p.posts, a)
			if p.response != "" {
				fmt.Fprint(w, p.response)
				return
			}
			switch a.Action {
			case "unlink":
				p.status.State, p.status.Account, p.status.Epoch = "unlinked", "", "remote2"
			case "link":
				p.status.State, p.status.Account, p.status.Epoch = "linked", "模拟账号", "remote3"
			case "checkin":
				checked := true
				p.status.CheckedIn = &checked
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "operation_id": a.OperationID, "epoch": p.status.Epoch})
		default:
			t.Errorf("意外的提供方请求 %s", r.URL.Path)
		}
	})
	return c, p
}

func TestAccountEpochAndActions(t *testing.T) {
	ctx := t.Context()
	c, p := linked(t)
	s := c.Status(ctx)
	if s.State != "linked" || s.Account != "模拟账号" || s.Epoch == "" || s.Epoch == "remote1" || s.CheckedIn != nil || c.Status(ctx).Epoch != s.Epoch {
		t.Fatalf("本站代次错误：%+v", s)
	}
	if err := c.Action(ctx, Action{Action: "checkin", Epoch: s.Epoch, OperationID: "uncertain"}); err != ErrCheckin {
		t.Fatal("签到状态未知时不应发起签到")
	}
	p.mu.Lock()
	p.status.CheckedIn = new(bool)
	p.mu.Unlock()
	for _, a := range []Action{
		{Action: "checkin", OperationID: "1"},
		{Action: "favorite", ID: "012", OperationID: "2"},
		{Action: "unfavorite", ID: "12", OperationID: "3"},
		{Action: "comment", ID: "12", Text: " 本地样本 ", OperationID: "4"},
		{Action: "reply", ID: "12", Text: "回复样本", ReplyTo: "comment-1", OperationID: "5"},
	} {
		a.Epoch = s.Epoch
		if err := c.Action(ctx, a); err != nil {
			t.Fatalf("%s 未成功：%v", a.Action, err)
		}
		if err := c.Action(ctx, a); err != nil {
			t.Errorf("重发同一操作应得到原回执：%v", err)
		}
	}
	if v := c.Status(ctx).CheckedIn; v == nil || !*v {
		t.Error("未读取提供方确认的签到状态")
	}
	p.mu.Lock()
	if len(p.posts) != 5 || p.posts[1].ID != "12" || p.posts[3].Text != "本地样本" || p.posts[4].ReplyTo != "comment-1" {
		t.Error("操作重复或目标错误")
	}
	p.album = `{"id":"12","epoch":"remote1","favorited":false,"comments":[{"id":"comment-1","author":"读者","text":"本地样本"}]}`
	p.mu.Unlock()
	album, err := c.Album(ctx, "12")
	if err != nil || album.Favorited == nil || *album.Favorited || len(album.Comments) != 1 {
		t.Fatalf("当前身份的已知状态错误：%v %v", album, err)
	}
	if err := c.Action(ctx, Action{Action: "unlink", Epoch: s.Epoch, OperationID: "6"}); err != nil {
		t.Fatal(err)
	}
	off := c.Status(ctx)
	if off.State != "unlinked" || off.Epoch == s.Epoch || off.CheckedIn != nil {
		t.Fatalf("断开后仍有旧状态：%v", off)
	}
	if err := c.Action(ctx, Action{Action: "link", Epoch: off.Epoch, OperationID: "7"}); err != nil {
		t.Fatal(err)
	}
	if next := c.Status(ctx); next.Epoch == s.Epoch || next.Epoch == off.Epoch || next.State != "linked" {
		t.Fatalf("重连同名账号必须换代：%+v", next)
	}
	if err := c.Action(ctx, Action{Action: "favorite", ID: "12", Epoch: s.Epoch, OperationID: "8"}); err != ErrIdentity {
		t.Fatal("旧代授权仍能跨设备写入")
	}
	if album, err := c.Album(ctx, "12"); err != nil || album.Favorited != nil {
		t.Fatal("不得把旧账号的未收藏显示在新账号上")
	}
}

func TestNoReplayOnUncertainPost(t *testing.T) {
	ctx := t.Context()
	c, p := linked(t)
	p.mu.Lock()
	p.response = `{"ok":true,"epoch":"remote1","operation_id":"other"}`
	p.mu.Unlock()
	a := Action{Action: "comment", Epoch: c.Status(ctx).Epoch, OperationID: "op", ID: "1", Text: "相同投稿"}
	var wg sync.WaitGroup
	for range 6 {
		wg.Go(func() {
			if err := c.Action(ctx, a); err != ErrUnknown {
				t.Errorf("回执不匹配不得视作成功：%v", err)
			}
		})
	}
	wg.Wait()
	b := a
	b.ID = "2"
	if err := c.Action(ctx, b); err != ErrOperation {
		t.Error("操作号复用改目标应拒绝")
	}
	b = a
	b.OperationID = "new"
	if err := c.Action(ctx, b); err != ErrOperation {
		t.Error("重复点击不应重发相同投稿")
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	if len(p.posts) != 1 {
		t.Fatalf("期望一次请求，收到 %d 次", len(p.posts))
	}
}

func TestRejectUnconfirmedActions(t *testing.T) {
	ctx := t.Context()
	c, p := linked(t)
	s := c.Status(ctx)
	for _, a := range []Action{
		{Action: "reply", ID: "1", Text: "没有回复目标"},
		{Action: "comment", ID: "1", Text: " "},
		{Action: "favorite", ID: "-1"},
		{Action: "checkin", ID: "1"},
		{Action: "link", Text: "不应接受口令"},
		{Action: "other"},
	} {
		a.Epoch, a.OperationID = s.Epoch, "a"
		if err := c.Action(ctx, a); err != ErrInvalid {
			t.Errorf("接受非法操作：%+v", a)
		}
	}
	a := Action{Action: "checkin", Epoch: s.Epoch, OperationID: "1"}
	p.mu.Lock()
	p.status.Capabilities = []string{}
	p.mu.Unlock()
	if err := c.Action(ctx, a); err != ErrUnsupported {
		t.Fatalf("未授权能力被执行：%v", err)
	}
	p.mu.Lock()
	p.status.State, p.status.Capabilities = "expired", []string{"checkin"}
	p.mu.Unlock()
	a.Epoch = c.Status(ctx).Epoch
	if err := c.Action(ctx, a); err != ErrIdentity {
		t.Error("过期账号仍可操作")
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	if len(p.posts) != 0 {
		t.Fatal("非法操作仍发送给了提供方")
	}
}

func TestUnknownAfterProviderFailure(t *testing.T) {
	var posts atomic.Int32
	c := mockClient(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/v1/status" {
			checked := "false"
			if posts.Load() > 0 {
				checked = "null"
			}
			fmt.Fprintf(w, `{"state":"linked","account":"本人","epoch":"e","checked_in":%s,"capabilities":["checkin"]}`, checked)
			return
		}
		posts.Add(1)
		http.Error(w, "不应透出", http.StatusBadGateway)
	})
	ctx := t.Context()
	a := Action{Action: "checkin", Epoch: c.Status(ctx).Epoch, OperationID: "failed"}
	for range 2 {
		if err := c.Action(ctx, a); err != ErrUnknown {
			t.Fatalf("失败结果应待核实：%v", err)
		}
	}
	if posts.Load() != 1 || c.Status(ctx).CheckedIn != nil {
		t.Fatal("提供方中断后不应重发或把签到状态置为已知")
	}
}

func TestImportBindsPreviewAndOnlyAppendsLocal(t *testing.T) {
	ctx := t.Context()
	c, p := linked(t)
	dir := t.TempDir()
	shelf := store.NewFavoritesStore(dir)
	shelf.Add("原记录", albums+"1", "", c.Name(), "追更中")
	p.mu.Lock()
	p.page = `{"epoch":"remote1","folders":[{"id":"f","name":"选中"}],"items":[
		{"id":"1","title":"旧"},{"id":"2","title":"同名"},{"id":"02","title":"同名"},
		{"id":"3","title":"同名"},{"id":"4","state":"review"},{"id":"5"},{"state":"unavailable"}]}`
	p.mu.Unlock()
	remote, err := c.Favorites(ctx, "f", 1)
	if err != nil || len(remote.Folders) != 1 || len(remote.Items) != 3 || shelf.Count() != 1 {
		t.Fatalf("远端收藏列表有误：%+v %v", remote, err)
	}
	req := ImportRequest{Action: "preview", Epoch: c.Status(ctx).Epoch, Page: 1, Folder: "f", Group: "待看"}
	first, err := c.Import(ctx, req, shelf)
	if err != nil || first.Added != 2 || first.Duplicate != 2 || first.Review != 2 || first.Unavailable != 1 || len(first.Items) != 2 || shelf.Count() != 1 {
		t.Fatalf("预览不符：%+v %v", first, err)
	}
	first.Items[0].Title = "不可替换预览内容"
	confirm := req
	confirm.Action, confirm.PreviewID = "confirm", first.PreviewID
	wrong := confirm
	wrong.Group = "已看完"
	if _, err := c.Import(ctx, wrong, shelf); err != ErrPreview || shelf.Count() != 1 {
		t.Fatal("不能更改预览分组")
	}
	broken := t.TempDir()
	if err := os.Mkdir(filepath.Join(broken, "favorites.json"), 0o700); err != nil {
		t.Fatal(err)
	}
	if _, err := c.Import(ctx, confirm, store.NewFavoritesStore(broken)); err != ErrShelf {
		t.Fatal("书架写入失败不能报作品不可用或消费预览", err)
	}
	shelf.Add("另一端已加", albums+"3", "", c.Name(), "追更中")
	res, err := c.Import(ctx, confirm, shelf)
	if err != nil || res.Added != 1 || res.Duplicate != 3 || shelf.Count() != 3 {
		t.Fatalf("确认应再次去重：%+v %v", res, err)
	}
	if got := store.NewFavoritesStore(dir).GetAll("待看"); len(got) != 1 || got[0].URL != albums+"2" || got[0].Title != "同名" {
		t.Fatalf("落盘与预览不符：%+v", got)
	}
	if _, err := c.Import(ctx, confirm, shelf); err != ErrPreview {
		t.Fatal("预览不能重复消费")
	}
	second, err := c.Import(ctx, req, shelf)
	if err != nil || second.Added != 0 || second.Duplicate != 4 {
		t.Fatalf("重复导入：%+v %v", second, err)
	}
	confirm.PreviewID = second.PreviewID
	expired := c.previews[second.PreviewID]
	expired.expires = time.Now().Add(-time.Minute)
	c.previews[second.PreviewID] = expired
	if _, err := c.Import(ctx, confirm, shelf); err != ErrPreview {
		t.Fatal("已过期预览仍被接受")
	}
	third, err := c.Import(ctx, req, shelf)
	if err != nil {
		t.Fatal(err)
	}
	confirm.PreviewID = third.PreviewID
	p.mu.Lock()
	p.status.Epoch = "remote2"
	p.mu.Unlock()
	if _, err := c.Import(ctx, confirm, shelf); err != ErrIdentity || shelf.Count() != 3 {
		t.Fatal("旧代预览未失效或换代影响了本站记录")
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	if len(p.posts) != 0 || p.reads != 4 {
		t.Fatalf("确认不应写回或重新拉取远端列表：%d 次写入，%d 次列表请求", len(p.posts), p.reads)
	}
}
