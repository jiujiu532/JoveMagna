package mobilecore

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"slices"
	"sync/atomic"
	"testing"

	"jovecomic/internal/sources"
)

type fixtureCatalogSource struct {
	*baselineSource
	fetch func() ([]sources.Chapter, error)
}

func (s *fixtureCatalogSource) GetChapters(ctx context.Context, id, mangaID string) ([]sources.Chapter, error) {
	if s.fetch != nil {
		return s.fetch()
	}
	return s.stubSource.GetChapters(ctx, id, mangaID)
}

func newCatalogFixture(t *testing.T, n int) (*Service, *fixtureCatalogSource) {
	t.Helper()
	stub := &stubSource{name: "fixture", detail: sources.MangaInfo{Title: "目录样书", MangaID: "42", URL: "book"}}
	for i := 1; i <= n; i++ {
		stub.chapters = append(stub.chapters, sources.Chapter{Title: fmt.Sprintf("第 %d 话", i), URL: fmt.Sprintf("c%d", i)})
	}
	src := &fixtureCatalogSource{baselineSource: &baselineSource{stubSource: stub}}
	svc, err := NewService(ServiceOptions{DataDir: t.TempDir(), GeneralSources: []sources.Source{src}})
	baselineCheck(t, err)
	t.Cleanup(svc.Close)
	return svc, src
}

func fixtureDetail(t *testing.T, s *Service, online bool) MangaDetail {
	t.Helper()
	var d MangaDetail
	var err error
	if online {
		d, err = s.GetDetail(t.Context(), "fixture", "book")
	} else {
		d, err = s.cachedCatalog("fixture", "book")
	}
	baselineCheck(t, err)
	if d.FromOffline == online || d.CatalogRevision == "" || len(d.Chapters) == 0 {
		t.Fatalf("目录来源或修订不符合预期：online=%v warning=%q", online, d.Warning)
	}
	return d
}

func catalogCommand(d MangaDetail, mode string, chapters ...ChapterSummary) libraryCommand {
	c := libraryCommand{Action: "chapters", Mode: mode, SourceID: d.SourceID, BookID: d.BookID,
		EditionKey: chapters[0].EditionKey, CatalogRevision: d.CatalogRevision, StateRevision: &d.StateRevision}
	for _, ch := range chapters {
		c.ChapterKeys = append(c.ChapterKeys, ch.ChapterKey)
	}
	if mode == "autoRead" || mode == "autoProgress" {
		c.MarkRevision = &chapters[0].MarkRevision
	}
	return c
}

