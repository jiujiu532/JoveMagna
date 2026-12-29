package mobilecore

import (
	"bytes"
	"context"
	"errors"
	"os"
	"testing"
	"testing/synctest"

	"jovecomic/internal/sources"
)

// 使用引擎的进程内读取器，不依赖缓存键实现，也不会解析域名或打开端口。
const guardMedia = "https://jmcomic.invalid/v1/media/fixture"

func guardImages(s *Service, src *stubSource, image []byte) {
	src.baseURL = "https://jmcomic.invalid"
	s.engine.SetJMImageReader(func(context.Context, string) ([]byte, error) { return image, nil })
}

func TestDownloadGuardPublishedEdition(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		s, src := newCatalogFixture(t, 2)
		d := s.Downloader()
		src.pageURLs = map[string][]string{"c1": {guardMedia + "1"}, "c2": {guardMedia + "2"}}
		first := makeSamplePNG(t, 2, 3)
		guardImages(s, src.stubSource, first)
		original := fixtureDetail(t, s, true)
		old := original.Chapters[0]
		legacy := ChapterSummary{ID: old.ID, Title: old.Title}
		req := EnqueueDownloadRequest{SourceID: original.SourceID, BookID: original.BookID, Chapters: []ChapterSummary{legacy}}
		_, err := d.enqueue(req)
		baselineCheck(t, err)
		synctest.Wait()
		copy, ok := d.LoadOfflineChapter(original.BookKey, old.ID)
		if !ok || copy.EditionKey != old.EditionKey || copy.ChapterKey != old.ChapterKey || req.Chapters[0] != legacy {
			t.Fatal("旧入口应从唯一在线行补齐双键，且不能改写调用方切片")
		}
		// 新入口已持有书锁和索引锁，正常下载不能重入这两把锁。
		current := fixtureDetail(t, s, false)
		baselineCheck(t, s.changeChapters(catalogCommand(current, "download", current.Chapters[1])))
		synctest.Wait()
		before := d.Summary()
		if before.OfflineRevision != 2 {
			t.Fatalf("两种入口应各发布一章：%+v", before)
		}
		path := d.manifestPath(original.BookKey, old.ID)
		manifest, err := os.ReadFile(path)
		baselineCheck(t, err)

		// 同一来源复用书、章网址和标题，唯有来源作品标识变化。旧版保留为缺失行。
		src.detail.MangaID = "other-edition"
		next := fixtureDetail(t, s, true)
		ch := next.Chapters[0]
		if ch.ID != old.ID || ch.Title != old.Title || ch.ChapterKey == old.ChapterKey || ch.EditionKey == old.EditionKey || ch.Downloaded {
			t.Fatal("夹具未生成同址同名的异版章节")
		}
		if err := s.changeChapters(catalogCommand(next, "download", ch)); !errors.Is(err, errLibraryConflict) {
			t.Fatalf("批量命令未拒绝异版覆盖：%v", err)
		}
		for _, target := range []ChapterSummary{ch, legacy, old} {
			req.Chapters = []ChapterSummary{target}
			if tasks, err := d.enqueue(req); !errors.Is(err, errLibraryConflict) || len(tasks) != 0 {
				t.Fatalf("旧入口接受了异版或失效键：%+v %v", target, err)
			}
		}
		synctest.Wait()
		after, err := os.ReadFile(path)
		baselineCheck(t, err)
		image, err := d.ReadOfflineImage(original.BookKey, old.ID, copy.Pages[0].FileName)
		baselineCheck(t, err)
		if !bytes.Equal(after, manifest) || !bytes.Equal(image, first) || d.Summary().Cursor != before.Cursor {
			t.Fatal("拒绝覆盖后原清单、页文件或队列发生了变化")
		}
	})
}

func TestDownloadGuardKeyedWithoutDirectory(t *testing.T) {
	s, _ := newCatalogFixture(t, 1)
	old := fixtureDetail(t, s, true)
	// 新实例没有上次目录；合法旧键本身不是联网下载的授权依据。
	fresh, _ := newCatalogFixture(t, 1)
	d := fresh.Downloader()
	req := EnqueueDownloadRequest{SourceID: old.SourceID, BookID: old.BookID, Chapters: old.Chapters}
	before := d.Summary()
	if tasks, err := d.enqueue(req); !errors.Is(err, errLibraryConflict) || len(tasks) != 0 || d.Summary().Cursor != before.Cursor {
		t.Fatal("目录缺失时不能按自洽但未经确认的旧键入队")
	}
	job := &activeJob{task: DownloadTask{SourceID: old.SourceID, BookID: old.BookID, BookKey: old.BookKey}, chSpec: old.Chapters[0]}
	if !errors.Is(d.checkJobTarget(job), errLibraryConflict) {
		t.Fatal("执行和发布前同样应拒绝失去目录证据的目标")
	}
}

