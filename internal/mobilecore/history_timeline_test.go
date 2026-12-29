package mobilecore

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"testing"
	"time"

	"jovecomic/internal/sources"
)

func doLoopbackJSON(t *testing.T, srv *Server, method, path string, body any, wantStatus int, out any) []byte {
	t.Helper()
	var reader io.Reader
	if body != nil {
		switch raw := body.(type) {
		case []byte:
			reader = bytes.NewReader(raw)
		case string:
			reader = bytes.NewBufferString(raw)
		default:
			data, err := json.Marshal(body)
			baselineCheck(t, err)
			reader = bytes.NewReader(data)
		}
	}
	req, err := http.NewRequest(method, "http://"+srv.Addr()+path, reader)
	baselineCheck(t, err)
	req.Header.Set("X-Jove-Token", srv.Token())
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := http.DefaultClient.Do(req)
	baselineCheck(t, err)
	defer resp.Body.Close()
	respBytes, err := io.ReadAll(resp.Body)
	baselineCheck(t, err)
	if resp.StatusCode != wantStatus {
		t.Fatalf("%s %s status=%d, want=%d, body=%s", method, path, resp.StatusCode, wantStatus, string(respBytes))
	}
	if out != nil {
		baselineCheck(t, json.Unmarshal(respBytes, out))
	}
	return respBytes
}

func TestHistoryLegacyUpgradeFromProgressOnly(t *testing.T) {
	root := t.TempDir()
	// 仅预置旧版 progress/*.json（无 history.json 与 history-timeline.json）模拟旧库升级。
	a1 := ReadingAnchor{
		SchemaVersion:  1,
		BookKey:        "src::b1",
		SourceID:       "src",
		BookID:         "b1",
		ChapterID:      "c1",
		ChapterTitle:   "第1话",
		ImageIndex:     2,
		TotalInChapter: 10,
		RelativeOffset: 0.4,
		ViewportAnchor: 0.5,
		ReadingMode:    "webtoon",
		UpdatedAtMs:    1000,
	}
	a2 := ReadingAnchor{
		SchemaVersion:  1,
		BookKey:        "src::b2",
		SourceID:       "src",
		BookID:         "b2",
		ChapterID:      "c5",
		ChapterTitle:   "第5话",
		ImageIndex:     1,
		TotalInChapter: 8,
		RelativeOffset: 0.25,
		ViewportAnchor: 0.5,
		ReadingMode:    "paged",
		UpdatedAtMs:    3000,
	}
	baselineCheck(t, writeJSONAtomic(
		filepath.Join(root, "progress", StableHash(a1.BookKey)+".json"),
		progressRecord{ReadingAnchor: a1, Title: "旧书一", CoverURL: "cov1"},
	))
	baselineCheck(t, writeJSONAtomic(
		filepath.Join(root, "progress", StableHash(a2.BookKey)+".json"),
		progressRecord{ReadingAnchor: a2, Title: "旧书二", CoverURL: "cov2"},
	))

	store, err := NewLocalStore(root)
	baselineCheck(t, err)

	items := store.ListHistory()
	if len(items) != 2 {
		t.Fatalf("升级后初始时间线条数错误: got %d, want 2", len(items))
	}
	if items[0].BookKey != "src::b2" || items[0].ReadAtMs != 3000 || items[0].EventID == "" || items[0].Title != "旧书二" {
		t.Fatalf("首条升级历史不符: %+v", items[0])
	}
	if items[1].BookKey != "src::b1" || items[1].ReadAtMs != 1000 || items[1].EventID == "" || items[1].Title != "旧书一" {
		t.Fatalf("次条升级历史不符: %+v", items[1])
	}

	// 验证 history-timeline.json 已在首次升级时原子落盘。
	var diskFile historyTimelineFile
	baselineCheck(t, readJSONFile(filepath.Join(root, "history-timeline.json"), &diskFile))
	if diskFile.SchemaVersion != 1 || len(diskFile.Items) != 2 || diskFile.Items[0].EventID != items[0].EventID {
		t.Fatalf("落盘的 history-timeline.json 内容异常: %+v", diskFile)
	}
}

