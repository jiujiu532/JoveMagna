package mobilecore

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"image/color"
	"maps"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"sync/atomic"
	"testing"

	"jmgo.invalid/jmgo"
	"jovecomic/internal/sources"
)

func TestDiscoverFavBootstrapSettingsAndSources(t *testing.T) {
	const legacySettings = `{"schemaVersion":1,"revision":3,"themeMode":"dark","disabledSources":{"JM":true},"shelfCategories":["默认"]}`
	root := t.TempDir()
	settingsPath := filepath.Join(root, "settings.json")
	baselineCheck(t, os.WriteFile(settingsPath, []byte(legacySettings), 0o600))

	var upstreamCalls atomic.Int32
	jm, err := jmgo.NewClient(jmgo.Options{
		Transport: browseTransport(func(*http.Request) string {
			upstreamCalls.Add(1)
			return ""
		}),
	})
	baselineCheck(t, err)

	src := &stubSource{name: "gensrc", fail: true}
	srv, err := StartServer(ServiceOptions{
		DataDir:        root,
		GeneralSources: []sources.Source{src},
		JMClient:       jm,
	})
	baselineCheck(t, err)
	defer srv.Stop()

	// 写入 55 条稍后阅读，验证 bootstrap ReadLaterPreview 裁剪为前 48 条且 0 上游请求。
	items := make([]ReadLaterEntry, 0, 55)
	for i := range 55 {
		id := fmt.Sprintf("b%02d", i)
		items = append(items, ReadLaterEntry{
			BookKey:     BookKey("gensrc", id),
			SourceID:    "gensrc",
			BookID:      id,
			Title:       fmt.Sprintf("作品-%02d", i),
			CoverURL:    "https://example.invalid/" + id + ".jpg",
			DefaultMode: "webtoon",
			AddedAtMs:   int64(1000 + i),
		})
	}
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/read-later", map[string]any{
		"action": "upsert",
		"items":  items,
	}, http.StatusOK, nil)

	var boot bootstrapData
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/bootstrap", nil, http.StatusOK, &boot)
	if boot.CoreVersion != "2.0" || !slices.Contains(boot.Capabilities, "discoverFavV1") || !slices.Contains(boot.Capabilities, "smartShelfV1") {
		t.Fatalf("启动版本或能力协商不符: version=%q caps=%v", boot.CoreVersion, boot.Capabilities)
	}
	if len(boot.ReadLaterPreview) != 48 || !boot.MoreReadLater || boot.ReadLaterPreview[0].BookID != "b54" || boot.ReadLaterPreview[47].BookID != "b07" {
		t.Fatalf("ReadLaterPreview 倒序或 48 条裁剪异常: len=%d more=%v first=%+v", len(boot.ReadLaterPreview), boot.MoreReadLater, boot.ReadLaterPreview[0])
	}
	if upstreamCalls.Load() != 0 {
		t.Fatalf("bootstrap 不得触发任何上游请求: calls=%d", upstreamCalls.Load())
	}

	// 验证 JM 来源 Operations 包含 ranking, category, weekly。
	wantOps := []string{"popular", "latest", "search", "searchPage", "id", "tag", "ranking", "category", "weekly"}
	if len(boot.Sources) < 1 || boot.Sources[0].ID != JMSourceID || !slices.Equal(boot.Sources[0].Operations, wantOps) {
		t.Fatalf("JM 来源 Operations 不符: got=%v want=%v", boot.Sources[0].Operations, wantOps)
	}

	// 验证旧 settings.json 只读兼容、默认 &true 且不改写磁盘原件。
	if boot.Settings.TranslateTags == nil || !*boot.Settings.TranslateTags ||
		boot.Settings.ShowShelfQuickBar == nil || !*boot.Settings.ShowShelfQuickBar {
		t.Fatalf("旧 settings.json 新布尔偏好默认值应为 true: %+v", boot.Settings)
	}
	diskRaw, err := os.ReadFile(settingsPath)
	baselineCheck(t, err)
	if string(diskRaw) != legacySettings {
		t.Fatalf("加载旧 settings.json 不应改写原件: %s", string(diskRaw))
	}

	// 验证指针隔离与 PATCH /v1/settings。
	snap := srv.Service().Store().Settings()
	*snap.TranslateTags = false
	*snap.ShowShelfQuickBar = false
	fresh := srv.Service().Store().Settings()
	if !*fresh.TranslateTags || !*fresh.ShowShelfQuickBar {
		t.Fatalf("Settings() 快照未隔离新布尔指针: %+v", fresh)
	}

	for _, badPatch := range []string{
		`{"baseRevision":3,"changes":{"translateTags":null}}`,
		`{"baseRevision":3,"changes":{"translateTags":"false"}}`,
		`{"baseRevision":3,"changes":{"showShelfQuickBar":1}}`,
	} {
		doLoopbackJSON(t, srv, http.MethodPatch, "/v1/settings", badPatch, http.StatusBadRequest, nil)
	}

	var patched AppSettings
	doLoopbackJSON(t, srv, http.MethodPatch, "/v1/settings",
		`{"baseRevision":3,"changes":{"translateTags":false,"showShelfQuickBar":false}}`,
		http.StatusOK, &patched)
	if patched.Revision != 4 || patched.TranslateTags == nil || *patched.TranslateTags ||
		patched.ShowShelfQuickBar == nil || *patched.ShowShelfQuickBar {
		t.Fatalf("PATCH 新布尔偏好未生效: %+v", patched)
	}
}