func TestDownloadGuardLegacyWithoutDirectory(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		s, src := newCatalogFixture(t, 0)
		d := s.Downloader()
		src.pageURLs = map[string][]string{"c": {guardMedia}}
		guardImages(s, src.stubSource, makeSamplePNG(t, 2, 3))
		legacy := ChapterSummary{ID: "c", Title: "第 1 话 Raw"}
		req := EnqueueDownloadRequest{SourceID: src.name, BookID: "book", Chapters: []ChapterSummary{legacy}}
		for i := 0; i < 2; i++ {
			if tasks := d.Enqueue(req); len(tasks) != 1 {
				t.Fatal("旧无键请求应支持初次下载和同版重下")
			}
			synctest.Wait()
		}
		key := BookKey(src.name, req.BookID)
		m, ok := d.LoadOfflineChapter(key, legacy.ID)
		if !ok || m.EditionKey != "" || m.ChapterKey != "" || d.Summary().OfflineRevision != 2 {
			t.Fatal("没有目录证据时不应伪造稳定键")
		}
		before := d.Summary()
		req.Chapters = []ChapterSummary{{ID: "new"}, {ID: legacy.ID, Title: "第 1 话 [甲汉化组]"}}
		if tasks := d.Enqueue(req); len(tasks) != 0 || d.Summary().Cursor != before.Cursor {
			t.Fatal("旧清单存在异版标签时应整批拒绝")
		}
	})
}

func TestDownloadGuardBatchAndInFlight(t *testing.T) {
	d := OfflineDownloader{root: t.TempDir()}
	key := BookKey("fixture", "book")
	a := ChapterSummary{ID: "c", Title: "第 1 话"}
	b := a
	bindChapter(key, "a", &a)
	bindChapter(key, "b", &b)
	enqueue := func(chapters ...ChapterSummary) ([]DownloadTask, error) {
		return d.enqueue(EnqueueDownloadRequest{SourceID: "fixture", BookID: "book", Chapters: chapters})
	}
	reject := func(want error, chapters ...ChapterSummary) {
		t.Helper()
		before := d.Summary()
		if tasks, err := enqueue(chapters...); !errors.Is(err, want) || len(tasks) != 0 || before.Cursor != d.Summary().Cursor {
			t.Fatalf("整批应原样拒绝，未保留原队列：%+v %v", tasks, err)
		}
	}
	bad := a
	bad.EditionKey = b.EditionKey
	reject(errLibraryInvalid, bad)
	reject(errLibraryConflict, a, b)
	tasks, err := enqueue(a)
	baselineCheck(t, err)
	other := ChapterSummary{ID: "other"}
	reject(errLibraryConflict, other, b)
	d.nextQueuedJob()
	reject(errLibraryConflict, b)
	d.Pause(tasks[0].TaskID)
	reject(errLibraryConflict, b)
	d.Cancel(tasks[0].TaskID)
	_, err = enqueue(ChapterSummary{ID: "c", Title: "第 1 话 Raw"})
	baselineCheck(t, err)
	reject(errLibraryConflict, ChapterSummary{ID: "c", Title: "第 1 话 [甲汉化组]"})
}

// 首次取图清单故意迟到，即使已收到取消也交回有效页面。
type downloadGuardSource struct {
	*stubSource
	calls   []string
	release chan struct{}
}

func (s *downloadGuardSource) GetChapterImages(ctx context.Context, id string) ([]string, error) {
	s.calls = append(s.calls, id)
	if len(s.calls) == 1 {
		select {
		case <-ctx.Done():
		case <-s.release:
		}
	}
	return []string{guardMedia}, nil
}

func startGuardDownloads(t *testing.T) (*Service, *downloadGuardSource, []DownloadTask) {
	t.Helper()
	src := &downloadGuardSource{stubSource: &stubSource{name: "fixture", detail: sources.MangaInfo{Title: "夹具", MangaID: "a"},
		chapters: []sources.Chapter{{Title: "第一话", URL: "c1"}, {Title: "第二话", URL: "c2"}}}, release: make(chan struct{})}
	s, err := NewService(ServiceOptions{DataDir: t.TempDir(), GeneralSources: []sources.Source{src}})
	baselineCheck(t, err)
	t.Cleanup(s.Close)
	guardImages(s, src.stubSource, makeSamplePNG(t, 3, 4))
	d := fixtureDetail(t, s, true)
	tasks, err := s.Downloader().enqueue(EnqueueDownloadRequest{SourceID: d.SourceID, BookID: d.BookID, Chapters: d.Chapters})
	baselineCheck(t, err)
	synctest.Wait()
	if len(tasks) != 2 || len(src.calls) != 1 || src.calls[0] != "c1" {
		t.Fatalf("应有一章在途、一章排队：%+v %v", tasks, src.calls)
	}
	return s, src, tasks
}

