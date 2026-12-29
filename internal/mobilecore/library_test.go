package mobilecore

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"testing"
	"time"

	"jovecomic/internal/sources"
)

// 直接经过正式路由和鉴权中间件；来源只使用内存夹具。
type libraryTestAPI struct {
	t       *testing.T
	s       *Service
	handler http.Handler
}

func newLibraryTestAPI(t *testing.T, opts ServiceOptions) libraryTestAPI {
	t.Helper()
	if opts.GeneralSources == nil {
		opts.GeneralSources = []sources.Source{}
	}
	s, err := NewService(opts)
	baselineCheck(t, err)
	t.Cleanup(s.Close)
	if !s.store.IsSourceDisabled(JMSourceID) {
		_, err := s.SetSourceEnabled(JMSourceID, false)
		baselineCheck(t, err)
	}
	server := &Server{svc: s, token: "fixture"}
	mux := http.NewServeMux()
	server.registerRoutes(mux)
	return libraryTestAPI{t, s, server.authMiddleware(mux)}
}

func (a libraryTestAPI) call(path string, body any, status int, out any) {
	a.t.Helper()
	method := http.MethodGet
	var buf bytes.Buffer
	if body != nil {
		method = http.MethodPost
		baselineCheck(a.t, json.NewEncoder(&buf).Encode(body))
	}
	r := httptest.NewRequest(method, "/v1/library/"+path, &buf)
	r.Header.Set("X-Jove-Token", "fixture")
	w := httptest.NewRecorder()
	a.handler.ServeHTTP(w, r)
	if w.Code != status {
		a.t.Fatalf("%s: %d, want %d: %s", path, w.Code, status, w.Body.String())
	}
	if out != nil {
		baselineCheck(a.t, json.Unmarshal(w.Body.Bytes(), out))
	}
}

func (a libraryTestAPI) summary() librarySnapshot {
	a.t.Helper()
	var page librarySnapshot
	a.call("summary?offset=0&limit=256", nil, 200, &page)
	if page.Items == nil || page.Revision == "" || len(page.Items) != page.Total {
		a.t.Fatalf("书架响应缺少快照：%+v", page)
	}
	return page
}

func (a libraryTestAPI) start(id string, keys ...string) string {
	a.t.Helper()
	var result libraryRefreshReport
	a.call("refresh", libraryRefreshRequest{OperationID: id, BookKeys: keys}, 200, &result)
	if result.TaskID == "" {
		a.t.Fatal("检查未返回任务号")
	}
	return result.TaskID
}

func (a libraryTestAPI) wait(id string) libraryRefreshReport {
	a.t.Helper()
	for deadline := time.Now().Add(5 * time.Second); time.Now().Before(deadline); {
		var report libraryRefreshReport
		a.call("refresh?taskId="+id, nil, 200, &report)
		if report.Done && report.Failures != nil {
			return report
		}
		time.Sleep(time.Millisecond)
	}
	a.t.Fatal("检查未结束")
	return libraryRefreshReport{}
}

func (a libraryTestAPI) follow(on bool, keys ...string) {
	a.t.Helper()
	rev := a.summary().Revision
	a.call("batch", libraryCommand{Action: "follow", OperationID: "follow-" + rev, BaseRevision: rev, BookKeys: keys, Following: &on}, 200, nil)
}