func TestBrowseJMRankingCategoryWeeklyAndNumericSearchShortcut(t *testing.T) {
	var jmCalls atomic.Int32
	gen := &browseFixture{&stubSource{name: "gen"}, func(_ context.Context, kind, text string, page int) ([]sources.MangaCard, error) {
		return []sources.MangaCard{{Title: fmt.Sprintf("gen-%s-%s-%d", kind, text, page), URL: "g1"}}, nil
	}}
	srv := browseServer(t, func(req *http.Request) string {
		jmCalls.Add(1)
		q := req.URL.Query()
		switch req.URL.Path {
		case "/albums":
			if q.Get("o") == "mv" {
				title := fmt.Sprintf("rank-%s-p%s", q.Get("t"), q.Get("page"))
				return fmt.Sprintf(`<div class="list-col"><a href="/album/100%s/" title="%s"></a></div>`, q.Get("page"), title)
			}
			if q.Get("o") == "mr" {
				title := fmt.Sprintf("cat-all-p%s", q.Get("page"))
				return fmt.Sprintf(`<div class="list-col"><a href="/album/200%s/" title="%s"></a></div>`, q.Get("page"), title)
			}
		case "/albums/doujin", "/albums/hanman":
			cat := strings.TrimPrefix(req.URL.Path, "/albums/")
			title := fmt.Sprintf("cat-%s-p%s", cat, q.Get("page"))
			return fmt.Sprintf(`<div class="list-col"><a href="/album/300%s/" title="%s"></a></div>`, q.Get("page"), title)
		case "/week":
			if q.Get("type") == "manga" {
				return `<div class="list-col"><a href="/album/8801/" title="周选第一作"></a></div>`
			}
		case "/search/photos":
			if q.Get("main_tag") == "0" && q.Get("search_query") == "123456" {
				return `<div class="list-col"><a href="/album/9901/" title="纯数字关键词搜索结果"></a></div>`
			}
		}
		return ""
	}, gen)

	// 1. JM ranking (day/week/month/all + 默认空 period -> w) 及其翻页。
	periodCases := []struct {
		period string
		span   string
	}{
		{"", "w"},
		{"day", "t"},
		{"week", "w"},
		{"month", "m"},
		{"all", "a"},
	}
	for _, tc := range periodCases {
		param := "sourceIds=JM&kind=ranking"
		if tc.period != "" {
			param += "&period=" + tc.period
		}
		p1 := browsePage(t, srv, param)
		if p1.Status != "ok" || p1.NextCursor != "2" || len(p1.Items) != 1 || p1.Items[0].Title != "rank-"+tc.span+"-p1" {
			t.Fatalf("ranking period=%q 首屏异常: %+v", tc.period, p1)
		}
		p2 := browsePage(t, srv, param+"&cursor=2")
		if p2.Status != "ok" || p2.NextCursor != "3" || len(p2.Items) != 1 || p2.Items[0].Title != "rank-"+tc.span+"-p2" {
			t.Fatalf("ranking period=%q 第二页异常: %+v", tc.period, p2)
		}
	}

	// 2. JM category (空=全部 / doujin / hanman) 翻页及非法分类脱敏失败。
	for _, cat := range []struct {
		query string
		label string
	}{
		{"", "all"},
		{"doujin", "doujin"},
		{"hanman", "hanman"},
	} {
		param := "sourceIds=JM&kind=category"
		if cat.query != "" {
			param += "&query=" + cat.query
		}
		p1 := browsePage(t, srv, param)
		if p1.Status != "ok" || p1.NextCursor != "2" || len(p1.Items) != 1 || p1.Items[0].Title != "cat-"+cat.label+"-p1" {
			t.Fatalf("category query=%q 首屏异常: %+v", cat.query, p1)
		}
		p2 := browsePage(t, srv, param+"&cursor=2")
		if p2.Status != "ok" || p2.NextCursor != "3" || len(p2.Items) != 1 || p2.Items[0].Title != "cat-"+cat.label+"-p2" {
			t.Fatalf("category query=%q 第二页异常: %+v", cat.query, p2)
		}
	}
	badCat := browsePage(t, srv, "sourceIds=JM&kind=category&query=invalid_cat")
	if badCat.Status != "error" || badCat.NextCursor != "" {
		t.Fatalf("非法 JM 分类应返回失败: %+v", badCat)
	}

	// 3. JM weekly 首屏无下一页（NextCursor == ""），翻页 cursor=2 直接返回不支持该操作翻页且不请求上游。
	weekly := browsePage(t, srv, "sourceIds=JM&kind=weekly")
	if weekly.Status != "ok" || weekly.NextCursor != "" || len(weekly.Items) != 1 || weekly.Items[0].Title != "周选第一作" {
		t.Fatalf("weekly 首屏结果或分页游标异常: %+v", weekly)
	}
	callsBeforeWeeklyP2 := jmCalls.Load()
	weeklyP2 := browsePage(t, srv, "sourceIds=JM&kind=weekly&cursor=2")
	if weeklyP2.Status != "error" || weeklyP2.Error != "此来源不支持该操作翻页" || jmCalls.Load() != callsBeforeWeeklyP2 {
		t.Fatalf("weekly 翻页未拦截或误触发上游: %+v", weeklyP2)
	}

	// 4. 通用源对 ranking / category / weekly 返回 "此来源不支持该操作"。
	for _, unsupported := range []string{"kind=ranking&period=day", "kind=category&query=doujin", "kind=weekly"} {
		res := browsePage(t, srv, "sourceIds=gen&"+unsupported)
		if res.Status != "error" || res.Error != "此来源不支持该操作" {
			t.Fatalf("通用源不支持的操作响应不符 (%s): %+v", unsupported, res)
		}
	}

	// 5. 非法 period、重复 period 及 popular/latest/ranking/weekly 携带非空 query 必须返回 400。
	for _, invalid := range []string{
		"requestId=q&kind=ranking&sourceIds=JM&period=year",
		"requestId=q&kind=ranking&sourceIds=JM&period=day&period=week",
		"requestId=q&kind=ranking&sourceIds=JM&query=extra",
		"requestId=q&kind=weekly&sourceIds=JM&query=extra",
		"requestId=q&kind=popular&sourceIds=JM&query=extra",
		"requestId=q&kind=latest&sourceIds=JM&query=extra",
	} {
		browseGET(t, srv, "browse/stream?"+invalid, http.StatusBadRequest)
	}

	// 6. 纯数字 "search" 快捷方式绝不改写为 "id"，回放浏览流走搜索页而非编号直查。
	var scResp struct {
		Item  SearchShortcut   `json:"item"`
		Items []SearchShortcut `json:"items"`
	}
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/search/shortcuts", SearchShortcut{
		Label:    "数字关键词",
		Kind:     "search",
		Query:    "123456",
		SourceID: JMSourceID,
	}, http.StatusOK, &scResp)
	if scResp.Item.Kind != "search" || scResp.Item.Query != "123456" {
		t.Fatalf("纯数字 search 快捷方式 kind 被篡改: %+v", scResp.Item)
	}
	idShortcutID := makeSearchShortcutID("id", "123456", "", JMSourceID)
	if scResp.Item.ID == idShortcutID || scResp.Item.ID != makeSearchShortcutID("search", "123456", "", JMSourceID) {
		t.Fatalf("纯数字 search 快捷方式主键与 id 混淆: got=%s", scResp.Item.ID)
	}
	numSearchRes := browsePage(t, srv, fmt.Sprintf("sourceIds=%s&kind=%s&query=%s",
		scResp.Item.SourceID, scResp.Item.Kind, url.QueryEscape(scResp.Item.Query)))
	if numSearchRes.Status != "ok" || len(numSearchRes.Items) != 1 || numSearchRes.Items[0].Title != "纯数字关键词搜索结果" {
		t.Fatalf("纯数字 search 快捷方式未走搜索页: %+v", numSearchRes)
	}
}