func TestCatalogPagesAndChapterSets(t *testing.T) {
	s, src := newCatalogFixture(t, 300)
	server := Server{svc: s}
	page := func(query string, status int) (*MangaDetail, int) {
		t.Helper()
		w := httptest.NewRecorder()
		r := httptest.NewRequest(http.MethodGet, "/v1/books/chapters?source=fixture&id=book"+query, nil)
		server.handleBookChapters(w, r)
		if w.Code != status {
			t.Fatalf("本机目录 %s 状态码 %d，预期 %d", query, w.Code, status)
		}
		var result struct {
			Detail *MangaDetail `json:"detail"`
			Total  int          `json:"total"`
		}
		baselineCheck(t, json.Unmarshal(w.Body.Bytes(), &result))
		return result.Detail, result.Total
	}
	if d, n := page("", 200); d != nil || n != 0 {
		t.Fatal("未获取的目录不应冒充空快照")
	}
	page("&offset=1", 400)
	page("&limit=-1", 400)
	d := fixtureDetail(t, s, true)
	first, total := page("&offset=0&limit=256", 200)
	next := fmt.Sprintf("&offset=256&limit=256&catalogRevision=%s&stateRevision=%d", d.CatalogRevision, d.StateRevision)
	last, n := page(next, 200)
	if total != 300 || n != 300 || !first.FromOffline || !slices.Equal(append(first.Chapters, last.Chapters...), d.Chapters) {
		t.Fatal("切片与正序目录不一致")
	}
	read := catalogCommand(d, "read", d.Chapters[:49]...)
	read.OperationID = "before-50"
	read.BeforeKey = d.Chapters[49].ChapterKey
	slices.Reverse(read.ChapterKeys)
	wrong := read
	wrong.ChapterKeys = slices.Clone(read.ChapterKeys)
	wrong.ChapterKeys[0] = read.BeforeKey
	if !errors.Is(s.changeChapters(wrong), errLibraryConflict) {
		t.Fatal("同数但包含本话的错误范围被接受")
	}
	baselineCheck(t, s.libraryBatch(read))
	baselineCheck(t, s.libraryBatch(read))
	if !errors.Is(s.libraryBatch(wrong), errLibraryConflict) {
		t.Fatal("重复操作号不能用于另一组章节")
	}
	page(next, 409)
	d = fixtureDetail(t, s, false)
	for i, ch := range d.Chapters {
		if (i < 49) != (ch.ReadState == "read") || (i < 49) != (ch.MarkRevision == 1) {
			t.Fatalf("标记此前已读范围错误：%+v", ch)
		}
	}
	baselineCheck(t, s.changeChapters(catalogCommand(d, "bookmark", d.Chapters[0], d.Chapters[58], d.Chapters[280])))
	d = fixtureDetail(t, s, false)
	filtered := catalogCommand(d, "read", d.Chapters[280], d.Chapters[58])
	filtered.AllMatching, filtered.Filters = true, []string{"unread", "bookmarked"}
	wrong = filtered
	wrong.ChapterKeys = []string{d.Chapters[0].ChapterKey, d.Chapters[58].ChapterKey}
	if !errors.Is(s.changeChapters(wrong), errLibraryConflict) {
		t.Fatal("仅按同数而非交集校验跨页全选")
	}
	baselineCheck(t, s.changeChapters(filtered))
	if got := s.catalogUnreadCounts()[d.BookKey]; got != 249 || src.detailCalls.Load() != 1 {
		t.Fatalf("目录分页、读标或未读数异常：未读 %d，回源 %d", got, src.detailCalls.Load())
	}
	d = fixtureDetail(t, s, false)
	pending := catalogCommand(d, "unread", d.Chapters[58])
	src.chapters = append([]sources.Chapter{{Title: "前传", URL: "prequel"}}, src.chapters...)
	updated := fixtureDetail(t, s, true)
	if !errors.Is(s.changeChapters(pending), errLibraryConflict) || updated.Chapters[59].ChapterKey != d.Chapters[58].ChapterKey ||
		updated.Chapters[59].ReadState != "read" || !updated.Chapters[59].Bookmarked || updated.Chapters[0].ReadState != "unread" {
		t.Fatal("插章后旧确认未失效或原章节状态按位置错配")
	}
}