func TestLibraryLegacyBatchAndStablePages(t *testing.T) {
	root := t.TempDir()
	path := filepath.Join(root, "shelf.json")
	const legacy = `[
		{"bookKey":"src::b","sourceId":"src","bookId":"b","title":"同名","category":"自建","authors":["作者"]},
		{"bookKey":"src::a","sourceId":"src","bookId":"a","title":"同名","category":"追更中"}
	]`
	baselineCheck(t, os.WriteFile(path, []byte(legacy), 0600))
	a := newLibraryTestAPI(t, ServiceOptions{DataDir: root})
	store := a.s.store
	keys := []string{"src::a", "src::b"}
	var p1, p2 librarySnapshot
	a.call("summary?offset=0&limit=1", nil, 200, &p1)
	if p1.Total != 2 || len(p1.Items) != 1 || p1.Items[0].BookKey != keys[0] || p1.Items[0].Following || p1.Items[0].UnreadCount != nil {
		t.Fatalf("旧分类不代表追更，目录未知不报零：%+v", p1)
	}
	baselineCheck(t, store.SaveProgress(ReadingAnchor{SourceID: "src", BookID: "b", RelativeOffset: .62}, "同名", "", ""))
	page2 := "summary?offset=1&limit=1&revision=" + p1.Revision
	a.call(page2, nil, 200, &p2)
	if p2.Revision != p1.Revision || len(p2.Items) != 1 || p2.Items[0].BookKey != keys[1] || p2.Items[0].Anchor != nil {
		t.Fatalf("分页混入新排序或新锚点：%+v", p2)
	}
	a.call("summary?offset=1", nil, 400, nil)
	a.call("summary?limit=0", nil, 400, nil)
	a.call("refresh", libraryRefreshRequest{OperationID: "empty", BookKeys: nil}, 400, nil)
	a.call("refresh?taskId=unknown", nil, 400, nil)
	a.call("batch", libraryCommand{Action: "follow", OperationID: "null", BaseRevision: p1.Revision, BookKeys: keys}, 400, nil)
	for _, targets := range [][]string{nil, {keys[0], keys[0]}, {keys[0], "unknown"}} {
		a.call("batch", libraryCommand{Action: "remove", OperationID: "invalid", BaseRevision: p1.Revision, BookKeys: targets}, 400, nil)
	}
	if raw, err := os.ReadFile(path); err != nil || string(raw) != legacy {
		t.Fatalf("读取或无效命令改写了原书架：%v", err)
	}
	a.follow(true, keys...)
	a.call(page2, nil, 409, nil)
	view := a.summary()
	if !view.Items[0].Following || !view.Items[1].Following || view.Items[0].Category != "自建" || view.Items[1].Category != "追更中" {
		t.Fatalf("追更与分类未隔离：%+v", view.Items)
	}
	move := libraryCommand{Action: "move", OperationID: "move", BaseRevision: view.Revision, BookKeys: keys, Category: "归档"}
	before, err := os.ReadFile(path)
	baselineCheck(t, err)
	// 令目标父目录变成普通文件，原子写必然失败，不依赖系统权限或真实磁盘容量。
	store.root = path
	a.call("batch", move, 500, nil)
	if store.RemoveShelf(keys[0]) == nil || store.UpsertShelf(ShelfEntry{SourceID: "src", BookID: "c"}) == nil {
		t.Fatal("旧接口不应在落盘失败后发布候选")
	}
	store.root = root
	if raw, err := os.ReadFile(path); err != nil || !bytes.Equal(raw, before) || a.summary().Revision != view.Revision {
		t.Fatalf("失败操作污染了原件或内存快照：%v", err)
	}
	a.call("batch", move, 200, nil)
	updated := a.summary()
	a.call("batch", move, 200, nil)
	if a.summary().Revision != updated.Revision {
		t.Fatal("重放操作重复提交")
	}
	move.Category = "其他"
	a.call("batch", move, 409, nil)
	move.OperationID = "stale"
	a.call("batch", move, 409, nil)
	reopened, err := NewLocalStore(root)
	baselineCheck(t, err)
	items := reopened.ListShelf()
	if len(items) != 2 || items[0].Category != "归档" || items[1].Category != "归档" || !items[0].Following || !items[1].Following ||
		!slices.Equal(items[0].Authors, []string{"作者"}) || items[0].Anchor.RelativeOffset != .62 || len(reopened.ListHistory()) != 1 {
		t.Fatalf("批量分类未整体保存或损坏旧记录：%+v", items)
	}
}