func TestHistoryMergeWindowAndCrossDayBoundaries(t *testing.T) {
	root := t.TempDir()
	store, err := NewLocalStore(root)
	baselineCheck(t, err)

	bookKey := "src::manga1"
	edA := StableHash(bookKey + "\x00source:1\x00")
	edB := StableHash(bookKey + "\x00source:1\x00raw")
	ch1KeyA := chapterIdentity(bookKey, edA, "ch1")
	ch2KeyA := chapterIdentity(bookKey, edA, "ch2")
	ch1KeyB := chapterIdentity(bookKey, edB, "ch1")

	baseDay := time.Date(2026, 12, 16, 10, 0, 0, 0, time.Local)
	makeAnchor := func(chID, edKey, chKey string, offset float64, ts time.Time) ReadingAnchor {
		return ReadingAnchor{
			SchemaVersion:  1,
			BookKey:        bookKey,
			SourceID:       "src",
			BookID:         "manga1",
			ChapterID:      chID,
			ChapterTitle:   chID,
			EditionKey:     edKey,
			ChapterKey:     chKey,
			ImageIndex:     1,
			TotalInChapter: 20,
			RelativeOffset: offset,
			ViewportAnchor: 0.5,
			ReadingMode:    "webtoon",
			UpdatedAtMs:    ts.UnixMilli(),
		}
	}

	// 1. 同书同章 10 分钟内连续推进 3 次 -> 合并为 1 条最新记录。
	t0 := baseDay
	t1 := baseDay.Add(10 * time.Minute)
	t2 := baseDay.Add(20 * time.Minute)
	baselineCheck(t, store.SaveProgress(makeAnchor("ch1", edA, ch1KeyA, 0.1, t0), "测试漫画", "cover1", ""))
	firstID := store.ListHistory()[0].EventID
	baselineCheck(t, store.SaveProgress(makeAnchor("ch1", edA, ch1KeyA, 0.5, t1), "测试漫画", "cover1", ""))
	baselineCheck(t, store.SaveProgress(makeAnchor("ch1", edA, ch1KeyA, 0.9, t2), "", "", "")) // 空标题自动从最近时间线补齐

	items := store.ListHistory()
	if len(items) != 1 {
		t.Fatalf("10 分钟内同书同章连续推进应合并为 1 条，实际 %d 条", len(items))
	}
	if items[0].EventID != firstID || items[0].Anchor.RelativeOffset != 0.9 || items[0].ReadAtMs != t2.UnixMilli() || items[0].Title != "测试漫画" {
		t.Fatalf("合并后的事件字段不正确: %+v", items[0])
	}

	// 2. 5 分钟后切换到第 2 话 -> 新增 1 条（共 2 条）。
	t3 := t2.Add(5 * time.Minute)
	baselineCheck(t, store.SaveProgress(makeAnchor("ch2", edA, ch2KeyA, 0.2, t3), "测试漫画", "cover1", ""))
	if got := len(store.ListHistory()); got != 2 {
		t.Fatalf("跨章阅读应新增时间线条目: got %d, want 2", got)
	}

	// 3. 2 分钟后阅读同 chapterID 但不同译本 EditionKey -> 新增 1 条（共 3 条）。
	t4 := t3.Add(2 * time.Minute)
	baselineCheck(t, store.SaveProgress(makeAnchor("ch1", edB, ch1KeyB, 0.3, t4), "测试漫画", "cover1", ""))
	if got := len(store.ListHistory()); got != 3 {
		t.Fatalf("异译本阅读不应合并到原译本: got %d, want 3", got)
	}

	// 4. 间隔 2 小时再次阅读 ch2（超过 30 分钟窗口）-> 新增 1 条（共 4 条）。
	t5 := t3.Add(2 * time.Hour)
	baselineCheck(t, store.SaveProgress(makeAnchor("ch2", edA, ch2KeyA, 0.8, t5), "测试漫画", "cover1", ""))
	if got := len(store.ListHistory()); got != 4 {
		t.Fatalf("超过 30 分钟窗口应新增条目: got %d, want 4", got)
	}

	// 5. 跨本地自然日午夜（23:50 与次日 00:05，虽仅相隔 15 分钟但跨日）-> 不合并，生成 2 条（共 6 条）。
	night := time.Date(2026, 12, 16, 23, 50, 0, 0, time.Local)
	nextMorning := time.Date(2026, 12, 17, 0, 5, 0, 0, time.Local)
	baselineCheck(t, store.SaveProgress(makeAnchor("ch2", edA, ch2KeyA, 0.4, night), "测试漫画", "cover1", ""))
	baselineCheck(t, store.SaveProgress(makeAnchor("ch2", edA, ch2KeyA, 0.7, nextMorning), "测试漫画", "cover1", ""))
	items = store.ListHistory()
	if len(items) != 6 {
		t.Fatalf("跨自然日午夜阅读应拆分为独立事件: got %d, want 6", len(items))
	}
	if items[0].ReadAtMs != nextMorning.UnixMilli() || items[1].ReadAtMs != night.UnixMilli() {
		t.Fatalf("时间线未按 ReadAtMs 严格倒序: [0]=%d [1]=%d", items[0].ReadAtMs, items[1].ReadAtMs)
	}

	// 验证兼容 history.json 按书去重仅保留 1 本最新快照。
	var legacy []HistoryEntry
	baselineCheck(t, readJSONFile(filepath.Join(root, "history.json"), &legacy))
	if len(legacy) != 1 || legacy[0].ReadAtMs != nextMorning.UnixMilli() {
		t.Fatalf("兼容 history.json 派生异常: %+v", legacy)
	}
}