func TestDownloadGuardCatalogChangesDuringFetch(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		s, src, _ := startGuardDownloads(t)
		src.detail.MangaID = "b"
		next := fixtureDetail(t, s, true)
		for _, ch := range next.Chapters {
			if err := s.changeChapters(catalogCommand(next, "download", ch)); !errors.Is(err, errLibraryConflict) {
				t.Fatalf("批量下载复用了异版的在途任务：%v", err)
			}
			legacy := ChapterSummary{ID: ch.ID, Title: ch.Title}
			if _, err := s.downloader.enqueue(EnqueueDownloadRequest{SourceID: next.SourceID, BookID: next.BookID, Chapters: []ChapterSummary{legacy}}); !errors.Is(err, errLibraryConflict) {
				t.Fatalf("旧入口复用了异版的在途任务：%v", err)
			}
		}
		close(src.release)
		synctest.Wait()
		got := s.Downloader().Summary()
		if len(src.calls) != 1 || got.OfflineRevision != 0 || got.Tasks[0].Status != "failed" || got.Tasks[1].Status != "failed" {
			t.Fatalf("换版后不得发布迟到结果，也不得按旧键请求排队章：%+v %v", got, src.calls)
		}
	})
}

func guardCopy(t *testing.T, s *Service, book MangaDetail, ch ChapterSummary, image []byte) offlineChapterManifest {
	t.Helper()
	addOfflineReadChapter(t, s, book.SourceID, book.BookID, ch.ID, ch.Index, image)
	m, ok := s.downloader.LoadOfflineChapter(book.BookKey, ch.ID)
	if !ok {
		t.Fatal("未生成待保护的副本")
	}
	m.ChapterTitle, m.EditionKey, m.ChapterKey = ch.Title, ch.EditionKey, ch.ChapterKey
	baselineCheck(t, writeJSONAtomic(s.downloader.manifestPath(book.BookKey, ch.ID), m))
	return m
}

func TestDownloadGuardCopyAppearsDuringFetch(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		s, src, tasks := startGuardDownloads(t)
		d := s.Downloader()
		d.Cancel(tasks[1].TaskID)
		book := fixtureDetail(t, s, false)
		ch, key := book.Chapters[0], book.BookKey
		bindChapter(key, "previous", &ch)
		first := makeSamplePNG(t, 7, 8)
		m := guardCopy(t, s, book, ch, first)
		close(src.release)
		synctest.Wait()
		image, err := d.ReadOfflineImage(key, ch.ID, m.Pages[0].FileName)
		baselineCheck(t, err)
		got, ok := d.LoadOfflineChapter(key, ch.ID)
		if !ok || got.ChapterKey != ch.ChapterKey || !bytes.Equal(image, first) || d.Summary().Tasks[1].Status != "failed" {
			t.Fatal("在途任务不得先覆盖异版原图再拒绝发布清单")
		}
	})
}

func TestDownloadGuardCatalogChangesDuringPage(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		s, src := newCatalogFixture(t, 1)
		d := s.Downloader()
		src.baseURL = "https://jmcomic.invalid"
		src.pageURLs = map[string][]string{"c1": {guardMedia}}
		first, late := makeSamplePNG(t, 2, 3), makeSamplePNG(t, 7, 8)
		book := fixtureDetail(t, s, true)
		ch := book.Chapters[0]
		m := guardCopy(t, s, book, ch, first)
		started, release := make(chan struct{}), make(chan struct{})
		s.engine.SetJMImageReader(func(ctx context.Context, _ string) ([]byte, error) {
			close(started)
			select {
			case <-release:
				return late, nil
			case <-ctx.Done():
				return nil, ctx.Err()
			}
		})
		_, err := d.enqueue(EnqueueDownloadRequest{SourceID: book.SourceID, BookID: book.BookID, Chapters: book.Chapters})
		baselineCheck(t, err)
		<-started
		src.detail.MangaID = "other-edition"
		fixtureDetail(t, s, true)
		close(release)
		synctest.Wait()
		image, err := d.ReadOfflineImage(book.BookKey, ch.ID, m.Pages[0].FileName)
		baselineCheck(t, err)
		if !bytes.Equal(image, first) || d.Summary().OfflineRevision != 0 || d.Summary().Tasks[0].Status != "failed" {
			t.Fatal("同版重下时目录换版，迟到的图片不能覆盖旧清单指向的原图")
		}
	})
}

