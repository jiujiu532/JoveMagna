package mobilecore

import (
	"context"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"

	"jovecomic/internal/sources"
)

type offlineReadSource struct {
	*baselineSource
	chapterCalls atomic.Int64
}

func (s *offlineReadSource) GetChapters(ctx context.Context, id, title string) ([]sources.Chapter, error) {
	s.chapterCalls.Add(1)
	return s.stubSource.GetChapters(ctx, id, title)
}

func (s *offlineReadSource) GetChapterImages(ctx context.Context, id string) ([]string, error) {
	s.chapterCalls.Add(1)
	return s.stubSource.GetChapterImages(ctx, id)
}

func (s *offlineReadSource) calls() int64 { return s.detailCalls.Load() + s.chapterCalls.Load() }

func offlineReadFixture(t testing.TB, books int) (*Service, ReadingAnchor, []byte, *offlineReadSource) {
	t.Helper()
	src := &offlineReadSource{baselineSource: &baselineSource{stubSource: &stubSource{name: "offline", fail: true}}}
	opts, a, want := baselineLibrary(t, books, src.baselineSource)
	opts.GeneralSources = []sources.Source{src}
	s, err := NewService(opts)
	baselineCheck(t, err)
	t.Cleanup(func() {
		s.Close()
		if calls := src.calls(); calls != 0 {
			t.Errorf("离线续读不应回源，实际调用 %d 次", calls)
		}
	})
	return s, a, want, src
}

func addOfflineReadChapter(t *testing.T, s *Service, source, book, chapter string, index int, image []byte) {
	t.Helper()
	key := BookKey(source, book)
	m := offlineChapterManifest{
		SchemaVersion: 1, BookKey: key, SourceID: source, BookID: book, BookTitle: "本机书名", DefaultMode: "paged",
		ChapterID: chapter, ChapterIndex: index, ChapterTitle: "本机章节", Revision: "sample-v1", CompletedAtMs: 1,
		Pages: []offlinePageRecord{{ImageID: "p001", FileName: "0001.png", Bytes: int64(len(image))}},
	}
	dir := s.downloader.chapterDir(key, chapter)
	baselineCheck(t, os.MkdirAll(dir, 0700))
	baselineCheck(t, os.WriteFile(filepath.Join(dir, m.Pages[0].FileName), image, 0600))
	baselineCheck(t, writeJSONAtomic(s.downloader.manifestPath(key, chapter), m))
}

func TestOfflineDetailResume(t *testing.T) {
	s, a, want, _ := offlineReadFixture(t, 1)
	_, err := s.store.SetSourceEnabled(a.SourceID, false)
	baselineCheck(t, err)
	// 下载时序号不同，不能用旧序号重排现有目录。传入的章节提示也不能覆盖正式位置。
	addOfflineReadChapter(t, s, a.SourceID, a.BookID, "b0/c1", 12, want)
	// 第三章只剩清单，不可标成已下载，也不能拖累目标章。
	broken, ok := s.downloader.LoadOfflineChapter(a.BookKey, a.ChapterID)
	if !ok {
		t.Fatal("缺少离线夹具")
	}
	broken.ChapterID = "b0/c2"
	baselineCheck(t, writeJSONAtomic(s.downloader.manifestPath(a.BookKey, broken.ChapterID), broken))
	d, ok := s.OfflineDetail(a.SourceID, a.BookID, "b0/c1")
	if !ok || !d.FromOffline || !d.InShelf || d.Anchor == nil || d.Anchor.ChapterID != a.ChapterID || d.Anchor.RelativeOffset != 0.62 {
		t.Fatalf("断网冷开未恢复书架或精确锚点：ok=%v anchor=%+v", ok, d.Anchor)
	}
	if len(d.Chapters) != 100 || !d.Chapters[0].Downloaded || d.Chapters[0].OfflinePages != 3 ||
		d.Chapters[1].ID != "b0/c1" || d.Chapters[1].Index != 1 || !d.Chapters[1].Downloaded || d.Chapters[2].Downloaded {
		t.Fatal("目录顺序、页数或相邻章状态错误")
	}
	baselineFirstImage(t, s, *d.Anchor, want)
}

