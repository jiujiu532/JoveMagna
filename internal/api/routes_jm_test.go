package api

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"jovecomic/internal/cache"
	"jovecomic/internal/catalog"
	"jovecomic/internal/config"
	"jovecomic/internal/downloader"
	"jovecomic/internal/httpclient"
	"jovecomic/internal/jm"
	"jovecomic/internal/sources"
	"jovecomic/internal/store"
)

func TestJMDisabledAndPrivate(t *testing.T) {
	account, dir := testAccount(t)
	h := (&Server{account: account, favs: store.NewFavoritesStore(dir)}).Handler(false)
	cookie := loginTestDevice(t, h)
	requestOwner(t, h, "GET", "/api/jm/status", "", nil, 401)
	status := requestOwner(t, h, "GET", "/api/jm/status", "", cookie, 200)
	var result jm.Status
	if json.Unmarshal(status.Body.Bytes(), &result) != nil || result.Enabled || result.State != "disabled" || result.CheckedIn != nil || result.Capabilities == nil {
		t.Fatalf("禁用状态不符：%s", status.Body.String())
	}
	for _, path := range []string{"browse?kind=weekly", "album?id=2", "favorites"} {
		requestOwner(t, h, "GET", "/api/jm/"+path, "", cookie, 503)
	}
	for _, path := range []string{"action", "import"} {
		requestOwner(t, h, "POST", "/api/jm/"+path, "{}", nil, 401)
		requestOwner(t, h, "POST", "/api/jm/"+path, "{}", cookie, 503)
	}
}