func TestLibraryRefreshBaselineIdentityAndRemoval(t *testing.T) {
	src := &baselineSource{stubSource: &stubSource{name: "fixture", detail: sources.MangaInfo{Title: "离线样书"}}}
	for i := range 100 {
		src.chapters = append(src.chapters, sources.Chapter{Title: fmt.Sprintf("第%d话", i+1), URL: fmt.Sprintf("b0/c%d", i)})
	}
	opts, anchor, image := baselineLibrary(t, 1, src)
	key := anchor.BookKey
	a := newLibraryTestAPI(t, opts)
	if report := a.wait(a.start("off", key)); report.Checked != 0 || report.Failures[key] == "" || src.detailCalls.Load() != 0 {
		t.Fatalf("未主动开启的书不应请求来源：%+v", report)
	}
	a.follow(true, key)
	id := a.start("first", key)
	if a.start("first", key) != id {
		t.Fatal("重复操作号创建了新任务")
	}
	if report := a.wait(id); report.Checked != 1 || report.Added != 0 || len(report.Failures) != 0 || src.detailCalls.Load() != 1 {
		t.Fatalf("首检不应产生新增：%+v", report)
	}
	a.call("refresh", libraryRefreshRequest{OperationID: "first", BookKeys: []string{"other"}}, 409, nil)
	var empty struct{ Items []libraryUpdate }
	a.call("updates", nil, 200, &empty)
	if empty.Items == nil || len(empty.Items) != 0 {
		t.Fatal("无新增时必须返回空列表")
	}
	// 同样 100 话，撤下一话并补番外。打开详情时还会附加已下载的缺失项。
	src.chapters = append(src.chapters[1:], sources.Chapter{Title: "番外", URL: "b0/extra"})
	detail, err := a.s.GetDetail(t.Context(), src.name, "b0")
	baselineCheck(t, err)
	// 旧库与本轮在线目录可能各保留一个有离线文件的身份，不依赖缺失行数量。
	if !slices.ContainsFunc(detail.Chapters, func(ch ChapterSummary) bool { return ch.Missing && ch.ID == anchor.ChapterID }) ||
		a.summary().Items[0].NewlyAddedCount != 0 {
		t.Fatalf("应保留离线缺失项，且详情缓存不推进检查基线：目录共 %d 行", len(detail.Chapters))
	}
	extra := detail.Chapters[99]
	a.call("batch", libraryCommand{OperationID: "star", Action: "chapters", Mode: "bookmark", SourceID: src.name, BookID: "b0",
		EditionKey: extra.EditionKey, ChapterKeys: []string{extra.ChapterKey}, CatalogRevision: detail.CatalogRevision, StateRevision: &detail.StateRevision}, 200, nil)
	a.s.Close()
	a = newLibraryTestAPI(t, opts)
	if report := a.wait(a.start("next", key)); report.Checked != 1 || report.Added != 1 {
		t.Fatalf("同总数的插章必须按章键比较：%+v", report)
	}
	if report := a.wait(a.start("repeat", key)); report.Added != 0 || len(report.Failures) != 0 {
		t.Fatalf("重复检查重复报新：%+v", report)
	}
	_, err = a.s.SetSourceEnabled(src.name, false)
	baselineCheck(t, err)
	hits := src.detailCalls.Load()
	if report := a.wait(a.start("disabled", key)); report.Failures[key] == "" || src.detailCalls.Load() != hits {
		t.Fatalf("停用来源仍然被访问：%+v", report)
	}
	_, err = a.s.SetSourceEnabled(src.name, true)
	baselineCheck(t, err)
	chapters := src.chapters
	for _, bad := range []string{"offline", "empty", "partial"} {
		src.fail = bad == "offline"
		src.chapters = nil
		if bad == "partial" {
			src.chapters = []sources.Chapter{{Title: "残缺"}, chapters[0]}
		}
		if report := a.wait(a.start(bad, key)); report.Added != 0 || report.Failures[key] == "" {
			t.Fatalf("%s 回包不应推进检查：%+v", bad, report)
		}
	}
	src.chapters = append(chapters, sources.Chapter{Title: "第1话 Raw", URL: "b0/raw1"})
	if report := a.wait(a.start("raw", key)); report.Added != 0 || report.Checked != 1 {
		t.Fatalf("新版本的首检不能继承其他版本：%+v", report)
	}
	a.s.Close()
	a = newLibraryTestAPI(t, opts)
	var feed struct{ Items []libraryUpdate }
	a.call("updates", nil, 200, &feed)
	if len(feed.Items) != 1 || feed.Items[0].BookKey != key || feed.Items[0].ChapterKey != extra.ChapterKey ||
		feed.Items[0].ChapterID != "b0/extra" || feed.Items[0].Title != "番外" || feed.Items[0].AddedAtMs == 0 {
		t.Fatalf("检查失败或重开丢失新增事件：%+v", feed.Items)
	}
	view := a.summary()
	item := view.Items[0]
	if !item.Following || item.UnreadCount == nil || *item.UnreadCount != 101 || item.DownloadedChapters != 1 || item.NewlyAddedCount != 1 {
		t.Fatalf("书架统计混淆了未读、下载与新增：%+v", item)
	}
	a.call("batch", libraryCommand{Action: "remove", OperationID: "remove", BaseRevision: view.Revision, BookKeys: []string{key}}, 200, nil)
	detail, err = a.s.cachedCatalog(src.name, "b0")
	baselineCheck(t, err)
	if a.summary().Total != 0 || detail.InShelf || !detail.Chapters[99].Bookmarked || detail.Anchor.RelativeOffset != .62 || len(a.s.store.ListHistory()) != 1 {
		t.Fatal("移出书架破坏了书签、历史或进度")
	}
	baselineFirstImage(t, a.s, anchor, image)
}

