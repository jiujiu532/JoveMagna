package mobilecore

import (
	"bytes"
	"context"
	"fmt"
	"image"
	"image/png"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	"jovecomic/internal/sources"
)

type baselineSource struct {
	*stubSource
	delay       time.Duration
	detailCalls atomic.Int64
}

func (s *baselineSource) Search(ctx context.Context, q string) ([]sources.MangaCard, error) {
	select {
	case <-ctx.Done():
		return nil, ctx.Err()
	case <-time.After(s.delay):
		return s.stubSource.Search(ctx, q)
	}
}

func (s *baselineSource) GetMangaInfo(ctx context.Context, id string) (sources.MangaInfo, error) {
	s.detailCalls.Add(1)
	time.Sleep(s.delay)
	return s.stubSource.GetMangaInfo(ctx, id)
}

func baselineCheck(t testing.TB, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}

// 旧格式：每本一个百章目录，每 50 本有一本已下载首章；造数不计入基准。
func baselineLibrary(t testing.TB, count int, src *baselineSource) (ServiceOptions, ReadingAnchor, []byte) {
	t.Helper()
	root := t.TempDir()
	store, err := NewLocalStore(root)
	baselineCheck(t, err)
	_, err = store.SetSourceEnabled(JMSourceID, false)
	baselineCheck(t, err)
	d := OfflineDownloader{root: filepath.Join(root, "downloads")}
	var images [][]byte
	var pages []offlinePageRecord
	for i, size := range [][2]int{{32, 480}, {32, 48}, {64, 32}} {
		var buf bytes.Buffer
		baselineCheck(t, png.Encode(&buf, image.NewGray(image.Rect(0, 0, size[0], size[1]))))
		images = append(images, buf.Bytes())
		pages = append(pages, offlinePageRecord{Index: i, ImageID: fmt.Sprintf("p%03d", i+1), FileName: fmt.Sprintf("%04d.png", i+1),
			Width: size[0], Height: size[1], Bytes: int64(buf.Len())})
	}
	shelf := make([]ShelfEntry, count)
	for i := range shelf {
		id := fmt.Sprintf("b%d", i)
		key := BookKey(src.name, id)
		shelf[i] = ShelfEntry{BookKey: key, SourceID: src.name, BookID: id, Title: id, DefaultMode: "webtoon", AddedAtMs: int64(i + 1)}
		meta := MangaDetail{BookKey: key, SourceID: src.name, BookID: id, Title: id, DefaultMode: "webtoon", Chapters: make([]ChapterSummary, 100)}
		for j := range meta.Chapters {
			meta.Chapters[j] = ChapterSummary{Index: j, ID: fmt.Sprintf("%s/c%d", id, j), Title: fmt.Sprintf("第%d话", j+1)}
		}
		baselineCheck(t, store.SaveBookMeta(meta))
		if i%50 != 0 {
			continue
		}
		ch := meta.Chapters[0]
		m := offlineChapterManifest{SchemaVersion: 1, BookKey: key, SourceID: src.name, BookID: id, BookTitle: id, DefaultMode: "webtoon",
			ChapterID: ch.ID, ChapterTitle: ch.Title, Revision: "sample-v1", CompletedAtMs: 1, Pages: pages}
		dir := d.chapterDir(key, ch.ID)
		baselineCheck(t, os.MkdirAll(dir, 0700))
		for j, page := range pages {
			baselineCheck(t, os.WriteFile(filepath.Join(dir, page.FileName), images[j], 0600))
		}
		baselineCheck(t, writeJSONAtomic(d.manifestPath(key, ch.ID), m))
	}
	baselineCheck(t, writeJSONAtomic(filepath.Join(root, "shelf.json"), shelf))
	a := ReadingAnchor{BookKey: shelf[0].BookKey, SourceID: src.name, BookID: "b0", ChapterID: "b0/c0", ChapterTitle: "第1话",
		ImageID: "p001", TotalInChapter: len(pages), RelativeOffset: 0.62, ViewportAnchor: 0.5, ReadingMode: "webtoon", Direction: "vertical"}
	baselineCheck(t, store.SaveProgress(a, "b0", "", ""))
	return ServiceOptions{DataDir: root, GeneralSources: []sources.Source{src}}, a, images[0]
}

func baselineFirstImage(t testing.TB, s *Service, a ReadingAnchor, want []byte) {
	t.Helper()
	m, err := s.GetChapterManifest(t.Context(), a.SourceID, a.BookID, a.ChapterID, a.ChapterTitle)
	baselineCheck(t, err)
	if !m.Offline || len(m.Pages) == 0 || len(m.Pages) != a.TotalInChapter || m.Pages[0].ImageID != a.ImageID {
		t.Fatal("离线清单与锚点不符")
	}
	data, ct, err := s.FetchImageByToken(t.Context(), m.Pages[0].ImageToken)
	baselineCheck(t, err)
	if ct != "image/png" || !bytes.Equal(data, want) {
		t.Fatal("离线首图与原件不符")
	}
}

