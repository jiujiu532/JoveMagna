package mobilecore

import (
	"context"
	"testing"
	"testing/synctest"
	"time"

	"jovecomic/internal/sources"
)

func TestDownloadSummaryWaitAndReconnect(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var d OfflineDownloader
		start := time.Now()
		first := d.WaitSummary(t.Context(), "", 0)
		if first.Epoch == "" || first.Tasks == nil || len(first.Tasks) != 0 || first.Active != 0 {
			t.Fatalf("初始摘要应有实例标识和空任务数组：%+v", first)
		}
		var restarted OfflineDownloader
		if got := restarted.WaitSummary(t.Context(), first.Epoch, first.Cursor); got.Epoch == first.Epoch {
			t.Fatal("重启后不应复用旧实例标识")
		}
		wait := func(ctx context.Context) <-chan DownloadSummary {
			t.Helper()
			s := d.Summary()
			result := make(chan DownloadSummary, 1)
			go func() { result <- d.WaitSummary(ctx, s.Epoch, s.Cursor) }()
			synctest.Wait()
			if len(result) != 0 {
				t.Fatal("相同游标未等待")
			}
			return result
		}
		a, b := wait(t.Context()), wait(t.Context())
		ctx, cancel := context.WithCancel(t.Context())
		cancelled := wait(ctx)
		cancel()
		if got := <-cancelled; got.Cursor != first.Cursor {
			t.Fatalf("取消等待不应改变游标：%+v", got)
		}
		d.Enqueue(EnqueueDownloadRequest{Chapters: []ChapterSummary{{ID: "c1"}}})
		latest := d.Summary()
		for _, result := range []<-chan DownloadSummary{a, b} {
			if got := <-result; got.Cursor != latest.Cursor || got.Active != 1 || len(got.Tasks) != 1 {
				t.Fatalf("广播后快照不符：%+v", got)
			}
		}
		for _, after := range []uint64{first.Cursor, latest.Cursor + 1} {
			if got := d.WaitSummary(t.Context(), first.Epoch, after); got.Cursor != latest.Cursor {
				t.Fatalf("旧游标或超前游标应直接返回最新快照：%+v", got)
			}
		}
		if elapsed := time.Since(start); elapsed != 0 {
			t.Fatalf("通知、取消或重连错误地等到了超时：%v", elapsed)
		}
		got := d.WaitSummary(t.Context(), latest.Epoch, latest.Cursor)
		if elapsed := time.Since(start); elapsed != 20*time.Second || got.Cursor != latest.Cursor {
			t.Fatalf("空闲超时应返回原游标：%v, %+v", elapsed, got)
		}
		closed := wait(t.Context())
		d.Close()
		last := <-closed
		d.WaitSummary(t.Context(), last.Epoch, last.Cursor)
		if time.Since(start) != 20*time.Second {
			t.Fatal("关闭应解除等待，关闭后不再长轮询")
		}
	})
}

func TestDownloadSummaryControls(t *testing.T) {
	// 零值下载器没有后台执行者，可以逐步验证队列变更与快照的一致性。
	var d OfflineDownloader
	before := d.Summary()
	req := EnqueueDownloadRequest{Chapters: []ChapterSummary{{ID: "first"}, {ID: "second"}}}
	id := d.Enqueue(req)[0].TaskID
	check := func(status string, active int) {
		t.Helper()
		s := d.Summary()
		if s.Epoch != before.Epoch || s.Cursor <= before.Cursor || s.OfflineRevision != 0 || s.Active != active ||
			len(s.Tasks) != 2 || s.Tasks[0].ChapterID != "second" || s.Tasks[1].Status != status {
			t.Fatalf("预期首个任务 %s、活动数 %d，实际 %+v", status, active, s)
		}
		before = s
	}
	check("queued", 2)
	before.Tasks[0].ChapterID = "mutated"
	d.Enqueue(req)
	if d.Summary().Cursor != before.Cursor {
		t.Fatal("去重入队不应重复通知")
	}
	d.nextQueuedJob()
	check("downloading", 2)
	d.Pause(id)
	check("paused", 1)
	d.Resume(id)
	check("queued", 2)
	d.Cancel(id)
	check("cancelled", 1)
}

func TestDownloadLatePublicationAfterControl(t *testing.T) {
	for _, status := range []string{"paused", "cancelled", "queued"} {
		t.Run(status, func(t *testing.T) {
			d := OfflineDownloader{root: t.TempDir()}
			job := &activeJob{task: DownloadTask{Status: status}}
			d.publishChapter(job, offlineChapterManifest{SchemaVersion: 1, BookKey: "book", ChapterID: "chapter", Pages: []offlinePageRecord{{}}})
			d.finishJob(job, context.Canceled)
			if _, ok := d.LoadOfflineChapter("book", "chapter"); ok || d.Summary().OfflineRevision != 0 || job.task.Status != status {
				t.Fatal("已暂停、取消或恢复到队列的任务不得被旧执行发布或覆盖")
			}
		})
	}
}