func TestOfflineDetailWithoutMeta(t *testing.T) {
	s, a, want, _ := offlineReadFixture(t, 1)
	// 与历史中的书共用章节 ID，不能据此套用其他作品的位置。
	addOfflineReadChapter(t, s, a.SourceID, "b1", a.ChapterID, 9, want)
	addOfflineReadChapter(t, s, a.SourceID, "b1", "prev", 4, want)
	d, ok := s.OfflineDetail(a.SourceID, "b1", a.ChapterID)
	if !ok || !d.FromOffline || d.Anchor != nil || d.InShelf || d.BookKey != BookKey(a.SourceID, "b1") ||
		d.Title != "本机书名" || d.DefaultMode != "paged" || len(d.Chapters) != 2 ||
		d.Chapters[0].ID != "prev" || d.Chapters[1].ID != a.ChapterID || !d.Chapters[1].Downloaded {
		t.Fatalf("清单恢复身份、顺序或阅读偏好错误：%+v", d)
	}
	a.BookID, a.BookKey, a.TotalInChapter = d.BookID, d.BookKey, 1
	baselineCheck(t, s.store.SaveProgress(a, "", "", ""))
	d, ok = s.OfflineDetail(a.SourceID, a.BookID, "")
	if !ok || d.Anchor == nil || d.Anchor.RelativeOffset != 0.62 {
		t.Fatal("缺少元数据时未按权威锚点恢复目标章")
	}
	baselineFirstImage(t, s, *d.Anchor, want)
}

func TestOfflineDetailWithoutAnchor(t *testing.T) {
	s, a, want, _ := offlineReadFixture(t, 2)
	addOfflineReadChapter(t, s, a.SourceID, "b1", "b1/c1", 1, want)
	if _, ok := s.OfflineDetail(a.SourceID, "b1", ""); ok {
		t.Fatal("首章未下载，不能跳到其他已下载章节")
	}
	d, ok := s.OfflineDetail(a.SourceID, "b1", "b1/c1")
	if !ok || d.Anchor != nil || len(d.Chapters) != 100 || d.Chapters[0].Downloaded || !d.Chapters[1].Downloaded {
		t.Fatal("未按显式章节打开，或混入其他书的历史")
	}
	addOfflineReadChapter(t, s, a.SourceID, "b1", "b1/c0", 0, want)
	if d, ok := s.OfflineDetail(a.SourceID, "b1", ""); !ok || d.Anchor != nil || !d.Chapters[0].Downloaded {
		t.Fatal("无指定目标时应打开本机目录首章")
	}
}

func TestOfflineDetailRejectsInvalidAnchor(t *testing.T) {
	s, a, _, _ := offlineReadFixture(t, 1)
	for name, change := range map[string]func(*ReadingAnchor){
		"其他来源": func(a *ReadingAnchor) { a.SourceID = "other" },
		"其他作品": func(a *ReadingAnchor) { a.BookID = "b1" },
		"空章节":  func(a *ReadingAnchor) { a.ChapterID = "" },
		"缺章":   func(a *ReadingAnchor) { a.ChapterID = "b0/c1" },
		"图不符":  func(a *ReadingAnchor) { a.ImageID = "missing" },
		"页越界":  func(a *ReadingAnchor) { a.ImageIndex = a.TotalInChapter },
	} {
		t.Run(name, func(t *testing.T) {
			bad := a
			change(&bad)
			// 保留原历史、首章及显式提示，三者都不能替代失效的权威位置。
			baselineCheck(t, s.store.SaveProgress(bad, "", "", ""))
			if _, ok := s.OfflineDetail(a.SourceID, a.BookID, a.ChapterID); ok {
				t.Fatal("失效锚点被静默替换")
			}
		})
	}
}