func TestJMDetailExtendedFieldsAndOfflineCatalogRetention(t *testing.T) {
	var failUpstream atomic.Bool
	const albumHTML = `
		<div id="wrapper">
			<b class="number">JM：JM43210</b>
			<h1 id="book-name">完整资料测试本</h1>
			<span data-type="author"><a href="/search/photos?search_query=AuthorA&main_tag=2">AuthorA</a></span>
			<span data-type="works"><a href="/search/photos?search_query=BlueArchive">BlueArchive</a></span>
			<span data-type="actor"><a href="/search/photos?search_query=Hina">Hina</a><a href="/search/photos?search_query=Ako">Ako</a></span>
			<span data-type="tags"><a href="/search/photos?search_query=PureLove&main_tag=3">PureLove</a></span>
			<span data-type="category"><a href="/albums/doujin">同人</a></span>
			<span class="pagecount">页数: 64</span>
			<div id="total_video_comments">18</div>
			<span id="albim_likes_43210">2.4K</span>
			<h2>叙述：这是一段作品简介</h2>
			<span>上架日期 : 2025-11-01</span>
			<span>更新日期 : 2026-01-15</span>
			<span>9.8K</span><span>次觀看</span>
			<div class="episode">
				<a href="/photo/43210/" data-album="43210">第1话 序章 2025-11-01</a>
			</div>
		</div>`

	jm, err := jmgo.NewClient(jmgo.Options{
		Transport: browseTransport(func(req *http.Request) string {
			if failUpstream.Load() {
				return ""
			}
			if req.URL.Path == "/album/43210/" {
				return albumHTML
			}
			return ""
		}),
	})
	baselineCheck(t, err)

	root := t.TempDir()
	srv, err := StartServer(ServiceOptions{
		DataDir:        root,
		GeneralSources: []sources.Source{},
		JMClient:       jm,
	})
	baselineCheck(t, err)
	defer srv.Stop()

	assertExtendedFields := func(step string, d MangaDetail) {
		t.Helper()
		if !slices.Equal(d.Originals, []string{"BlueArchive"}) ||
			!slices.Equal(d.Characters, []string{"Hina", "Ako"}) ||
			d.Likes != "2.4K" || d.Views != "9.8K" ||
			d.PubDate != "2025-11-01" || d.UpdateDate != "2026-01-15" ||
			d.PageCount != 64 || d.CommentCount != 18 {
			t.Fatalf("%s 扩展资料字段丢失或不匹配: originals=%v characters=%v likes=%q views=%q pub=%q upd=%q pages=%d comments=%d",
				step, d.Originals, d.Characters, d.Likes, d.Views, d.PubDate, d.UpdateDate, d.PageCount, d.CommentCount)
		}
	}

	// 1. 在线拉取详情并写入本机 meta 缓存。
	var onlineDetail MangaDetail
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/detail?source=JM&id=43210", nil, http.StatusOK, &onlineDetail)
	if onlineDetail.FromOffline {
		t.Fatal("首次在线详情不应标记为 FromOffline")
	}
	assertExtendedFields("在线详情", onlineDetail)

	// 2. 写入一份本地离线章节副本，断网后验证 GetDetail 回退、/v1/books/chapters 与 /v1/reader/offline 均保留 8 个扩展字段。
	readerTestCopy(t, srv.Service(), onlineDetail, 0)
	failUpstream.Store(true)

	var fallbackDetail MangaDetail
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/detail?source=JM&id=43210", nil, http.StatusOK, &fallbackDetail)
	if !fallbackDetail.FromOffline {
		t.Fatal("上游失败时应回退本机缓存目录")
	}
	assertExtendedFields("断网详情回退", fallbackDetail)

	var chaptersResp struct {
		Detail MangaDetail `json:"detail"`
		Total  int         `json:"total"`
	}
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/books/chapters?source=JM&id=43210", nil, http.StatusOK, &chaptersResp)
	assertExtendedFields("本机缓存章节接口", chaptersResp.Detail)

	var offlineResp struct {
		Detail MangaDetail `json:"detail"`
	}
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/reader/offline?source=JM&id=43210", nil, http.StatusOK, &offlineResp)
	if !offlineResp.Detail.FromOffline {
		t.Fatal("离线阅读入口应标记 FromOffline")
	}
	assertExtendedFields("离线阅读详情接口", offlineResp.Detail)

	// 3. 验证旧版不含扩展字段的 meta/*.json 无损兼容（零值反序列化不报错）。
	legacyKey := BookKey(JMSourceID, "10001")
	legacyCh := []ChapterSummary{{ID: "10001", Index: 0, Title: "旧章"}}
	bindChapters(legacyKey, "source:10001", legacyCh)
	legacyMeta := map[string]any{
		"sourceId":    JMSourceID,
		"bookId":      "10001",
		"bookKey":     legacyKey,
		"title":       "旧版元数据作品",
		"coverUrl":    "jm-cover://10001",
		"description": "旧简介",
		"defaultMode": "paged",
		"chapters":    legacyCh,
	}
	baselineCheck(t, writeJSONAtomic(filepath.Join(root, "meta", StableHash(legacyKey)+".json"), legacyMeta))

	var legacyChaptersResp struct {
		Detail MangaDetail `json:"detail"`
	}
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/books/chapters?source=JM&id=10001", nil, http.StatusOK, &legacyChaptersResp)
	if legacyChaptersResp.Detail.Title != "旧版元数据作品" || legacyChaptersResp.Detail.PageCount != 0 || len(legacyChaptersResp.Detail.Originals) != 0 {
		t.Fatalf("旧版 meta 兼容读取异常: %+v", legacyChaptersResp.Detail)
	}
}