func TestLibraryRefreshRestoredChaptersAfterReopen(t *testing.T) {
	src := &stubSource{name: "test", detail: sources.MangaInfo{Title: "样书"}}
	opts := ServiceOptions{DataDir: t.TempDir(), GeneralSources: []sources.Source{src}}
	a := newLibraryTestAPI(t, opts)
	const key = "test::book"
	baselineCheck(t, a.s.store.UpsertShelf(ShelfEntry{SourceID: src.name, BookID: "book"}))
	a.follow(true, key)
	check := func(id string, added int, chapters ...sources.Chapter) {
		t.Helper()
		src.chapters = chapters
		if report := a.wait(a.start(id, key)); report.Checked != 1 || report.Added != added || len(report.Failures) != 0 {
			t.Fatalf("%s 应新增 %d 话：%+v", id, added, report)
		}
	}
	first := sources.Chapter{Title: "第一话", URL: "a"}
	second := sources.Chapter{Title: "第二话", URL: "b"}
	extra := sources.Chapter{Title: "番外", URL: "c"}
	check("baseline", 0, first, second)
	check("removed", 0, first)
	a.s.Close()
	a = newLibraryTestAPI(t, opts)
	check("restored", 0, first, second)
	check("inserted", 1, first, extra)
	check("removed-again", 0, first)
	a.s.Close()
	a = newLibraryTestAPI(t, opts)
	check("restored-all", 0, first, second, extra)
	var feed struct{ Items []libraryUpdate }
	a.call("updates", nil, 200, &feed)
	if len(feed.Items) != 1 || feed.Items[0].ChapterID != extra.URL {
		t.Fatalf("恢复的基线章和已报章都不应产生新事件：%+v", feed.Items)
	}
}