func TestDownloadGuardImageCacheScope(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		s, src := newCatalogFixture(t, 1)
		src.pageURLs = map[string][]string{"c1": {guardMedia}}
		old, current := makeSamplePNG(t, 2, 3), makeSamplePNG(t, 7, 8)
		guardImages(s, src.stubSource, old)
		book := fixtureDetail(t, s, true)
		// 先以无键旧调用读过同一网址，下载必须使用更新后选中的稳定双键。
		ch := book.Chapters[0]
		manifest, err := s.FetchLiveChapterManifest(t.Context(), book.SourceID, book.BookID, ch.ID, ch.Title)
		baselineCheck(t, err)
		_, _, err = s.FetchImageByToken(t.Context(), manifest.Pages[0].ImageToken)
		baselineCheck(t, err)
		guardImages(s, src.stubSource, current)
		src.detail.MangaID = "other-edition"
		book = fixtureDetail(t, s, true)
		baselineCheck(t, s.changeChapters(catalogCommand(book, "download", book.Chapters[0])))
		synctest.Wait()
		m, ok := s.downloader.LoadOfflineChapter(book.BookKey, ch.ID)
		if !ok || m.ChapterKey != book.Chapters[0].ChapterKey {
			t.Fatal("未按所选版本发布离线章")
		}
		image, err := s.downloader.ReadOfflineImage(book.BookKey, ch.ID, m.Pages[0].FileName)
		baselineCheck(t, err)
		if !bytes.Equal(image, current) {
			t.Fatal("双键下载复用了旧调用的同址异版图片缓存")
		}
	})
}

func TestDownloadGuardDisableDuringPages(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		s, src := newCatalogFixture(t, 2)
		src.baseURL = "https://jmcomic.invalid"
		src.pageURLs = map[string][]string{"c2": {guardMedia + "queued"}}
		for _, id := range []string{"a", "b", "c", "d", "e", "f", "g", "h"} {
			src.pageURLs["c1"] = append(src.pageURLs["c1"], guardMedia+id)
		}
		started, stopped := make(chan string, 9), make(chan string, 9)
		s.engine.SetJMImageReader(func(ctx context.Context, url string) ([]byte, error) {
			started <- url
			<-ctx.Done()
			stopped <- url
			return nil, ctx.Err()
		})
		book := fixtureDetail(t, s, true)
		baselineCheck(t, s.changeChapters(catalogCommand(book, "download", book.Chapters...)))
		synctest.Wait()
		n := len(started)
		if n == 0 || n >= len(src.pageURLs["c1"]) {
			t.Fatalf("夹具未同时覆盖取图中与等待中的页：%d", n)
		}
		_, err := s.SetSourceEnabled(src.name, false)
		baselineCheck(t, err)
		synctest.Wait()
		got := s.downloader.Summary()
		if len(started) != n || len(stopped) != n || got.Active != 0 || got.OfflineRevision != 0 || got.Tasks[0].Status != "paused" || got.Tasks[1].Status != "paused" {
			t.Fatalf("禁源未中止全部在途页或继续请求排队页：开始 %d，结束 %d，%+v", len(started), len(stopped), got)
		}
	})
}

func TestDownloadGuardDisableAndResume(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		s, src, tasks := startGuardDownloads(t)
		d := s.Downloader()
		_, err := s.SetSourceEnabled(src.name, false)
		baselineCheck(t, err)
		synctest.Wait()
		paused := d.Summary()
		for _, task := range paused.Tasks {
			if task.Status != "paused" || task.TotalPages != 0 || d.Resume(task.TaskID) {
				t.Fatalf("禁源后应暂停且拒绝恢复，不能处理迟到的清单：%+v", task)
			}
		}
		if _, err := d.enqueue(EnqueueDownloadRequest{SourceID: src.name, BookID: "book", Chapters: []ChapterSummary{{ID: "c1"}}}); !errors.Is(err, errLibraryInvalid) {
			t.Fatalf("禁源仍可入队：%v", err)
		}
		_, err = s.SetSourceEnabled(src.name, true)
		baselineCheck(t, err)
		synctest.Wait()
		if len(src.calls) != 1 || paused.Active != 0 || paused.OfflineRevision != 0 || d.Summary().Cursor != paused.Cursor {
			t.Fatalf("停用或重新启用擅自启动了任务：%+v %v", d.Summary(), src.calls)
		}
		if !d.Resume(tasks[1].TaskID) {
			t.Fatal("启用后未能显式恢复选中任务")
		}
		synctest.Wait()
		if len(src.calls) != 2 || src.calls[1] != "c2" || d.Summary().OfflineRevision != 1 {
			t.Fatalf("只应请求并发布恢复的章节：%+v %v", d.Summary(), src.calls)
		}
	})
}