func fixtureDownloadImages(s *Service, src *stubSource, png []byte) {
	src.baseURL = "https://jmcomic.invalid"
	s.engine.SetJMImageReader(func(_ context.Context, url string) ([]byte, error) {
		if url == guardMedia+"good" {
			return png, nil
		}
		return []byte("invalid"), nil
	})
}

func TestDownloadCountsAndPublication(t *testing.T) {
	src := &stubSource{name: "fixture", pageURLs: map[string][]string{
		"one": {guardMedia + "good", guardMedia + "good"}, "two": {guardMedia + "good"}, "bad": {guardMedia + "bad"},
	}}
	svc, err := NewService(ServiceOptions{DataDir: t.TempDir(), GeneralSources: []sources.Source{src}})
	if err != nil {
		t.Fatal(err)
	}
	defer svc.Close()
	png := makeSamplePNG(t, 32, 48)
	fixtureDownloadImages(svc, src, png)
	d := svc.Downloader()
	key := BookKey(src.name, "book")
	seed := func(id string, version int, pages []offlinePageRecord) {
		t.Helper()
		m := offlineChapterManifest{BookKey: key, ChapterID: id, SchemaVersion: version, Pages: pages}
		if err := writeJSONAtomic(d.manifestPath(key, id), m); err != nil {
			t.Fatal(err)
		}
	}
	run := func(chapterID, status string, revision uint64) DownloadSummary {
		t.Helper()
		ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
		defer cancel()
		s := d.Summary()
		before := s.OfflineRevision
		d.Enqueue(EnqueueDownloadRequest{SourceID: src.name, BookID: "book", Chapters: []ChapterSummary{{ID: chapterID}}})
		for {
			s = d.WaitSummary(ctx, s.Epoch, s.Cursor)
			if ctx.Err() != nil {
				t.Fatalf("等待下载终态超时：%+v", s)
			}
			if s.Active == 0 {
				break
			}
			if s.OfflineRevision != before {
				t.Fatalf("终态前提前发布离线修订：%+v", s)
			}
		}
		if s.OfflineRevision != revision || len(s.Tasks) == 0 || s.Tasks[0].ChapterID != chapterID || s.Tasks[0].Status != status {
			t.Fatalf("终态与离线修订不一致：%+v", s)
		}
		return s
	}
	one := run("one", "completed", 1)
	if task := one.Tasks[0]; task.CompletedPages != 2 || task.TotalPages != 2 || task.BytesWritten != int64(2*len(png)) {
		t.Fatalf("并发页进度不一致：%+v", task)
	}
	// 摘要和首次发布后才补入旧清单，确保它们没有提前扫描并冻结索引。
	seed("legacy", 1, []offlinePageRecord{{}})
	seed("empty", 1, nil)
	seed("unknown", 2, []offlinePageRecord{{}})
	counts := d.DownloadCounts()
	if counts[key] != 2 {
		t.Fatalf("首次统计应同时包含旧清单和已发布章节，忽略无效清单：%v", counts)
	}
	counts[key] = 999
	// 绕过下载器写入一份独立夹具，验证热路径没有重扫，旧全量接口仍能看到它。
	seed("external", 1, []offlinePageRecord{{}})
	run("one", "completed", 2)
	if got := d.DownloadCounts(); got[key] != 2 {
		t.Fatalf("快照被修改、重复发布计数或发生重扫：%v", got)
	}
	run("two", "completed", 3)
	failed := run("bad", "failed", 3)
	if got := d.DownloadCounts(); got[key] != 3 {
		t.Fatalf("发布应增量计数，失败不计入：%v", got)
	}
	if err := d.DeleteChapter(key, "one"); err != nil {
		t.Fatal(err)
	}
	if got := d.Summary(); got.Cursor <= failed.Cursor || got.OfflineRevision != 4 || d.DownloadCounts()[key] != 2 {
		t.Fatalf("删除后未更新索引和修订：%+v", got)
	}
	if ov := d.Overview(0); len(ov.OfflineBooks) != 1 || ov.OfflineBooks[0].ChapterCount != 3 || ov.Storage.OfflineBytes <= 0 {
		t.Fatalf("旧总览仍须读取完整目录：%+v", ov)
	}
}