func TestReadLaterCRUDCustomCoverProjectionAndMoveToShelf(t *testing.T) {
	root := t.TempDir()
	src := &stubSource{name: "rsrc"}
	srv, err := StartServer(ServiceOptions{
		DataDir:        root,
		GeneralSources: []sources.Source{src},
	})
	baselineCheck(t, err)
	defer srv.Stop()

	// 1. 初始列表为空数组。
	var listResp struct {
		Items []ReadLaterEntry `json:"items"`
	}
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/read-later", nil, http.StatusOK, &listResp)
	if len(listResp.Items) != 0 {
		t.Fatalf("初始稍后阅读应为空: %+v", listResp.Items)
	}

	// 2. upsert 两条记录并按 addedAtMs 倒序返回，重复 upsert 同一 bookKey 幂等更新。
	k1 := BookKey("rsrc", "rl-1")
	k2 := BookKey("rsrc", "rl-2")
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/read-later", map[string]any{
		"action": "upsert",
		"items": []ReadLaterEntry{
			{
				BookKey:     k1,
				SourceID:    "rsrc",
				BookID:      "rl-1",
				Title:       "第一本",
				CoverURL:    "https://orig.invalid/1.jpg",
				Authors:     []string{"作者甲"},
				Tags:        []string{"奇幻"},
				DefaultMode: "webtoon",
				AddedAtMs:   1000,
			},
			{
				BookKey:     k2,
				SourceID:    "rsrc",
				BookID:      "rl-2",
				Title:       "第二本",
				CoverURL:    "https://orig.invalid/2.jpg",
				DefaultMode: "webtoon",
				AddedAtMs:   2000,
			},
		},
	}, http.StatusOK, &listResp)
	if len(listResp.Items) != 2 || listResp.Items[0].BookKey != k2 || listResp.Items[1].BookKey != k1 {
		t.Fatalf("稍后阅读未按 addedAtMs 倒序返回: %+v", listResp.Items)
	}

	// 为 k1 上传自定义封面，验证读取时投影 customCoverUrl，但 read-later.json 原档仍保留原站封面。
	pngBytes := makeTestPNG(t, 12, 16, color.RGBA{R: 120, G: 80, B: 200, A: 255})
	var coverResp struct {
		CoverURL string `json:"coverUrl"`
	}
	rawCoverResp := doLoopbackRaw(t, srv, http.MethodPost, "/v1/books/custom-cover?source=rsrc&id=rl-1", pngBytes, "image/png", http.StatusOK)
	baselineCheck(t, json.Unmarshal(rawCoverResp, &coverResp))
	if !strings.HasPrefix(coverResp.CoverURL, customCoverSchemePrefix) {
		t.Fatalf("自定义封面 URL 异常: %s", coverResp.CoverURL)
	}

	doLoopbackJSON(t, srv, http.MethodGet, "/v1/read-later", nil, http.StatusOK, &listResp)
	if listResp.Items[1].CoverURL != coverResp.CoverURL {
		t.Fatalf("稍后阅读未投影生效的自定义封面: got=%q want=%q", listResp.Items[1].CoverURL, coverResp.CoverURL)
	}
	// 将投影后的条目再次回传 upsert，验证原档仍不写入 jove-custom-cover://。
	listResp.Items[1].AddedAtMs = 3000
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/read-later", map[string]any{
		"action": "upsert",
		"items":  []ReadLaterEntry{listResp.Items[1]},
	}, http.StatusOK, &listResp)
	if len(listResp.Items) != 2 || listResp.Items[0].BookKey != k1 {
		t.Fatalf("幂等更新时间戳后排序异常: %+v", listResp.Items)
	}
	rawDiskRL, err := os.ReadFile(filepath.Join(root, "read-later.json"))
	baselineCheck(t, err)
	if bytes.Contains(rawDiskRL, []byte(customCoverSchemePrefix)) || !bytes.Contains(rawDiskRL, []byte("https://orig.invalid/1.jpg")) {
		t.Fatalf("read-later.json 原档被自定义封面污染: %s", string(rawDiskRL))
	}

	// 删除自定义封面后应自动回退原站封面。
	doLoopbackJSON(t, srv, http.MethodDelete, "/v1/books/custom-cover?source=rsrc&id=rl-1", nil, http.StatusOK, nil)
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/read-later", nil, http.StatusOK, &listResp)
	if listResp.Items[0].CoverURL != "https://orig.invalid/1.jpg" {
		t.Fatalf("删除自定义封面后未回退原站封面: %+v", listResp.Items[0])
	}

	// 3. move_to_shelf：先把 k2 放入书架且设为分类 "追更中" + Following=true；k1 不在书架。
	// 同时预热 library/summary 生成 shelfView，验证转正后 shelfView 被置空刷新且 k2 原有追更/分类不被覆盖！
	baselineCheck(t, srv.Service().Store().UpsertShelf(ShelfEntry{
		BookKey:   k2,
		SourceID:  "rsrc",
		BookID:    "rl-2",
		Title:     "第二本（在架原名）",
		CoverURL:  "https://orig.invalid/2.jpg",
		Category:  "追更中",
		Following: true,
		AddedAtMs: 500,
	}))
	var snapBefore librarySnapshot
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/library/summary", nil, http.StatusOK, &snapBefore)
	if snapBefore.Total != 1 || srv.Service().Store().shelfView == nil {
		t.Fatalf("预热书架视图异常: %+v", snapBefore)
	}

	doLoopbackJSON(t, srv, http.MethodPost, "/v1/read-later", map[string]any{
		"action":   "move_to_shelf",
		"bookKeys": []string{k1, k2},
		"category": "精选收藏",
	}, http.StatusOK, &listResp)
	if len(listResp.Items) != 0 {
		t.Fatalf("move_to_shelf 后稍后阅读应已移除目标条目: %+v", listResp.Items)
	}
	if srv.Service().Store().shelfView != nil {
		t.Fatal("move_to_shelf 后必须置空 shelfView 以失效旧书架分页快照")
	}

	shelf1, ok1 := srv.Service().Store().GetShelfEntry(k1)
	shelf2, ok2 := srv.Service().Store().GetShelfEntry(k2)
	if !ok1 || shelf1.Category != "精选收藏" || !slices.Equal(shelf1.Authors, []string{"作者甲"}) {
		t.Fatalf("新转正入架条目信息不符: ok=%v entry=%+v", ok1, shelf1)
	}
	if !ok2 || shelf2.Category != "追更中" || !shelf2.Following || shelf2.AddedAtMs != 500 {
		t.Fatalf("已在架作品转正时覆盖了既有追更或分类: ok=%v entry=%+v", ok2, shelf2)
	}

	// 4. remove 与 clear。
	k3 := BookKey("rsrc", "rl-3")
	k4 := BookKey("rsrc", "rl-4")
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/read-later", map[string]any{
		"action": "upsert",
		"items": []ReadLaterEntry{
			{SourceID: "rsrc", BookID: "rl-3", Title: "三", DefaultMode: "webtoon", AddedAtMs: 10},
			{SourceID: "rsrc", BookID: "rl-4", Title: "四", DefaultMode: "webtoon", AddedAtMs: 20},
		},
	}, http.StatusOK, &listResp)
	if len(listResp.Items) != 2 {
		t.Fatalf("插入两条待删记录失败: %+v", listResp.Items)
	}
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/read-later", map[string]any{
		"action":   "remove",
		"bookKeys": []string{k3},
	}, http.StatusOK, &listResp)
	if len(listResp.Items) != 1 || listResp.Items[0].BookKey != k4 {
		t.Fatalf("remove 单条后剩余记录不符: %+v", listResp.Items)
	}
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/read-later", map[string]any{
		"action": "clear",
	}, http.StatusOK, &listResp)
	if len(listResp.Items) != 0 {
		t.Fatalf("clear 后应为空: %+v", listResp.Items)
	}
}