func TestMobileBaselineOffline(t *testing.T) {
	src := &baselineSource{stubSource: &stubSource{name: "offline", fail: true}}
	opts, a, want := baselineLibrary(t, 1, src)
	s, err := NewService(opts)
	baselineCheck(t, err)
	defer s.Close()
	detail, err := s.GetDetail(t.Context(), a.SourceID, a.BookID)
	baselineCheck(t, err)
	if detail.Anchor == nil || detail.Anchor.RelativeOffset != 0.62 || len(detail.Chapters) != 100 || !detail.Chapters[0].Downloaded {
		t.Fatal("断网重开未恢复目录、下载状态或图内进度")
	}
	baselineFirstImage(t, s, *detail.Anchor, want)
	if _, err := s.GetChapterManifest(t.Context(), a.SourceID, a.BookID, "b0/c1", ""); err == nil {
		t.Fatal("断网缺章不应成功")
	}

	// 由进程内读取器提供好页与坏页，不依赖正文缓存键的实现。
	src.fail = false
	src.pageURLs = map[string][]string{"b0/c1": {guardMedia + "good", guardMedia + "bad"}}
	fixtureDownloadImages(s, src.stubSource, makeSamplePNG(t, 32, 48))
	job := &activeJob{task: DownloadTask{Status: "downloading", BookKey: a.BookKey, SourceID: a.SourceID, BookID: a.BookID, ChapterID: "b0/c1"}}
	s.downloader.runJob(job)
	_, published := s.downloader.LoadOfflineChapter(a.BookKey, job.task.ChapterID)
	if job.task.Status != "failed" || job.task.TotalPages != 2 || job.task.Error == "" || published {
		t.Fatalf("坏页未隔离：%+v, published=%v", job.task, published)
	}
	baselineFirstImage(t, s, a, want)
}

// 冷启动指重建 Go 服务（不清系统页缓存），首图指本地清单到原图字节，不含 UI 出帧。
func BenchmarkMobileBaseline(b *testing.B) {
	offline := &baselineSource{stubSource: &stubSource{name: "offline", fail: true}, delay: 100 * time.Millisecond}
	opts, a, want := baselineLibrary(b, 1000, offline)
	for _, name := range []string{"fast", "slow"} {
		delay := 100 * time.Millisecond
		if name == "slow" {
			delay = 3 * time.Second
		}
		src := &stubSource{name: name, cards: []sources.MangaCard{{Title: name, URL: name}}}
		opts.GeneralSources = append(opts.GeneralSources, &baselineSource{stubSource: src, delay: delay})
	}
	b.Run("ColdStartShelf", func(b *testing.B) {
		for b.Loop() {
			s, err := NewService(opts)
			baselineCheck(b, err)
			items := s.ListShelfWithStats()
			s.Close()
			if len(items) != 1000 || !s.store.IsSourceDisabled(JMSourceID) {
				b.Fatal("书架或来源开关未恢复")
			}
		}
	})
	s, err := NewService(opts)
	baselineCheck(b, err)
	defer s.Close()
	b.Run("ListShelfWithStats", func(b *testing.B) {
		for b.Loop() {
			if items := s.ListShelfWithStats(); len(items) != 1000 || items[0].DownloadedChapters != 1 {
				b.Fatal("书架统计不符")
			}
		}
	})
	b.Run("DownloadsOverview", func(b *testing.B) {
		for b.Loop() {
			if len(s.downloader.Overview(s.store.CacheBytes()).OfflineBooks) != 20 {
				b.Fatal("离线书数量不符")
			}
		}
	})
	b.Run("SearchAll", func(b *testing.B) {
		if !s.store.IsSourceDisabled(JMSourceID) {
			b.Fatal("必须禁用真实来源")
		}
		var fastMs int64
		for b.Loop() {
			r := s.Search(b.Context(), "fixture", "all", 1)
			status := map[string]SourceSearchStatus{}
			for _, st := range r.SourceResults {
				status[st.SourceID] = st
			}
			if len(r.Items) != 2 || !status["fast"].OK || !status["slow"].OK || status["offline"].Error == "" {
				b.Fatalf("失败源未独立报告：%+v", r.SourceResults)
			}
			fastMs += status["fast"].LatencyMs
		}
		b.ReportMetric(float64(fastMs)/float64(b.N), "fast-ms/op")
	})
	b.Run("QuickReadViaGetDetail", func(b *testing.B) {
		before := offline.detailCalls.Load()
		for b.Loop() {
			detail, err := s.GetDetail(b.Context(), a.SourceID, a.BookID)
			baselineCheck(b, err)
			if detail.Anchor == nil {
				b.Fatal("缺少锚点")
			}
			baselineFirstImage(b, s, *detail.Anchor, want)
		}
		b.ReportMetric(float64(offline.detailCalls.Load()-before)/float64(b.N), "detail-calls/op")
	})
	b.Run("LocalFirstImage", func(b *testing.B) {
		for b.Loop() {
			baselineFirstImage(b, s, a, want)
		}
	})
	b.Run("SaveProgress", func(b *testing.B) {
		for b.Loop() {
			a.RelativeOffset = 1 - a.RelativeOffset
			baselineCheck(b, s.store.SaveProgress(a, "b0", "", ""))
		}
	})
}