func TestLibraryCompareKeepsSeenKeysAndEventTime(t *testing.T) {
	event := libraryUpdate{BookKey: "test::book", ChapterKey: "c", ChapterID: "old", Title: "番外", AddedAtMs: 123}
	old := libraryEditions{"v": {Keys: []string{"a", "c"}, Updates: []libraryUpdate{event}}}
	detail := MangaDetail{BookKey: event.BookKey, CatalogRevision: "rev", Chapters: []ChapterSummary{
		{EditionKey: "v", ChapterKey: "c", ID: "new", Title: "番外修订"},
		{EditionKey: "v", ChapterKey: "b", ID: "b", Title: "插章"},
		{EditionKey: "v", ChapterKey: "d", ID: "d", Title: "仅本地", Missing: true},
	}}
	next, added, err := old.compare(detail)
	baselineCheck(t, err)
	record := next["v"]
	if added != 1 || !slices.Equal(record.Keys, []string{"a", "b", "c"}) || len(record.Updates) != 2 || record.Updates[1].ChapterKey != "b" {
		t.Fatalf("已见键应有序去重，只报在线新章：%+v", record)
	}
	if got := record.Updates[0]; got.AddedAtMs != event.AddedAtMs || got.ChapterID != "new" || got.Title != "番外修订" {
		t.Fatalf("同键换链应保留原事件时间：%+v", got)
	}
	detail.Chapters = append(detail.Chapters, detail.Chapters[0])
	if _, _, err := old.compare(detail); err != errLibraryInvalid {
		t.Fatalf("同次在线目录重复键必须拒绝：%v", err)
	}
	if !slices.Equal(old["v"].Keys, []string{"a", "c"}) || !slices.Equal(old["v"].Updates, []libraryUpdate{event}) {
		t.Fatal("比较候选污染了已发布的索引")
	}
	// 兼容旧版快照：上次在线只剩 a，c 仅在已报事件中。
	legacy := libraryEditions{"v": {Keys: []string{"a"}, Updates: []libraryUpdate{event}}}
	detail.Chapters = []ChapterSummary{{EditionKey: "v", ChapterKey: "a", ID: "a", Title: "首话"}}
	restored, added, err := legacy.compare(detail)
	baselineCheck(t, err)
	if added != 0 || !slices.Equal(restored["v"].Keys, []string{"a", "c"}) || !slices.Equal(restored["v"].Updates, []libraryUpdate{event}) {
		t.Fatalf("旧索引遗漏的已报章应补回已见键，不重报：%+v", restored)
	}
}

func TestLibraryCheckWriteFailureKeepsPreviousBaseline(t *testing.T) {
	src := &stubSource{name: "test", detail: sources.MangaInfo{Title: "样书"}, chapters: []sources.Chapter{{Title: "首话", URL: "a"}}}
	root := t.TempDir()
	a := newLibraryTestAPI(t, ServiceOptions{DataDir: root, GeneralSources: []sources.Source{src}})
	store := a.s.store
	const key = "test::book"
	baselineCheck(t, store.UpsertShelf(ShelfEntry{SourceID: src.name, BookID: "book"}))
	a.follow(true, key)
	if report := a.wait(a.start("first", key)); report.Checked != 1 || report.Added != 0 {
		t.Fatalf("未建立基线：%+v", report)
	}
	src.chapters = append(src.chapters, sources.Chapter{Title: "第二话", URL: "b"})
	// 在独立故障目录中允许详情缓存写入，仅让检查索引替换失败。
	store.root = t.TempDir()
	baselineCheck(t, os.Mkdir(store.libraryChecksPath(), 0700))
	failed := a.wait(a.start("fail", key))
	store.root = root
	if failed.Failures[key] != errLibraryStorage.Error() || failed.Added != 0 || a.summary().Items[0].NewlyAddedCount != 0 {
		t.Fatalf("检查写入失败后仍发布了新增：%+v", failed)
	}
	if report := a.wait(a.start("retry", key)); report.Added != 1 || report.Checked != 1 {
		t.Fatalf("检查写入失败后仍推进了基线：%+v", report)
	}
}

