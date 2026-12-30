package api

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"sync/atomic"
	"testing"
	"time"

	"jovecomic/internal/cache"
	"jovecomic/internal/config"
	"jovecomic/internal/httpclient"
	"jovecomic/internal/sources"
	"jovecomic/internal/store"
)

// 只装配临时用户目录与合成来源，禁止默认来源预热或读取真实站主资料。
func platformFixture(t *testing.T, dir string, srcs ...sources.Source) *Server {
	t.Helper()
	s := &Server{
		cfg: config.NewManagerAt(dir), favs: store.NewFavoritesStore(dir),
		engine: httpclient.NewEngine(4), sources: srcs, imgCache: cache.NewImageCache(0, 0),
	}
	s.openPlatform(Options{})
	if s.catalog == nil || s.tags == nil || s.progress == nil || s.jm == nil || s.jm.Enabled() {
		t.Fatal("未正确启用本地功能或错误启用了外部来源")
	}
	return s
}

func TestCatalogFirstThenLiveAndRestart(t *testing.T) {
	dir := t.TempDir()
	wait := make(chan struct{})
	var calls atomic.Int32
	old := sources.MangaCard{Source: "alpha", Title: "Echo", URL: "https://alpha.test/work/1", Genres: "Romance", Cover: "https://alpha.test/1.png"}
	other := sources.MangaCard{Source: "beta", Title: old.Title, URL: "https://beta.test/other"}
	remote := browseStub{name: "alpha", load: func(ctx context.Context, _ browseQuery) ([]sources.MangaCard, error) {
		calls.Add(1)
		select {
		case <-wait:
		case <-ctx.Done():
			return nil, ctx.Err()
		}
		fresh := old
		fresh.Title, fresh.Cover = "Echo Updated", ""
		return []sources.MangaCard{fresh, {Source: "alpha", Title: "Echo 2", URL: "https://alpha.test/work/2"}}, nil
	}}
	broken := browseStub{name: "beta", load: func(context.Context, browseQuery) ([]sources.MangaCard, error) {
		return nil, errors.New("模拟不可用")
	}}
	s := platformFixture(t, dir, remote, broken)
	s.rememberCards([]sources.MangaCard{old, other})
	s.favs.Add(old.Title, old.URL, old.Cover, old.Source, "")
	host := httptest.NewServer(s.businessRoutes())
	defer host.Close()
	ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
	defer cancel()
	request, _ := http.NewRequestWithContext(ctx, "GET", host.URL+"/api/search?q=echo&stream=1", nil)
	resp, err := host.Client().Do(request)
	if err != nil {
		t.Fatal("本地命中不能等待慢源", err)
	}
	defer resp.Body.Close()
	dec := json.NewDecoder(resp.Body)
	var frame browseSnapshot
	if dec.Decode(&frame) != nil || frame.LocalCount != 2 || frame.Completed != 0 || len(frame.Items) != 2 || frame.Done {
		t.Fatalf("本地首帧不符：%+v", frame)
	}
	first := slices.Clone(frame.Items)
	close(wait)
	for !frame.Done {
		if err := dec.Decode(&frame); err != nil {
			t.Fatal(err)
		}
	}
	if len(frame.Items) != 3 || frame.Failed != 1 || frame.LocalCount != 2 || calls.Load() != 1 {
		t.Fatalf("合并时丢失已收录项或重复计数：%+v", frame)
	}
	for i, item := range first {
		got := frame.Items[i]
		if got.URL != item.URL || got.Cover != item.Cover || (got.Source == "alpha" && got.Title != "Echo Updated") {
			t.Fatalf("本地位置或补全结果错误：%+v", got)
		}
	}
	if _, err := io.Copy(io.Discard, resp.Body); err != nil {
		t.Fatal(err)
	}
	// 再启动时两个来源都已关停；保存的卡片仍可检索，不代表正文已下载。
	after := platformFixture(t, dir)
	w := httptest.NewRecorder()
	after.businessRoutes().ServeHTTP(w, httptest.NewRequest("GET", "/api/catalog?q=echo", nil))
	var got struct {
		Items         []catalogCard
		Total         int
		Enabled       bool
		DownloadBytes int64 `json:"download_bytes"`
	}
	if json.Unmarshal(w.Body.Bytes(), &got) != nil || !got.Enabled || got.Total != 3 || len(got.Items) != 3 || got.DownloadBytes != 0 {
		t.Fatalf("离线目录内容错误：%s", w.Body.String())
	}
	ids := make(map[string]bool)
	for _, item := range got.Items {
		if item.WorkID == "" || ids[item.WorkID] || item.Favorited != (item.URL == old.URL) {
			t.Fatalf("作品身份与书架归属不正确：%+v", item)
		}
		ids[item.WorkID] = true
	}
	w = httptest.NewRecorder()
	after.businessRoutes().ServeHTTP(w, httptest.NewRequest("GET", "/api/catalog?tag=Romance&favorited=1", nil))
	if json.Unmarshal(w.Body.Bytes(), &got) != nil || got.Total != 1 || got.Items[0].URL != old.URL {
		t.Fatalf("来源标签筛选误配：%s", w.Body.String())
	}
	w = httptest.NewRecorder()
	after.businessRoutes().ServeHTTP(w, httptest.NewRequest("GET", "/api/search?stream=1&q=Echo&source=alpha", nil))
	dec = json.NewDecoder(w.Body)
	var f, last browseSnapshot
	if dec.Decode(&f) != nil || f.Done || dec.Decode(&last) != nil || !last.Done || last.Failed != 1 || len(last.Items) != 2 {
		t.Fatalf("停用来源时没有保留上次有效内容：%+v", last)
	}
}