func TestJMPrivateRoutesAndReading(t *testing.T) {
	var posts atomic.Int32
	page := baselineImages(t)[0]
	provider := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Cookie") != "" || r.Header.Get("Authorization") != "" || r.Header.Get("Origin") != "" {
			t.Error("不可转发本站请求头")
		}
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/v1/status":
			fmt.Fprint(w, `{"state":"linked","epoch":"provider-1","account":"测试甲","capabilities":["id","favorite","favorites"]}`)
		case "/v1/browse":
			if r.URL.Query().Get("kind") == "ranking" {
				http.Error(w, "provider-private", http.StatusUnauthorized)
				return
			}
			fmt.Fprint(w, `{"items":[{"id":"09","title":"合成作品"}]}`)
		case "/v1/album":
			fmt.Fprint(w, `{"id":"9","epoch":"provider-1","tags":["样本"],"favorited":true}`)
		case "/v1/detail":
			fmt.Fprint(w, `{"id":"9","title":"合成作品"}`)
		case "/v1/chapters":
			fmt.Fprint(w, `{"id":"9","chapters":[{"id":"91","title":"第 1 章"}]}`)
		case "/v1/images":
			fmt.Fprint(w, `{"id":"9","chapter_id":"91","images":["page.png"]}`)
		case "/v1/media/redirect":
			http.Redirect(w, r, "/v1/media/page.png", http.StatusFound)
		case "/v1/media/page.png":
			if r.Header.Get("Referer") != "" {
				t.Error("本机提供方不应收到站点地址")
			}
			w.Header().Set("Content-Type", "image/png")
			_, _ = w.Write(page)
		case "/v1/favorites":
			fmt.Fprint(w, `{"epoch":"provider-1","folders":[{"id":"folder","name":"选中"}],"items":[{"id":"9","title":"合成作品"}]}`)
		case "/v1/action":
			posts.Add(1)
			var a jm.Action
			if json.NewDecoder(r.Body).Decode(&a) != nil || a.Epoch != "provider-1" || a.Action != "favorite" || a.ID != "9" {
				t.Error("未发送正确的身份代次或操作")
			}
			fmt.Fprint(w, `{"ok":true,"epoch":"provider-1","operation_id":"op"}`)
		default:
			t.Errorf("意外请求：%s", r.URL.Path)
		}
	}))
	defer provider.Close()
	client, err := jm.New(provider.URL)
	if err != nil {
		t.Fatal(err)
	}
	account, dir := testAccount(t)
	catalogStore, err := catalog.Open(dir)
	if err != nil {
		t.Fatal(err)
	}
	s := &Server{account: account, jm: client, sources: []sources.Source{client}, favs: store.NewFavoritesStore(dir),
		catalog: catalogStore, engine: httpclient.NewEngine(2), imgCache: cache.NewImageCache(0, 0)}
	s.cfg = config.NewManagerAt(dir)
	s.dl = downloader.NewManager(s.engine, 1, 2)
	blockedProxy := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		t.Error("本机提供方的图片不能转发到其他代理")
		w.WriteHeader(http.StatusForbidden)
	}))
	defer blockedProxy.Close()
	s.engine.SetProxy("http", "127.0.0.1", blockedProxy.Listener.Addr().(*net.TCPAddr).Port)
	h := s.Handler(false)
	a, b := loginTestDevice(t, h), loginTestDevice(t, h)
	var status jm.Status
	state := requestOwner(t, h, "GET", "/api/jm/status", "", a, 200)
	if json.Unmarshal(state.Body.Bytes(), &status) != nil || status.Epoch == "" || strings.Contains(state.Body.String(), "provider-1") {
		t.Fatal("未建立独立的本站操作代次")
	}
	byID := requestOwner(t, h, "GET", "/api/jm/browse?kind=id&q=09", "", a, 200)
	issue := requestOwner(t, h, "GET", "/api/jm/browse?kind=weekly&page=2", "", a, 200)
	if strings.Contains(byID.Body.String(), "weekly_archive") || !strings.Contains(issue.Body.String(), `"weekly_archive":true`) {
		t.Fatal("只有旧提供方的周选应声明往期翻页")
	}
	const raw = "https://jmcomic.invalid/album/9"
	entry, ok := s.catalog.Find("JMComic", raw)
	if !ok || entry.Title != "合成作品" {
		t.Fatal("专区未按规范编号收录")
	}
	requestOwner(t, h, "GET", "/api/jm/browse?kind=ranking&page=bad", "", b, 400)
	refused := requestOwner(t, h, "GET", "/api/jm/browse?kind=ranking", "", b, 409)
	if strings.Contains(refused.Body.String(), "provider-private") || !strings.Contains(refused.Body.String(), `"error"`) {
		t.Fatal("提供方错误应转换为本站错误")
	}
	album := requestOwner(t, h, "GET", "/api/jm/album?id=9", "", b, 200)
	if !strings.Contains(album.Body.String(), `"favorited":true`) || !strings.Contains(album.Body.String(), `"comments":[]`) {
		t.Fatal("JM 收藏状态或评论响应不符")
	}
	var detail struct {
		Info      sources.MangaInfo `json:"info"`
		Chapters  []sources.Chapter `json:"chapters"`
		Favorited bool              `json:"favorited"`
	}
	data := requestOwner(t, h, "GET", "/api/manga?url="+url.QueryEscape(raw), "", b, 200)
	if json.Unmarshal(data.Body.Bytes(), &detail) != nil || detail.Info.MangaID != "9" || len(detail.Chapters) != 1 || detail.Favorited {
		t.Fatal("通用详情未按同一编号读取，或混淆了两种收藏")
	}
	var images struct {
		Images []string `json:"images"`
	}
	list := requestOwner(t, h, "GET", "/api/chapter-images?url="+url.QueryEscape(detail.Chapters[0].URL), "", b, 200)
	if json.Unmarshal(list.Body.Bytes(), &images) != nil || len(images.Images) != 1 || images.Images[0] != provider.URL+"/v1/media/page.png" {
		t.Fatal("正文清单必须限定在回环提供方")
	}
	picture := requestOwner(t, h, "GET", "/api/img-proxy?reader=1&source=JMComic&url="+url.QueryEscape(images.Images[0]), "", b, 200)
	if !bytes.Equal(picture.Body.Bytes(), page) {
		t.Fatal("正文代理未返回完整的合成原图")
	}
	requestOwner(t, h, "GET", "/api/img-proxy?source=JMComic&url="+url.QueryEscape(provider.URL+"/v1/media/redirect"), "", b, 502)
	requestOwner(t, h, "GET", "/api/img-proxy?source=JMComic&url="+url.QueryEscape(provider.URL+"/v1/status"), "", b, 502)
	download, _ := json.Marshal(map[string]any{"title": "合成作品", "manga_url": raw, "source": "JMComic", "chapters": detail.Chapters})
	archive := requestOwner(t, h, "POST", "/api/download/zip", string(download), b, 200)
	if files := baselineZipFiles(t, archive.Body.Bytes()); len(files) != 1 || !bytes.Equal(files[0].data, page) {
		t.Fatal("专区 ZIP 与原图不一致")
	}
	updates := s.dl.Subscribe()
	defer s.dl.Unsubscribe(updates)
	requestOwner(t, h, "POST", "/api/download", string(download), b, 200)
	deadline := time.After(5 * time.Second)
	for s.dl.Status().Done != 1 {
		select {
		case <-updates:
		case <-deadline:
			t.Fatal("专区落盘未完成")
		}
	}
	if files := baselineDiskFiles(t, s.cfg.Get().DownloadDir); len(files) != 1 || !bytes.Equal(files[0].data, page) {
		t.Fatal("专区落盘与原图不一致")
	}
	payload := fmt.Sprintf(`{"action":"favorite","id":"9","operation_id":"op","epoch":%q}`, status.Epoch)
	requestOwner(t, h, "POST", "/api/jm/action", payload+`{}`, a, 400)
	requestOwner(t, h, "POST", "/api/jm/action", `{"action":"link","password":"not-accepted"}`, a, 400)
	requestOwner(t, h, "POST", "/api/jm/action", payload, a, 200)
	requestOwner(t, h, "POST", "/api/jm/action", payload, b, 200)
	requestOwner(t, h, "GET", "/api/jm/favorites?folder=folder", "", a, 200)
	requestOwner(t, h, "POST", "/api/owner/logout", "{}", a, 200)
	requestOwner(t, h, "POST", "/api/jm/action", payload, a, 401)
	selection := fmt.Sprintf(`"folder":"folder","group":"待看","page":1,"epoch":%q`, status.Epoch)
	preview := requestOwner(t, h, "POST", "/api/jm/import", `{"action":"preview",`+selection+`}`, b, 200)
	var result jm.ImportResult
	if json.Unmarshal(preview.Body.Bytes(), &result) != nil || result.PreviewID == "" || result.Added != 1 || s.favs.Count() != 0 {
		t.Fatal("JM 收藏或预览不应改变本站书架")
	}
	confirm := fmt.Sprintf(`{"action":"confirm","preview_id":%q,%s}`, result.PreviewID, selection)
	requestOwner(t, h, "POST", "/api/jm/import", confirm, b, 200)
	requestOwner(t, h, "POST", "/api/jm/import", confirm, b, 409)
	if !s.favs.IsFavorited(raw) || posts.Load() != 1 {
		t.Fatal("跨设备确认没有独立写入本站，或重复执行了 JM 动作")
	}
}