func TestChapterManualAndAutomaticMarks(t *testing.T) {
	s, _ := newCatalogFixture(t, 3)
	anchor := ReadingAnchor{SourceID: "fixture", BookID: "book", ChapterID: "c3", ImageID: "img", RelativeOffset: 0.62}
	baselineCheck(t, s.store.SaveProgress(anchor, "样书", "", ""))
	d := fixtureDetail(t, s, true)
	if s.catalogUnreadCounts()[d.BookKey] != 3 {
		t.Fatal("不能从旧进度推断已读")
	}
	progress := catalogCommand(d, "autoProgress", d.Chapters[2])
	finish := catalogCommand(d, "autoRead", d.Chapters[2])
	baselineCheck(t, s.changeChapters(catalogCommand(d, "bookmark", d.Chapters[1])))
	if !errors.Is(s.changeChapters(catalogCommand(d, "read", d.Chapters[2])), errLibraryConflict) {
		t.Fatal("手动标记没有检查全书状态修订")
	}
	baselineCheck(t, s.changeChapters(progress))
	inProgress := fixtureDetail(t, s, false)
	if inProgress.Chapters[2].ReadState != "inProgress" || inProgress.Chapters[2].MarkRevision != 0 {
		t.Fatal("无关书签不应阻止在读，自动读标不推进手动修订")
	}
	baselineCheck(t, s.changeChapters(finish))
	baselineCheck(t, s.changeChapters(progress))
	read := fixtureDetail(t, s, false)
	if read.Chapters[2].ReadState != "read" || read.Chapters[2].MarkRevision != 0 || s.catalogUnreadCounts()[d.BookKey] != 2 {
		t.Fatal("迟到的在读不能回退已读")
	}
	baselineCheck(t, s.changeChapters(catalogCommand(read, "unread", read.Chapters[2])))
	if !errors.Is(s.changeChapters(finish), errLibraryConflict) {
		t.Fatal("旧会话的读完回包覆盖了手动未读")
	}
	reopened, err := NewService(ServiceOptions{DataDir: s.store.Root(), GeneralSources: []sources.Source{}})
	baselineCheck(t, err)
	defer reopened.Close()
	counts := reopened.catalogUnreadCounts()
	if counts[d.BookKey] != 3 {
		t.Fatal("重启后轻量索引丢失")
	}
	counts[d.BookKey] = 1000
	restored := fixtureDetail(t, reopened, false)
	if restored.Anchor == nil || restored.Anchor.RelativeOffset != 0.62 || !restored.Chapters[1].Bookmarked ||
		restored.Chapters[2].MarkRevision != 1 || restored.Chapters[2].ReadState != "unread" || reopened.catalogUnreadCounts()[d.BookKey] != 3 {
		t.Fatal("重开后书签、未读、原位置或索引隔离异常")
	}
}

func TestCatalogRejectsIncompleteLateAndDisabled(t *testing.T) {
	s, src := newCatalogFixture(t, 2)
	good := fixtureDetail(t, s, true)
	first := src.chapters[0]
	for _, bad := range [][]sources.Chapter{nil, {first, first}, {first, {Title: "无键"}}, {first, {URL: "no-title"}}} {
		src.chapters = bad
		d, err := s.GetDetail(t.Context(), "fixture", "book")
		if err != nil || !d.FromOffline || d.CatalogRevision != good.CatalogRevision || !slices.Equal(d.Chapters, good.Chapters) {
			t.Fatalf("残缺目录覆盖有效快照：%v", err)
		}
	}
	src.fetch = func() ([]sources.Chapter, error) { return []sources.Chapter{first}, sources.ErrPartialListing }
	if d, err := s.GetDetail(t.Context(), "fixture", "book"); err != nil || !d.FromOffline || len(d.Chapters) != 2 {
		t.Fatal("带错误的部分返回不应替换原目录")
	}
	started, release := make(chan struct{}), make(chan struct{})
	var calls atomic.Int32
	src.fetch = func() ([]sources.Chapter, error) {
		if calls.Add(1) == 1 {
			close(started)
			<-release
			return []sources.Chapter{{Title: "旧", URL: "old"}}, nil
		}
		return []sources.Chapter{{Title: "新", URL: "new"}}, nil
	}
	late := make(chan MangaDetail, 1)
	go func() {
		d, _ := s.GetDetail(t.Context(), "fixture", "book")
		late <- d
	}()
	<-started
	latest, err := s.GetDetail(t.Context(), "fixture", "book")
	close(release)
	stale := <-late
	if err != nil || latest.FromOffline || !stale.FromOffline || latest.CatalogRevision != stale.CatalogRevision || latest.Chapters[0].ID != "new" {
		t.Fatal("迟到请求覆盖了更晚发起的目录")
	}
	_, err = s.SetSourceEnabled("fixture", false)
	baselineCheck(t, err)
	d, err := s.GetDetail(t.Context(), "fixture", "book")
	if err != nil || !d.FromOffline || calls.Load() != 2 || d.CatalogRevision != latest.CatalogRevision {
		t.Fatal("停用来源后未直接返回本机目录")
	}
}