func TestLibraryDamagedRecordsRemainReadOnly(t *testing.T) {
	for _, file := range []string{"shelf.json", "library-checks.json"} {
		t.Run(file, func(t *testing.T) {
			root := t.TempDir()
			path := filepath.Join(root, file)
			const original = `{"schemaVersion":999,"books":{}}`
			baselineCheck(t, os.WriteFile(path, []byte(original), 0600))
			a := newLibraryTestAPI(t, ServiceOptions{DataDir: root})
			a.call("summary", nil, 500, nil)
			a.call("refresh", libraryRefreshRequest{OperationID: "check", BookKeys: []string{"test::book"}}, 500, nil)
			if file == "shelf.json" && a.s.store.UpsertShelf(ShelfEntry{SourceID: "test", BookID: "book"}) == nil {
				t.Fatal("损坏的旧书架不应允许写入")
			}
			if raw, err := os.ReadFile(path); err != nil || string(raw) != original {
				t.Fatalf("不兼容的原件被改写：%v", err)
			}
		})
	}
}

// 来源在请求入口等待放行，同时响应停用、移出、关闭追更和服务退出。
type libraryGate struct {
	*stubSource
	started chan string
	release chan struct{}
}

func (src *libraryGate) GetMangaInfo(ctx context.Context, id string) (sources.MangaInfo, error) {
	src.started <- id
	select {
	case <-ctx.Done():
		return sources.MangaInfo{}, ctx.Err()
	case <-src.release:
		return sources.MangaInfo{Title: id}, nil
	}
}

func (src *libraryGate) wait(t *testing.T, id string) {
	t.Helper()
	select {
	case got := <-src.started:
		if got != id {
			t.Fatalf("同源顺序错误：%s，预期 %s", got, id)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("等待来源请求超时")
	}
}

func TestLibraryRefreshSourceQueueCancellationAndLateResults(t *testing.T) {
	gate := func(name string) *libraryGate {
		return &libraryGate{stubSource: &stubSource{name: name, chapters: []sources.Chapter{{Title: "首话", URL: "ch1"}}},
			started: make(chan string, 4), release: make(chan struct{}, 4)}
	}
	first, second := gate("first"), gate("second")
	a := newLibraryTestAPI(t, ServiceOptions{DataDir: t.TempDir(), GeneralSources: []sources.Source{first, second}})
	keys := []string{"first::a", "first::b", "second::a", "second::b"}
	for _, source := range []string{"first", "second"} {
		for _, id := range []string{"a", "b"} {
			baselineCheck(t, a.s.store.UpsertShelf(ShelfEntry{SourceID: source, BookID: id, Title: id}))
		}
	}
	a.follow(true, keys...)
	id := a.start("run", keys...)
	first.wait(t, "a")
	second.wait(t, "a")
	if len(first.started) != 0 || len(second.started) != 0 {
		t.Fatal("同源出现并发请求")
	}
	first.release <- struct{}{}
	first.wait(t, "b")
	// 第一本已取到有效目录，落盘前移出。另一来源停用再启用，排队项也不能恢复资格。
	a.call("batch", libraryCommand{Action: "remove", OperationID: "drop", BaseRevision: a.summary().Revision, BookKeys: keys[:1]}, 200, nil)
	_, err := a.s.SetSourceEnabled("second", false)
	baselineCheck(t, err)
	_, err = a.s.SetSourceEnabled("second", true)
	baselineCheck(t, err)
	first.release <- struct{}{}
	report := a.wait(id)
	if report.Checked != 1 || len(report.Failures) != 3 || report.Failures[keys[1]] != "" || len(second.started) != 0 {
		t.Fatalf("迟到结果或禁源请求未拦截：%+v", report)
	}
	var index libraryCheckIndex
	baselineCheck(t, readJSONFile(a.s.store.libraryChecksPath(), &index))
	if len(index.Books) != 1 || index.Books[keys[1]] == nil || a.summary().Total != 3 {
		t.Fatal("移出或停用后仍写入检查基线")
	}
	id = a.start("unfollow", keys[1])
	first.wait(t, "b")
	a.follow(false, keys[1])
	if a.wait(id).Failures[keys[1]] == "" {
		t.Fatal("关闭追更未取消在途请求")
	}
	id = a.start("shutdown", keys[2])
	second.wait(t, "a")
	a.s.Close()
	if a.wait(id).Failures[keys[2]] == "" {
		t.Fatal("服务关闭后仍发布检查结果")
	}
}