func TestCatalogLegacyReadOnlyAndDisabled(t *testing.T) {
	dir := t.TempDir()
	favs := store.NewFavoritesStore(dir)
	favs.Add("收藏作品", "https://a.test/1", "", "a", "")
	favs.AddReadingLog(store.ReadingLogEntry{MangaTitle: "历史作品", MangaURL: "https://b.test/1", Source: "b"})
	path := filepath.Join(dir, "favorites.json")
	before, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	s := platformFixture(t, dir)
	if len(s.catalog.Search("作品", "", 0)) != 2 {
		t.Fatal("未收录原来的阅读与收藏")
	}
	after, err := os.ReadFile(path)
	if err != nil || !bytes.Equal(before, after) {
		t.Fatal("建立索引不能重写旧书架")
	}
	disabled := &Server{cfg: s.cfg, favs: s.favs}
	disabled.openPlatform(Options{NoCatalog: true})
	if disabled.catalog != nil || disabled.tags != nil || disabled.progress == nil || len(disabled.favs.GetAll("")) != 1 {
		t.Fatal("停用目录影响旧书架或独立进度")
	}
}

func TestCatalogDetailAndPageIdentity(t *testing.T) {
	dir := t.TempDir()
	o := newBaselineOrigin(t, "normal", baselineImages(t))
	src := baselineSource{o, "a"}
	s := platformFixture(t, dir, src)
	info := sources.MangaInfo{Source: "a", URL: o.base + "/a", Title: "sample", MangaID: "1"}
	if err := s.catalog.Detail(info, o.chapters); err != nil {
		t.Fatal(err)
	}
	b := baselineRun{src, s, s.businessRoutes()}
	var one, again, another struct {
		Manifest string
		Images   []string
	}
	for i, target := range []any{&one, &again, &another} {
		b.request(t, "/api/chapter-images?source=a&url="+url.QueryEscape(o.chapters[i/2].URL), nil, target)
	}
	if len(one.Manifest) != 64 || one.Manifest != again.Manifest || one.Manifest == another.Manifest || len(one.Images) != 6 {
		t.Fatal("跨章或重复请求的清单摘要错误")
	}
	// 以真实章节响应写入一个手机离线位置，重启后按版本从另一端取回。
	position := map[string]any{"source": info.Source, "manga_url": info.URL, "manga_title": info.Title,
		"version": "all", "chapter_url": o.chapters[0].URL, "chapter_title": o.chapters[0].Title,
		"page": 3, "total_pages": len(one.Images), "manifest": one.Manifest}
	body, _ := json.Marshal(map[string]any{"base_revision": 0, "operation_id": "offline-op-1", "position": position})
	var saved struct{ Conflict bool }
	b.request(t, "/api/progress", body, &saved)
	if saved.Conflict {
		t.Fatal("首次写入不应冲突")
	}
	restarted := platformFixture(t, dir)
	b.handler = restarted.businessRoutes()
	var mark struct {
		Current *struct {
			Page     int
			Manifest string
			Revision int
		}
	}
	path := "/api/progress?source=a&manga_url=" + url.QueryEscape(info.URL) + "&version="
	b.request(t, path+"all", nil, &mark)
	if mark.Current == nil || mark.Current.Page != 3 || mark.Current.Manifest != one.Manifest || mark.Current.Revision != 1 {
		t.Fatal("重启后实际章节清单或阅读页丢失")
	}
	b.request(t, path+"raw", nil, &mark)
	if mark.Current != nil {
		t.Fatal("不同版本串读")
	}
	var detail struct {
		Info     sources.MangaInfo
		Stale    bool
		Chapters []sources.Chapter
	}
	b.request(t, "/api/manga?source=a&url="+url.QueryEscape(info.URL), nil, &detail)
	if !detail.Stale || detail.Info.Title != "sample" || !slices.Equal(detail.Chapters, o.chapters) {
		t.Fatal("停用来源后没有返回带标识的上次有效目录")
	}
}