func TestHistoryClearNoResurrectionAndPreservesAnchorsAndMarks(t *testing.T) {
	root := t.TempDir()
	src := &stubSource{name: "histsrc"}

	// 先启动服务建立包含已读标记、书签、v2 会话锚点与多条时间线事件的完整书库。
	srv, err := StartServer(ServiceOptions{
		DataDir:        root,
		GeneralSources: []sources.Source{src},
	})
	baselineCheck(t, err)
	stopped := false
	defer func() {
		if !stopped {
			srv.Stop()
		}
	}()
	_, err = srv.Service().SetSourceEnabled(JMSourceID, false)
	baselineCheck(t, err)

	// 为 book1 构造完整目录、离线页、v2 精确续读锚点、已读读标与书签。
	d1 := MangaDetail{
		SourceID:    src.name,
		BookID:      "book1",
		BookKey:     BookKey(src.name, "book1"),
		Title:       "第一本书",
		CoverURL:    "http://example.com/1.jpg",
		DefaultMode: "webtoon",
		Chapters: []ChapterSummary{
			{ID: "c1", Index: 0, Title: "第1话"},
			{ID: "c2", Index: 1, Title: "第2话"},
		},
	}
	bindChapters(d1.BookKey, "source:book1", d1.Chapters)
	baselineCheck(t, srv.Service().Store().SaveBookMeta(d1))
	baselineCheck(t, srv.Service().Store().UpsertShelf(ShelfEntry{
		BookKey:  d1.BookKey,
		SourceID: d1.SourceID,
		BookID:   d1.BookID,
		Title:    d1.Title,
		CoverURL: d1.CoverURL,
		Category: "追更中",
	}))
	readerTestCopy(t, srv.Service(), d1, 0)
	readerTestCopy(t, srv.Service(), d1, 1)

	proj, err := srv.Service().cachedCatalog(d1.SourceID, d1.BookID)
	baselineCheck(t, err)
	baselineCheck(t, srv.Service().changeChapters(catalogCommand(proj, "read", proj.Chapters[0])))
	proj, err = srv.Service().cachedCatalog(d1.SourceID, d1.BookID)
	baselineCheck(t, err)
	baselineCheck(t, srv.Service().changeChapters(catalogCommand(proj, "bookmark", proj.Chapters[1])))

	// 通过阅读会话提交 book1 的第 1 话与第 2 话，生成 2 条 v2 历史事件。
	proj, err = srv.Service().cachedCatalog(d1.SourceID, d1.BookID)
	baselineCheck(t, err)
	r1 := readerTestStart(t, srv.Service(), readerTestOpen(proj, 0, 1))
	readerTestServe(t, srv.Service(), r1, 0)
	baselineCheck(t, srv.Service().commitReader(readerTestCommit(r1, 0, 1)))
	w2 := readerTestMove(t, srv.Service(), readerTestWindow(r1, 90, 1), "ok")
	readerTestServe(t, srv.Service(), w2, 0)
	c2 := readerTestCommit(w2, 0, 2)
	c2.Anchor.RelativeOffset = 0.68
	baselineCheck(t, srv.Service().commitReader(c2))
	srv.Service().closeReader(r1.ReaderID)

	// 另存 book2 的进度，生成第 3 条历史事件。
	a2 := ReadingAnchor{
		BookKey:        BookKey(src.name, "book2"),
		SourceID:       src.name,
		BookID:         "book2",
		ChapterID:      "b2c1",
		ChapterTitle:   "序章",
		RelativeOffset: 0.35,
		UpdatedAtMs:    time.Now().Add(time.Minute).UnixMilli(),
	}
	baselineCheck(t, srv.Service().Store().SaveProgress(a2, "第二本书", "cov2", ""))

	// 通过 GET /v1/history 检查共 3 条历史。
	var histResp struct {
		Items []HistoryEntry `json:"items"`
	}
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/history", nil, http.StatusOK, &histResp)
	if len(histResp.Items) != 3 {
		t.Fatalf("期望 3 条历史事件，实际 %d 条: %+v", len(histResp.Items), histResp.Items)
	}

	// 空目标请求应返回 400 INVALID_TARGET。
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/history/clear", map[string]any{}, http.StatusBadRequest, nil)

	// 1. 单条删除：删除 book1 较早的一条事件（第 1 话）。
	targetEventID := histResp.Items[2].EventID
	var clearResp struct {
		OK    bool           `json:"ok"`
		Items []HistoryEntry `json:"items"`
	}
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/history/clear", map[string]any{
		"eventId": targetEventID,
	}, http.StatusOK, &clearResp)
	if !clearResp.OK || len(clearResp.Items) != 2 {
		t.Fatalf("单条删除后剩余条数错误: %+v", clearResp)
	}
	for _, it := range clearResp.Items {
		if it.EventID == targetEventID {
			t.Fatalf("目标事件未被删除: %s", targetEventID)
		}
	}

	// 2. 按书删除：删除 book2 的历史。
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/history/clear", map[string]any{
		"bookKey": a2.BookKey,
	}, http.StatusOK, &clearResp)
	if len(clearResp.Items) != 1 || clearResp.Items[0].BookKey != d1.BookKey {
		t.Fatalf("按书删除后剩余条目不符: %+v", clearResp.Items)
	}
	if pos2, ok := srv.Service().Store().GetAnchor(a2.BookKey); !ok || pos2.RelativeOffset != 0.35 {
		t.Fatalf("按书删除历史误伤了续读锚点: ok=%v pos=%+v", ok, pos2)
	}

	// 3. 全量清空：all=true。
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/history/clear", map[string]any{
		"all": true,
	}, http.StatusOK, &clearResp)
	if !clearResp.OK || len(clearResp.Items) != 0 {
		t.Fatalf("全量清空后应为空切片: %+v", clearResp)
	}

	// 关闭服务并冷启动重开 NewLocalStore + StartServer，验证绝不从 progress/*.json 复活！
	srv.Stop()
	stopped = true

	reopenedStore, err := NewLocalStore(root)
	baselineCheck(t, err)
	if got := reopenedStore.ListHistory(); len(got) != 0 {
		t.Fatalf("重启 NewLocalStore 后已清空的历史从 progress/*.json 复活了: %+v", got)
	}
	if anchor1, ok := reopenedStore.GetAnchor(d1.BookKey); !ok || anchor1.SchemaVersion != 2 || anchor1.RelativeOffset != 0.68 {
		t.Fatalf("清空历史后 book1 的 v2 权威续读锚点受损: ok=%v anchor=%+v", ok, anchor1)
	}
	if anchor2, ok := reopenedStore.GetAnchor(a2.BookKey); !ok || anchor2.RelativeOffset != 0.35 {
		t.Fatalf("清空历史后 book2 的续读锚点受损: ok=%v anchor=%+v", ok, anchor2)
	}

	srv2, err := StartServer(ServiceOptions{
		DataDir:        root,
		GeneralSources: []sources.Source{src},
	})
	baselineCheck(t, err)
	defer srv2.Stop()

	doLoopbackJSON(t, srv2, http.MethodGet, "/v1/history", nil, http.StatusOK, &histResp)
	if len(histResp.Items) != 0 {
		t.Fatalf("重启 StartServer 后 /v1/history 非空: %+v", histResp.Items)
	}

	var boot bootstrapData
	doLoopbackJSON(t, srv2, http.MethodGet, "/v1/bootstrap", nil, http.StatusOK, &boot)
	if len(boot.Recent) != 0 || boot.MoreHistory {
		t.Fatalf("重启后 bootstrap.recent 不应复活已清空历史: %+v", boot.Recent)
	}

	afterDetail, err := srv2.Service().cachedCatalog(d1.SourceID, d1.BookID)
	baselineCheck(t, err)
	if afterDetail.Anchor == nil || afterDetail.Anchor.RelativeOffset != 0.68 ||
		afterDetail.Chapters[0].ReadState != "read" || !afterDetail.Chapters[1].Bookmarked {
		t.Fatalf("清空历史误伤了 catalog 已读标记、书签或详情续读位置: %+v", afterDetail)
	}
}