func TestOfflineDetailRejectsInvalidCatalog(t *testing.T) {
	s, a, _, _ := offlineReadFixture(t, 2)
	other, ok := s.store.LoadBookMeta(BookKey(a.SourceID, "b1"))
	if !ok {
		t.Fatal("缺少目录夹具")
	}
	other.BookKey = a.BookKey
	other.Chapters[0].ID = a.ChapterID
	baselineCheck(t, s.store.SaveBookMeta(other))
	if _, ok := s.OfflineDetail(a.SourceID, a.BookID, ""); ok {
		t.Fatal("同键、同章节 ID 的异书目录不能用于续读")
	}
	other.BookID, other.Chapters[0].ID = a.BookID, "replaced"
	baselineCheck(t, s.store.SaveBookMeta(other))
	if _, ok := s.OfflineDetail(a.SourceID, a.BookID, ""); ok {
		t.Fatal("目录不含目标章时不能改读首章")
	}
	other.Chapters[0].ID, other.Chapters[1].ID = a.ChapterID, a.ChapterID
	baselineCheck(t, s.store.SaveBookMeta(other))
	if _, ok := s.OfflineDetail(a.SourceID, a.BookID, ""); ok {
		t.Fatal("目录有两个同 ID 目标时不能猜测阅读顺序")
	}
}

func TestOfflineDetailRejectsBrokenManifest(t *testing.T) {
	s, a, want, src := offlineReadFixture(t, 1)
	addOfflineReadChapter(t, s, a.SourceID, a.BookID, "b0/c1", 1, want)
	m, ok := s.downloader.LoadOfflineChapter(a.BookKey, a.ChapterID)
	if !ok {
		t.Fatal("缺少离线夹具")
	}
	for name, change := range map[string]func(*offlineChapterManifest){
		"未知版本": func(m *offlineChapterManifest) { m.SchemaVersion = 2 },
		"空页表":  func(m *offlineChapterManifest) { m.Pages = nil },
		"异源":   func(m *offlineChapterManifest) { m.SourceID = "other" },
		"异书":   func(m *offlineChapterManifest) { m.BookID = "b1" },
		"异键":   func(m *offlineChapterManifest) { m.BookKey = "other" },
		"异章":   func(m *offlineChapterManifest) { m.ChapterID = "b0/c1" },
		"缺末页":  func(m *offlineChapterManifest) { m.Pages[2].FileName = "missing.png" },
		"页序错乱": func(m *offlineChapterManifest) { m.Pages[1].Index = 0 },
		"图重复":  func(m *offlineChapterManifest) { m.Pages[1].ImageID = m.Pages[0].ImageID },
		"页文件重复": func(m *offlineChapterManifest) {
			m.Pages[1].FileName, m.Pages[1].Bytes = m.Pages[0].FileName, m.Pages[0].Bytes
		},
	} {
		t.Run(name, func(t *testing.T) {
			bad := m
			bad.Pages = append([]offlinePageRecord(nil), m.Pages...)
			change(&bad)
			baselineCheck(t, writeJSONAtomic(s.downloader.manifestPath(a.BookKey, a.ChapterID), bad))
			if _, ok := s.OfflineDetail(a.SourceID, a.BookID, "b0/c1"); ok {
				t.Fatal("清单无效时不应报告离线命中")
			}
			before := src.calls()
			if fallback, err := s.GetChapterManifest(t.Context(), a.SourceID, a.BookID, a.ChapterID, ""); err == nil || fallback.Offline {
				t.Fatal("正文回退不能再次签发已拒绝的离线清单")
			}
			if src.calls() != before {
				t.Fatal("损坏的离线清单触发了回源")
			}
		})
	}
}

// 与 BenchmarkMobileBaseline/QuickReadViaGetDetail 使用同一规模；只计本机续读到首图原始字节。
func BenchmarkOfflineResumeFirstImage(b *testing.B) {
	s, a, want, src := offlineReadFixture(b, 1000)
	for b.Loop() {
		d, ok := s.OfflineDetail(a.SourceID, a.BookID, "")
		if !ok || d.Anchor == nil || d.Anchor.RelativeOffset != 0.62 {
			b.Fatal("缺少离线锚点")
		}
		baselineFirstImage(b, s, *d.Anchor, want)
	}
	b.ReportMetric(float64(src.calls())/float64(b.N), "upstream-calls/op")
}