func TestCatalogTranslationSuffix(t *testing.T) {
	for _, pair := range [][2]string{{"[汉化组：甲]", "[汉化组：乙]"}, {"[译本A]", "[译本B]"}, {"【翻譯組: 01】", "【翻譯組: 02】"}} {
		t.Run(pair[0], func(t *testing.T) {
			s, src := newCatalogFixture(t, 0)
			src.chapters = []sources.Chapter{
				{Title: "第1话 " + pair[0], URL: "a"}, {Title: "第1话 " + pair[1], URL: "b"},
				{Title: "第2话 " + pair[0], URL: "c"},
			}
			d := fixtureDetail(t, s, true)
			a, b, c := d.Chapters[0], d.Chapters[1], d.Chapters[2]
			if a.EditionKey == b.EditionKey || a.EditionKey != c.EditionKey {
				t.Fatal("后置译名须区分版本，同一译本不能按话号拆分")
			}
			if s.changeChapters(catalogCommand(d, "read", a, b)) == nil {
				t.Fatal("不能同时提交两个译本的章节")
			}
			baselineCheck(t, s.changeChapters(catalogCommand(d, "bookmark", a)))
			baselineCheck(t, s.changeChapters(catalogCommand(d, "autoRead", a)))
			src.chapters[0].Title = b.Title
			next := fixtureDetail(t, s, true).Chapters
			if next[0].EditionKey != b.EditionKey || next[0].ChapterKey == a.ChapterKey || next[0].Bookmarked ||
				next[0].ReadState != "unread" || len(next) != 4 || !next[3].Missing || !next[3].Bookmarked || next[3].ChapterKey != a.ChapterKey {
				t.Fatal("同址变更译本时，读标或书签未留在原版")
			}
		})
	}
}

func TestCatalogEditionChangesAndMissing(t *testing.T) {
	s, src := newCatalogFixture(t, 0)
	src.chapters = []sources.Chapter{
		{Title: "第1话 [甲汉化组]", URL: "a"}, {Title: "第1话 [乙汉化组]", URL: "b"},
		{Title: "第1话 Raw", URL: "raw"}, {Title: "番外", URL: "extra"},
	}
	d := fixtureDetail(t, s, true)
	a, b, raw := d.Chapters[0], d.Chapters[1], d.Chapters[2]
	if a.EditionKey == b.EditionKey || a.EditionKey == raw.EditionKey || b.EditionKey == raw.EditionKey {
		t.Fatal("不同译本和 Raw 版未隔离")
	}
	if s.changeChapters(catalogCommand(d, "read", a, b)) == nil {
		t.Fatal("跨版本操作未被拒绝")
	}
	baselineCheck(t, s.changeChapters(catalogCommand(d, "bookmark", a)))
	baselineCheck(t, s.changeChapters(catalogCommand(d, "autoRead", a)))
	addOfflineReadChapter(t, s, "fixture", "book", "extra", 3, makeSamplePNG(t, 2, 3))
	src.chapters = []sources.Chapter{src.chapters[1], {Title: a.Title, URL: "new-a"}, src.chapters[2]}
	next := fixtureDetail(t, s, true)
	if next.CatalogRevision == d.CatalogRevision || len(next.Chapters) != 5 || next.Chapters[0].ChapterKey != b.ChapterKey ||
		next.Chapters[1].ChapterKey == a.ChapterKey || next.Chapters[1].ReadState != "unread" || next.Chapters[1].Bookmarked ||
		!next.Chapters[3].Missing || !next.Chapters[3].Bookmarked || next.Chapters[3].ChapterKey != a.ChapterKey ||
		!next.Chapters[4].Missing || !next.Chapters[4].Downloaded {
		t.Fatalf("换链串读标或丢失书签/离线章：%+v", next.Chapters)
	}
	off, ok := s.OfflineDetail("fixture", "book", "extra")
	if !ok || next.CatalogRevision != off.CatalogRevision || next.StateRevision != off.StateRevision || !slices.Equal(next.Chapters, off.Chapters) {
		t.Fatal("离线续读与详情的目录及状态必须一致")
	}
	baselineCheck(t, s.changeChapters(catalogCommand(next, "unbookmark", next.Chapters[3])))
	if len(fixtureDetail(t, s, false).Chapters) != 4 {
		t.Fatal("撤掉最后一份书签还留下不可访问的缺失章")
	}
}