func TestSearchShortcutsAndKeywordBlocksValidationLimitsAndCorruptProtection(t *testing.T) {
	root := t.TempDir()
	srv, err := StartServer(ServiceOptions{
		DataDir:        root,
		GeneralSources: []sources.Source{},
	})
	baselineCheck(t, err)
	defer srv.Stop()

	// 1. SearchShortcut 校验、幂等更新、上限 50 条、单删与全清。
	for _, badSC := range []any{
		map[string]any{"label": "", "kind": "search", "query": "abc"},
		map[string]any{"label": "空搜", "kind": "search", "query": "   "},
		map[string]any{"label": "空标签", "kind": "tag", "query": ""},
		map[string]any{"label": "空编号", "kind": "id", "query": ""},
		map[string]any{"label": "坏类型", "kind": "popular", "query": "abc"},
		map[string]any{"label": "坏周期", "kind": "ranking", "period": "quarter"},
	} {
		doLoopbackJSON(t, srv, http.MethodPost, "/v1/search/shortcuts", badSC, http.StatusBadRequest, nil)
	}

	var scSave struct {
		Item  SearchShortcut   `json:"item"`
		Items []SearchShortcut `json:"items"`
	}
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/search/shortcuts", SearchShortcut{
		Label:       "纯爱标签",
		Kind:        "tag",
		Query:       "  PureLove  ",
		SourceID:    JMSourceID,
		CreatedAtMs: 1000,
	}, http.StatusOK, &scSave)
	firstID := scSave.Item.ID
	// 大小写不同但语义一致应命中同一稳定 ID 并更新 Label，不新增重复条目。
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/search/shortcuts", SearchShortcut{
		Label:    "纯爱精选",
		Kind:     "tag",
		Query:    "purelove",
		SourceID: JMSourceID,
	}, http.StatusOK, &scSave)
	if scSave.Item.ID != firstID || len(scSave.Items) != 1 || scSave.Item.Label != "纯爱精选" || scSave.Item.CreatedAtMs != 1000 {
		t.Fatalf("快捷方式未按幂等主键合并: %+v items=%d", scSave.Item, len(scSave.Items))
	}

	// 填满至 50 条上限，第 51 条全新快捷方式必须返回 400，但更新已有条目仍返回 200。
	for i := 1; i < maxSearchShortcuts; i++ {
		doLoopbackJSON(t, srv, http.MethodPost, "/v1/search/shortcuts", SearchShortcut{
			Label:       fmt.Sprintf("快捷-%d", i),
			Kind:        "search",
			Query:       fmt.Sprintf("kw-%d", i),
			SourceID:    "all",
			CreatedAtMs: int64(1000 + i),
		}, http.StatusOK, &scSave)
	}
	if len(scSave.Items) != maxSearchShortcuts {
		t.Fatalf("快捷方式数量应为 %d，实际 %d", maxSearchShortcuts, len(scSave.Items))
	}
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/search/shortcuts", SearchShortcut{
		Label: "超界第51条",
		Kind:  "weekly",
	}, http.StatusBadRequest, nil)
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/search/shortcuts", SearchShortcut{
		Label:    "纯爱精选v2",
		Kind:     "tag",
		Query:    "purelove",
		SourceID: JMSourceID,
	}, http.StatusOK, &scSave)

	var scList struct {
		Items []SearchShortcut `json:"items"`
	}
	doLoopbackJSON(t, srv, http.MethodDelete, "/v1/search/shortcuts?id="+firstID, nil, http.StatusOK, &scList)
	if len(scList.Items) != maxSearchShortcuts-1 {
		t.Fatalf("单删快捷方式后数量不符: %d", len(scList.Items))
	}
	doLoopbackJSON(t, srv, http.MethodDelete, "/v1/search/shortcuts", nil, http.StatusBadRequest, nil)
	doLoopbackJSON(t, srv, http.MethodDelete, "/v1/search/shortcuts?all=1", nil, http.StatusOK, &scList)
	if len(scList.Items) != 0 {
		t.Fatalf("清空快捷方式后应为空: %+v", scList.Items)
	}

	// 2. KeywordBlockRule 校验、无 ID 稳定哈希幂等更新、指定已存在 ID 编辑、上限 200 条与删除。
	for _, badKB := range []any{
		map[string]any{"pattern": "   "},
		map[string]any{"pattern": "NTR", "matchType": "regex"},
		map[string]any{"pattern": "NTR", "scope": "chapter"},
		map[string]any{"id": "bad-nonexistent-id", "pattern": "NTR"},
	} {
		doLoopbackJSON(t, srv, http.MethodPost, "/v1/blocks", badKB, http.StatusBadRequest, nil)
	}

	var kbSave struct {
		Item  KeywordBlockRule   `json:"item"`
		Items []KeywordBlockRule `json:"items"`
	}
	// 未传 enabled 时默认应为 true。
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/blocks", map[string]any{
		"pattern":     "  BL  ",
		"matchType":   "word",
		"scope":       "tag",
		"createdAtMs": 2000,
	}, http.StatusOK, &kbSave)
	ruleID := kbSave.Item.ID
	wantRuleID := makeKeywordBlockID("word", "tag", "BL")
	if ruleID != wantRuleID || !kbSave.Item.Enabled || kbSave.Item.Pattern != "BL" {
		t.Fatalf("新建屏蔽规则默认值或稳定 ID 错误: %+v", kbSave.Item)
	}

	// 未传 ID 再次提交同语义（不同大小写），应幂等命中同一 ID。
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/blocks", map[string]any{
		"pattern":   "bl",
		"matchType": "word",
		"scope":     "tag",
		"enabled":   false,
	}, http.StatusOK, &kbSave)
	if kbSave.Item.ID != ruleID || len(kbSave.Items) != 1 || kbSave.Item.Enabled {
		t.Fatalf("无 ID 幂等更新屏蔽规则异常: %+v len=%d", kbSave.Item, len(kbSave.Items))
	}

	// 指定已存在 ID 编辑 pattern / matchType / scope / enabled：保留原 ID 且不残留旧条目。
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/blocks", KeywordBlockRule{
		ID:        ruleID,
		Pattern:   "重口",
		MatchType: "tag_exact",
		Scope:     "all",
		Enabled:   true,
	}, http.StatusOK, &kbSave)
	if kbSave.Item.ID != ruleID || len(kbSave.Items) != 1 ||
		kbSave.Item.Pattern != "重口" || kbSave.Item.MatchType != "tag_exact" ||
		kbSave.Item.Scope != "all" || !kbSave.Item.Enabled || kbSave.Item.CreatedAtMs != 2000 {
		t.Fatalf("按已存在 ID 编辑屏蔽规则异常: %+v len=%d", kbSave.Item, len(kbSave.Items))
	}

	// 填满至 200 条上限，第 201 条新增返回 400。
	for i := 1; i < maxKeywordBlocks; i++ {
		doLoopbackJSON(t, srv, http.MethodPost, "/v1/blocks", KeywordBlockRule{
			Pattern:     fmt.Sprintf("block-%03d", i),
			MatchType:   "contains",
			Scope:       "title",
			Enabled:     true,
			CreatedAtMs: int64(2000 + i),
		}, http.StatusOK, &kbSave)
	}
	if len(kbSave.Items) != maxKeywordBlocks {
		t.Fatalf("屏蔽规则数量应为 %d，实际 %d", maxKeywordBlocks, len(kbSave.Items))
	}
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/blocks", KeywordBlockRule{
		Pattern:   "overflow-201",
		MatchType: "contains",
		Scope:     "all",
		Enabled:   true,
	}, http.StatusBadRequest, nil)

	var kbList struct {
		Items []KeywordBlockRule `json:"items"`
	}
	doLoopbackJSON(t, srv, http.MethodDelete, "/v1/blocks", nil, http.StatusBadRequest, nil)
	doLoopbackJSON(t, srv, http.MethodDelete, "/v1/blocks?id="+ruleID, nil, http.StatusOK, &kbList)
	if len(kbList.Items) != maxKeywordBlocks-1 {
		t.Fatalf("删除屏蔽规则后数量不符: %d", len(kbList.Items))
	}
	srv.Stop()

	// 3. 验证三项文件损坏时的只读原件保护（加载不报错、写请求返回 500 STORAGE_ERROR、原件字节零改动）。
	corruptRoot := t.TempDir()
	corruptFiles := map[string]string{
		"read-later.json":       `{"schemaVersion":99,"items":[]}`,
		"search-shortcuts.json": `{corrupt`,
		"keyword-blocks.json":   `{"schemaVersion":1,"items":[{"id":"dup","pattern":"a"},{"id":"dup","pattern":"b"}]}`,
	}
	for name, content := range corruptFiles {
		baselineCheck(t, os.WriteFile(filepath.Join(corruptRoot, name), []byte(content), 0o600))
	}
	srvCorrupt, err := StartServer(ServiceOptions{
		DataDir:        corruptRoot,
		GeneralSources: []sources.Source{&stubSource{name: "csrc"}},
	})
	baselineCheck(t, err)
	defer srvCorrupt.Stop()

	doLoopbackJSON(t, srvCorrupt, http.MethodPost, "/v1/read-later", map[string]any{
		"action": "clear",
	}, http.StatusInternalServerError, nil)
	doLoopbackJSON(t, srvCorrupt, http.MethodPost, "/v1/search/shortcuts", SearchShortcut{
		Label: "测试", Kind: "weekly",
	}, http.StatusInternalServerError, nil)
	doLoopbackJSON(t, srvCorrupt, http.MethodPost, "/v1/blocks", KeywordBlockRule{
		Pattern: "测试", MatchType: "contains", Scope: "all", Enabled: true,
	}, http.StatusInternalServerError, nil)
	doLoopbackJSON(t, srvCorrupt, http.MethodGet, "/v1/backup/export", nil, http.StatusInternalServerError, nil)

	for name, want := range corruptFiles {
		got, err := os.ReadFile(filepath.Join(corruptRoot, name))
		baselineCheck(t, err)
		if string(got) != want {
			t.Fatalf("损坏原件 %s 被意外改写: got=%q want=%q", name, string(got), want)
		}
	}
}