func TestPlatformPrivateRoutes(t *testing.T) {
	account, dir := testAccount(t)
	s := platformFixture(t, dir)
	s.account = account
	h := s.Handler(false)
	for _, path := range []string{"/api/catalog", "/api/progress", "/api/tags", "/api/jm/status", "/api/jm/browse", "/api/jm/album", "/api/jm/favorites"} {
		requestOwner(t, h, "GET", path, "", nil, 401)
	}
	for _, path := range []string{"/api/progress", "/api/tags", "/api/jm/import", "/api/jm/action"} {
		requestOwner(t, h, "POST", path, "{}", nil, 401)
	}
	first, second := loginTestDevice(t, h), loginTestDevice(t, h)
	requestOwner(t, h, "POST", "/api/favorites/add", `{"title":"Echo","source":"a","url":"https://alpha.test/1"}`, first, 200)
	w := requestOwner(t, h, "GET", "/api/catalog?favorited=1", "", second, 200)
	var result struct{ Items []catalogCard }
	if json.Unmarshal(w.Body.Bytes(), &result) != nil || len(result.Items) != 1 || !result.Items[0].Favorited {
		t.Fatal("第二端未获得第一端新收藏")
	}
	// 离线期间目录可能已重建。首次回传应补收录，而非要求重启或手动重新搜索。
	requestOwner(t, h, "POST", "/api/progress", `{"base_revision":0,"operation_id":"reconnect","position":{"source":"b","manga_url":"/offline","manga_title":"Offline","version":"all","chapter_url":"/chapter","chapter_title":"第 1 章","manifest":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","page":1,"total_pages":2}}`, second, 200)
	if _, ok := s.catalog.Find("b", "/offline"); !ok {
		t.Fatal("离线回传后未及时收录")
	}
	requestOwner(t, h, "POST", "/api/owner/logout", "{}", first, 200)
	requestOwner(t, h, "GET", "/api/catalog", "", first, 401)
	requestOwner(t, h, "GET", "/api/catalog", "", second, 200)
}