func TestHistoryCorruptTimelineReadOnlyProtection(t *testing.T) {
	root := t.TempDir()
	timelineFile := filepath.Join(root, "history-timeline.json")
	corruptBytes := []byte(`{"schemaVersion": 99, "items": []}`)
	baselineCheck(t, os.WriteFile(timelineFile, corruptBytes, 0o600))

	store, err := NewLocalStore(root)
	baselineCheck(t, err)
	if !errors.Is(store.ClearHistory("", "", true), errLibraryStorage) {
		t.Fatal("未知高版本 history-timeline.json 未拒绝覆写")
	}
	diskAfter, err := os.ReadFile(timelineFile)
	baselineCheck(t, err)
	if !bytes.Equal(diskAfter, corruptBytes) {
		t.Fatal("受保护的 history-timeline.json 原件被改写")
	}
}

func TestSearchHistoryLoopbackDedupeLimitAndPersistence(t *testing.T) {
	root := t.TempDir()
	srv, err := StartServer(ServiceOptions{
		DataDir:        root,
		GeneralSources: []sources.Source{},
	})
	baselineCheck(t, err)
	stopped := false
	defer func() {
		if !stopped {
			srv.Stop()
		}
	}()

	// 先写入一条阅读历史，验证搜索历史的增删清绝不干扰阅读历史。
	baselineCheck(t, srv.Service().Store().SaveProgress(ReadingAnchor{
		BookKey:     "s::1",
		SourceID:    "s",
		BookID:      "1",
		ChapterID:   "c1",
		UpdatedAtMs: 100,
	}, "阅读样书", "", ""))

	var resp struct {
		OK    bool                `json:"ok"`
		Items []SearchHistoryItem `json:"items"`
	}
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/search/history", nil, http.StatusOK, &resp)
	if len(resp.Items) != 0 {
		t.Fatalf("初始搜索历史应为空: %+v", resp.Items)
	}

	// 非法参数拒绝。
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/search/history", map[string]any{
		"action": "record",
		"query":  "   ",
	}, http.StatusBadRequest, nil)
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/search/history", map[string]any{
		"action": "record",
		"query":  "naruto",
		"kind":   "unknown_kind",
	}, http.StatusBadRequest, nil)
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/search/history", map[string]any{
		"action": "bogus",
	}, http.StatusBadRequest, nil)

	// 大小写与空白归一去重，以及跨 kind / sourceId 区分。
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/search/history", map[string]any{
		"action": "record",
		"query":  "  One Piece  ",
	}, http.StatusOK, &resp)
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/search/history", map[string]any{
		"action": "record",
		"query":  "Bleach",
		"kind":   "tag",
	}, http.StatusOK, &resp)
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/search/history", map[string]any{
		"action": "record",
		"query":  "one piece",
	}, http.StatusOK, &resp)
	if len(resp.Items) != 2 || resp.Items[0].Query != "one piece" || resp.Items[0].Kind != "search" || resp.Items[1].Query != "Bleach" {
		t.Fatalf("去重或移至队首顺序错误: %+v", resp.Items)
	}

	// 写入 25 条验证上限 20 条。
	for i := 1; i <= 25; i++ {
		doLoopbackJSON(t, srv, http.MethodPost, "/v1/search/history", map[string]any{
			"action":   "record",
			"query":    fmt.Sprintf("Keyword-%02d", i),
			"kind":     "search",
			"sourceId": "JM",
		}, http.StatusOK, &resp)
	}
	if len(resp.Items) != 20 || resp.Items[0].Query != "Keyword-25" || resp.Items[19].Query != "Keyword-06" {
		t.Fatalf("搜索历史未严格裁剪至最近 20 条: len=%d first=%+v last=%+v", len(resp.Items), resp.Items[0], resp.Items[len(resp.Items)-1])
	}

	// 单条删除（大小写不敏感）。
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/search/history", map[string]any{
		"action": "delete",
		"query":  "keyword-20",
		"kind":   "search",
	}, http.StatusOK, &resp)
	if len(resp.Items) != 19 {
		t.Fatalf("单条删除搜索历史失败: len=%d", len(resp.Items))
	}

	// 重启验证跨会话持久化。
	srv.Stop()
	stopped = true

	srv2, err := StartServer(ServiceOptions{
		DataDir:        root,
		GeneralSources: []sources.Source{},
	})
	baselineCheck(t, err)
	defer srv2.Stop()

	doLoopbackJSON(t, srv2, http.MethodGet, "/v1/search/history", nil, http.StatusOK, &resp)
	if len(resp.Items) != 19 || resp.Items[0].Query != "Keyword-25" {
		t.Fatalf("重启后搜索历史丢失或顺序变化: %+v", resp.Items)
	}

	// 清空搜索历史，并确认阅读历史不受影响。
	doLoopbackJSON(t, srv2, http.MethodPost, "/v1/search/history", map[string]any{
		"action": "clear",
	}, http.StatusOK, &resp)
	if len(resp.Items) != 0 {
		t.Fatalf("清空搜索历史失败: %+v", resp.Items)
	}

	reopenedStore, err := NewLocalStore(root)
	baselineCheck(t, err)
	if got := reopenedStore.ListSearchHistory(); len(got) != 0 {
		t.Fatalf("清空后重开搜索历史应保持为空: %+v", got)
	}
	if rHist := reopenedStore.ListHistory(); len(rHist) != 1 || rHist[0].Title != "阅读样书" {
		t.Fatalf("搜索历史操作不应影响阅读历史: %+v", rHist)
	}
}