func TestCatalogLegacyFilterAndStorageGuard(t *testing.T) {
	s, a, image, _ := offlineReadFixture(t, 1)
	if _, ok := s.catalogUnreadCounts()[a.BookKey]; ok {
		t.Fatal("未建索引的旧书不能报告假零")
	}
	d, ok := s.OfflineDetail(a.SourceID, a.BookID, "")
	if !ok || d.Chapters[0].ChapterKey == "" || d.Chapters[0].EditionKey == "" || s.catalogUnreadCounts()[a.BookKey] != 100 {
		t.Fatal("旧目录未按需补键并重建未读数")
	}
	cmd := catalogCommand(d, "validate", d.Chapters[0])
	cmd.AllMatching, cmd.Filters = true, []string{"downloaded", "unread"}
	baselineCheck(t, s.changeChapters(cmd))
	if _, err := os.Stat(s.marksPath(a.BookKey)); !os.IsNotExist(err) {
		t.Fatal("下载前校验不得写读标")
	}
	addOfflineReadChapter(t, s, a.SourceID, a.BookID, "b0/c1", 1, image)
	baselineCheck(t, writeJSONAtomic(s.downloader.manifestPath(a.BookKey, a.ChapterID), offlineChapterManifest{}))
	next, err := s.cachedCatalog(a.SourceID, a.BookID)
	baselineCheck(t, err)
	if next.StateRevision == d.StateRevision || !errors.Is(s.changeChapters(cmd), errLibraryConflict) {
		t.Fatal("已下载命中数不变但键集改变，确认必须失效")
	}
	cmd.StateRevision = &next.StateRevision
	if !errors.Is(s.changeChapters(cmd), errLibraryConflict) {
		t.Fatal("只比较修订而未核对筛选键集")
	}
	path := s.marksPath(a.BookKey)
	baselineCheck(t, writeJSONAtomic(path, map[string]any{"schemaVersion": 99}))
	before, err := os.ReadFile(path)
	baselineCheck(t, err)
	s.indexUnread(next, true)
	if !errors.Is(s.changeChapters(catalogCommand(next, "read", next.Chapters[0])), errLibraryStorage) {
		t.Fatal("未知状态版本未受保护")
	}
	unavailable, err := s.cachedCatalog(a.SourceID, a.BookID)
	baselineCheck(t, err)
	if !unavailable.MarksUnavailable || unavailable.Warning == "" || unavailable.Chapters[0].ReadState != "" || !unavailable.Chapters[1].Downloaded {
		t.Fatal("受损读标不能冒充未读，也不能阻断离线正文")
	}
	var persisted map[string]int
	baselineCheck(t, readJSONFile(s.unreadIndexPath(), &persisted))
	_, onDisk := persisted[a.BookKey]
	if _, inMemory := s.catalogUnreadCounts()[a.BookKey]; inMemory || onDisk {
		t.Fatal("损坏读标仍在投影旧的未读数")
	}
	after, err := os.ReadFile(path)
	if err != nil || !slices.Equal(before, after) {
		t.Fatal("未知状态版本被覆盖")
	}
}