func TestDiscoverFavBackupExportLegacyCompatAndDualModeIdempotency(t *testing.T) {
	// 1. 源设备 A 准备稍后阅读、搜索快捷方式、编辑过的关键词屏蔽规则与新布尔设置，并导出 1.6 备份。
	rootA := t.TempDir()
	srvA, err := StartServer(ServiceOptions{
		DataDir:        rootA,
		GeneralSources: []sources.Source{&stubSource{name: "bsrc"}},
	})
	baselineCheck(t, err)
	defer srvA.Stop()

	doLoopbackJSON(t, srvA, http.MethodPatch, "/v1/settings",
		`{"baseRevision":0,"changes":{"translateTags":false,"showShelfQuickBar":false}}`,
		http.StatusOK, nil)

	kShared := BookKey("bsrc", "shared")
	kBackupOnly := BookKey("bsrc", "backup-only")
	doLoopbackJSON(t, srvA, http.MethodPost, "/v1/read-later", map[string]any{
		"action": "upsert",
		"items": []ReadLaterEntry{
			{
				BookKey:     kShared,
				SourceID:    "bsrc",
				BookID:      "shared",
				Title:       "共享作品（备份版标题）",
				CoverURL:    "https://backup.invalid/shared.jpg",
				Authors:     []string{"备份作者"},
				Tags:        []string{"备份标签"},
				DefaultMode: "webtoon",
				AddedAtMs:   5000,
			},
			{
				BookKey:     kBackupOnly,
				SourceID:    "bsrc",
				BookID:      "backup-only",
				Title:       "仅备份稍后读",
				CoverURL:    "https://backup.invalid/only.jpg",
				DefaultMode: "webtoon",
				AddedAtMs:   6000,
			},
		},
	}, http.StatusOK, nil)

	doLoopbackJSON(t, srvA, http.MethodPost, "/v1/search/shortcuts", SearchShortcut{
		Label:       "数字搜索备份标签",
		Kind:        "search",
		Query:       "9527",
		SourceID:    JMSourceID,
		CreatedAtMs: 4000,
	}, http.StatusOK, nil)
	doLoopbackJSON(t, srvA, http.MethodPost, "/v1/search/shortcuts", SearchShortcut{
		Label:       "JM月榜",
		Kind:        "ranking",
		Period:      "month",
		SourceID:    JMSourceID,
		CreatedAtMs: 4500,
	}, http.StatusOK, nil)

	var createdRule struct {
		Item KeywordBlockRule `json:"item"`
	}
	doLoopbackJSON(t, srvA, http.MethodPost, "/v1/blocks", KeywordBlockRule{
		Pattern:     "初始词",
		MatchType:   "contains",
		Scope:       "all",
		Enabled:     true,
		CreatedAtMs: 3000,
	}, http.StatusOK, &createdRule)
	// 编辑该规则使其 ID 与当前 pattern 的哈希不同，验证备份导出导入完整支持编辑后的稳定 ID！
	doLoopbackJSON(t, srvA, http.MethodPost, "/v1/blocks", KeywordBlockRule{
		ID:          createdRule.Item.ID,
		Pattern:     "编辑后词",
		MatchType:   "word",
		Scope:       "title",
		Enabled:     false,
		CreatedAtMs: 3000,
	}, http.StatusOK, nil)

	backupRaw := doLoopbackRaw(t, srvA, http.MethodGet, "/v1/backup/export", nil, "", http.StatusOK)
	var exported backupDocument
	baselineCheck(t, json.Unmarshal(backupRaw, &exported))
	if exported.CoreVersion != "2.0" || exported.SchemaVersion != 1 ||
		len(exported.ReadLater) != 2 || len(exported.SearchShortcuts) != 2 || len(exported.KeywordBlocks) != 1 {
		t.Fatalf("1.6 备份导出字段不完整: core=%s rl=%d sc=%d kb=%d",
			exported.CoreVersion, len(exported.ReadLater), len(exported.SearchShortcuts), len(exported.KeywordBlocks))
	}

	// 2. 验证 merge 模式合并与连续两次导入 100% 幂等（文件 SHA256 快照 0 变化）。
	setupTargetServer := func(t *testing.T) (*Server, string) {
		t.Helper()
		root := t.TempDir()
		srv, err := StartServer(ServiceOptions{
			DataDir:        root,
			GeneralSources: []sources.Source{&stubSource{name: "bsrc"}},
		})
		baselineCheck(t, err)
		t.Cleanup(srv.Stop)

		doLoopbackJSON(t, srv, http.MethodPost, "/v1/read-later", map[string]any{
			"action": "upsert",
			"items": []ReadLaterEntry{
				{
					BookKey:     kShared,
					SourceID:    "bsrc",
					BookID:      "shared",
					Title:       "共享作品（本机版标题）",
					CoverURL:    "https://local.invalid/shared.jpg",
					DefaultMode: "webtoon",
					AddedAtMs:   2000,
				},
				{
					BookKey:     BookKey("bsrc", "local-only"),
					SourceID:    "bsrc",
					BookID:      "local-only",
					Title:       "仅本机稍后读",
					DefaultMode: "webtoon",
					AddedAtMs:   7000,
				},
			},
		}, http.StatusOK, nil)
		doLoopbackJSON(t, srv, http.MethodPost, "/v1/search/shortcuts", SearchShortcut{
			Label:       "数字搜索本机标签",
			Kind:        "search",
			Query:       "9527",
			SourceID:    JMSourceID,
			CreatedAtMs: 1500,
		}, http.StatusOK, nil)
		doLoopbackJSON(t, srv, http.MethodPost, "/v1/blocks", KeywordBlockRule{
			ID:          createdRule.Item.ID,
			Pattern:     "本机保留词",
			MatchType:   "contains",
			Scope:       "tag",
			Enabled:     true,
			CreatedAtMs: 1200,
		}, http.StatusOK, nil)
		return srv, root
	}

	srvMerge, rootMerge := setupTargetServer(t)
	var prevMerge BackupPreview
	doLoopbackJSON(t, srvMerge, http.MethodPost, "/v1/backup/preview", backupRaw, http.StatusOK, &prevMerge)
	var resMerge1 BackupApplyResult
	doLoopbackJSON(t, srvMerge, http.MethodPost, "/v1/backup/apply", BackupApplyRequest{
		PreviewID:       prevMerge.PreviewID,
		Digest:          prevMerge.Digest,
		Mode:            "merge",
		IncludeSettings: true,
	}, http.StatusOK, &resMerge1)

	rlMerge := srvMerge.Service().Store().ListReadLater()
	scMerge := srvMerge.Service().Store().ListSearchShortcuts()
	kbMerge := srvMerge.Service().Store().ListKeywordBlocks()
	cfgMerge := srvMerge.Service().Store().Settings()
	if len(rlMerge) != 3 || len(scMerge) != 2 || len(kbMerge) != 1 {
		t.Fatalf("merge 模式集合数量异常: rl=%d sc=%d kb=%d", len(rlMerge), len(scMerge), len(kbMerge))
	}
	if *cfgMerge.TranslateTags || *cfgMerge.ShowShelfQuickBar {
		t.Fatalf("merge 模式未吸收非默认的布尔关闭偏好: %+v", cfgMerge)
	}
	// merge 保留本机已有标题/快捷方式标签与屏蔽规则开关，同时补齐缺失作者标签。
	if kbMerge[0].Pattern != "本机保留词" || !kbMerge[0].Enabled {
		t.Fatalf("merge 模式篡改了本机已有屏蔽规则: %+v", kbMerge[0])
	}

	snapAfterMerge1 := snapshotDirFiles(t, rootMerge)
	var resMerge2 BackupApplyResult
	doLoopbackJSON(t, srvMerge, http.MethodPost, "/v1/backup/apply", BackupApplyRequest{
		PreviewID:       prevMerge.PreviewID,
		Digest:          prevMerge.Digest,
		Mode:            "merge",
		IncludeSettings: true,
	}, http.StatusOK, &resMerge2)
	if resMerge2.AppliedSettings || !maps.Equal(snapAfterMerge1, snapshotDirFiles(t, rootMerge)) ||
		!reflect.DeepEqual(rlMerge, srvMerge.Service().Store().ListReadLater()) {
		t.Fatal("merge 模式连续第二次导入不幂等或产生了多余写盘")
	}

	// 3. 验证 prefer_backup 模式覆盖冲突与连续两次导入 100% 幂等。
	srvPrefer, rootPrefer := setupTargetServer(t)
	var prevPrefer BackupPreview
	doLoopbackJSON(t, srvPrefer, http.MethodPost, "/v1/backup/preview", backupRaw, http.StatusOK, &prevPrefer)
	doLoopbackJSON(t, srvPrefer, http.MethodPost, "/v1/backup/apply", BackupApplyRequest{
		PreviewID:       prevPrefer.PreviewID,
		Digest:          prevPrefer.Digest,
		Mode:            "prefer_backup",
		IncludeSettings: true,
	}, http.StatusOK, nil)

	rlPrefer := srvPrefer.Service().Store().ListReadLater()
	scPrefer := srvPrefer.Service().Store().ListSearchShortcuts()
	kbPrefer := srvPrefer.Service().Store().ListKeywordBlocks()
	if len(rlPrefer) != 3 || len(scPrefer) != 2 || len(kbPrefer) != 1 {
		t.Fatalf("prefer_backup 集合数量异常: rl=%d sc=%d kb=%d", len(rlPrefer), len(scPrefer), len(kbPrefer))
	}
	if kbPrefer[0].Pattern != "编辑后词" || kbPrefer[0].Enabled || kbPrefer[0].Scope != "title" {
		t.Fatalf("prefer_backup 未以备份屏蔽规则覆盖冲突项: %+v", kbPrefer[0])
	}
	var sharedRL ReadLaterEntry
	for _, item := range rlPrefer {
		if item.BookKey == kShared {
			sharedRL = item
		}
	}
	if sharedRL.Title != "共享作品（备份版标题）" || sharedRL.AddedAtMs != 5000 {
		t.Fatalf("prefer_backup 未以备份稍后阅读覆盖冲突项: %+v", sharedRL)
	}

	snapAfterPrefer1 := snapshotDirFiles(t, rootPrefer)
	var resPrefer2 BackupApplyResult
	doLoopbackJSON(t, srvPrefer, http.MethodPost, "/v1/backup/apply", BackupApplyRequest{
		PreviewID:       prevPrefer.PreviewID,
		Digest:          prevPrefer.Digest,
		Mode:            "prefer_backup",
		IncludeSettings: true,
	}, http.StatusOK, &resPrefer2)
	if resPrefer2.AppliedSettings || !maps.Equal(snapAfterPrefer1, snapshotDirFiles(t, rootPrefer)) {
		t.Fatal("prefer_backup 模式连续第二次导入不幂等或产生了多余写盘")
	}

	// 4. 验证旧版 1.4/1.5 备份（不含三项新集合及两项新设置字段）无损兼容导入且不清空本机新增集合。
	legacyBackup := `{"format":"jovecomic.backup","schemaVersion":1,"exportedAtMs":1000,"coreVersion":"1.4","settings":{"schemaVersion":1,"revision":1,"themeMode":"amoled","disabledSources":{},"proxyMode":"none","proxyHost":"","proxyPort":0,"readerBg":"auto","showPageIndicator":false,"webtoonPadding":0,"webtoonGap":false,"tapZoneMode":"edge","orientationLock":"auto","dimOverlay":0,"colorFilter":"none","shelfColumns":3,"shelfViewMode":"compact","shelfSortBy":"recent","shelfCategories":["默认"]},"shelf":[],"progress":[],"chapterMarks":[],"historyTimeline":[],"searchHistory":[]}`
	var prevLegacy BackupPreview
	doLoopbackJSON(t, srvPrefer, http.MethodPost, "/v1/backup/preview", legacyBackup, http.StatusOK, &prevLegacy)
	doLoopbackJSON(t, srvPrefer, http.MethodPost, "/v1/backup/apply", BackupApplyRequest{
		PreviewID:       prevLegacy.PreviewID,
		Digest:          prevLegacy.Digest,
		Mode:            "merge",
		IncludeSettings: true,
	}, http.StatusOK, nil)
	if len(srvPrefer.Service().Store().ListReadLater()) != 3 ||
		len(srvPrefer.Service().Store().ListSearchShortcuts()) != 2 ||
		len(srvPrefer.Service().Store().ListKeywordBlocks()) != 1 ||
		srvPrefer.Service().Store().Settings().ThemeMode != "amoled" {
		t.Fatal("导入旧版 1.4 备份异常或误清空了 0.8.0 新增持久化集合")
	}
}
