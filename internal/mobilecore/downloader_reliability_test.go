package mobilecore

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"jovecomic/internal/sources"
)

type reliabilitySource struct {
	*stubSource
	mu            sync.RWMutex
	detailCalls   atomic.Int64
	chapterCalls  atomic.Int64
	manifestCalls atomic.Int64
}

func (s *reliabilitySource) GetMangaInfo(ctx context.Context, id string) (sources.MangaInfo, error) {
	s.detailCalls.Add(1)
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.stubSource.GetMangaInfo(ctx, id)
}

func (s *reliabilitySource) GetChapters(ctx context.Context, id, title string) ([]sources.Chapter, error) {
	s.chapterCalls.Add(1)
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.stubSource.GetChapters(ctx, id, title)
}

func (s *reliabilitySource) GetChapterImages(_ context.Context, chapterURL string) ([]string, error) {
	s.manifestCalls.Add(1)
	s.mu.RLock()
	if s.fail {
		s.mu.RUnlock()
		return nil, errors.New("images failed")
	}
	urls := append([]string(nil), s.pageURLs[chapterURL]...)
	s.mu.RUnlock()
	return urls, nil
}

func (s *reliabilitySource) setPageURLs(chapterID string, urls []string) {
	s.mu.Lock()
	if s.pageURLs == nil {
		s.pageURLs = make(map[string][]string)
	}
	s.pageURLs[chapterID] = append([]string(nil), urls...)
	s.mu.Unlock()
}

func (s *reliabilitySource) totalCalls() int64 {
	return s.detailCalls.Load() + s.chapterCalls.Load() + s.manifestCalls.Load()
}

func waitDownloaderIdle(t *testing.T, d *OfflineDownloader) DownloadSummary {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()
	s := d.Summary()
	for s.Active > 0 {
		s = d.WaitSummary(ctx, s.Epoch, s.Cursor)
		if ctx.Err() != nil {
			t.Fatalf("等待下载队列空闲超时: %+v", s)
		}
	}
	return s
}

func findTaskByChapter(tasks []DownloadTask, chapterID string) (DownloadTask, bool) {
	for _, task := range tasks {
		if task.ChapterID == chapterID {
			return task, true
		}
	}
	return DownloadTask{}, false
}

// TestDownloadPersistentQueueColdStartAndBreakpointResume 验证 M4-1：
// 100 页章节下到第 63 页中断退出，同 DataDir 冷开时 0 上游请求、offlineIndex == nil、
// 任务自动转为 paused + PendingResume=true 且保留 63/100 进度（手动暂停与失败任务保持原状）；
// 调用 ResumeAll() 后仅发起精确 37 次上游图片请求即完成原子发布。
func TestDownloadPersistentQueueColdStartAndBreakpointResume(t *testing.T) {
	dataDir := t.TempDir()

	makeURLs := func(prefix string, n int) []string {
		urls := make([]string, n)
		for i := range n {
			urls[i] = fmt.Sprintf("%s-%s-p%03d", guardMedia, prefix, i+1)
		}
		return urls
	}

	src := &reliabilitySource{
		stubSource: &stubSource{
			name:    "fixture",
			baseURL: "https://jmcomic.invalid",
			detail:  sources.MangaInfo{Title: "断点续传样书", MangaID: "m4-book", URL: "book"},
			chapters: []sources.Chapter{
				{Title: "第 1 话", URL: "c1"},
				{Title: "第 2 话", URL: "c2"},
				{Title: "第 3 话", URL: "c3"},
				{Title: "第 4 话", URL: "c4"},
			},
			pageURLs: map[string][]string{
				"c1": makeURLs("c1", 100),
				"c2": makeURLs("c2", 3),
				"c3": makeURLs("c3", 2),
				"c4": makeURLs("c4", 2),
			},
		},
	}

	pageImage := makeSamplePNG(t, 24, 36)
	var phase1C1Served atomic.Int64

	svc1, err := NewService(ServiceOptions{DataDir: dataDir, GeneralSources: []sources.Source{src}})
	baselineCheck(t, err)

	svc1.engine.SetJMImageReader(func(ctx context.Context, rawURL string) ([]byte, error) {
		if strings.Contains(rawURL, "-c3-") {
			return nil, errors.New("upstream c3 error")
		}
		// c1 仅放行前 63 张请求落盘，后续请求阻塞至服务关闭以模拟下载至第 63 页时进程退出。
		if strings.Contains(rawURL, "-c1-") {
			if phase1C1Served.Add(1) > 63 {
				<-ctx.Done()
				return nil, ctx.Err()
			}
		}
		return pageImage, nil
	})

	detail, err := svc1.GetDetail(t.Context(), src.name, "book")
	baselineCheck(t, err)

	d1 := svc1.Downloader()
	// 先让 c3 失败，再让 c1 下载到 63/100、c2 处于排队态、c4 手动暂停，完整覆盖决策 1 的各状态冷开规则。
	_, err = d1.enqueue(EnqueueDownloadRequest{
		SourceID: detail.SourceID, BookID: detail.BookID, BookTitle: detail.Title,
		Chapters: []ChapterSummary{detail.Chapters[2]},
	})
	baselineCheck(t, err)
	s := waitDownloaderIdle(t, d1)
	if task, ok := findTaskByChapter(s.Tasks, "c3"); !ok || task.Status != "failed" {
		t.Fatalf("c3 应处于 failed 终态: %+v", s.Tasks)
	}

	enqueued, err := d1.enqueue(EnqueueDownloadRequest{
		SourceID: detail.SourceID, BookID: detail.BookID, BookTitle: detail.Title,
		Chapters: []ChapterSummary{detail.Chapters[0], detail.Chapters[1], detail.Chapters[3]},
	})
	baselineCheck(t, err)
	if !d1.Pause(enqueued[2].TaskID) {
		t.Fatal("手动暂停 c4 失败")
	}

	waitCtx, cancelWait := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancelWait()
	cur := d1.Summary()
	for {
		taskC1, ok := findTaskByChapter(cur.Tasks, "c1")
		if ok && taskC1.CompletedPages == 63 && taskC1.TotalPages == 100 && taskC1.Status == "downloading" {
			break
		}
		if waitCtx.Err() != nil {
			t.Fatalf("等待 c1 下载至 63/100 超时: %+v", cur.Tasks)
		}
		cur = d1.WaitSummary(waitCtx, cur.Epoch, cur.Cursor)
	}

	// 模拟进程中断退出：此时 c1 为 downloading(63/100)，c2 为 queued，c3 为 failed，c4 为用户手动 paused。
	svc1.Close()

	if _, err := os.Stat(filepath.Join(dataDir, "download-queue.json")); err != nil {
		t.Fatalf("未生成 download-queue.json: %v", err)
	}

	// 同 DataDir 冷启动新服务实例，断言冷开期间 0 上游请求且 offlineIndex == nil。
	var coldStartImageCalls atomic.Int64
	var phase2C1ImageCalls atomic.Int64
	callsBeforeColdStart := src.totalCalls()

	svc2, err := NewService(ServiceOptions{DataDir: dataDir, GeneralSources: []sources.Source{src}})
	baselineCheck(t, err)
	defer svc2.Close()

	svc2.engine.SetJMImageReader(func(_ context.Context, rawURL string) ([]byte, error) {
		coldStartImageCalls.Add(1)
		if strings.Contains(rawURL, "-c1-") {
			phase2C1ImageCalls.Add(1)
		}
		return pageImage, nil
	})

	d2 := svc2.Downloader()
	if d2.offlineIndex != nil {
		t.Fatal("冷启动违反轻量不变量：offlineIndex 不为 nil")
	}
	if got := src.totalCalls() - callsBeforeColdStart; got != 0 || coldStartImageCalls.Load() != 0 {
		t.Fatalf("冷启动阶段上游请求必须严格为 0，实际 sourceCalls=%d imageCalls=%d", got, coldStartImageCalls.Load())
	}

	recovered := d2.Summary()
	if recovered.Active != 0 || len(recovered.Tasks) != 4 {
		t.Fatalf("冷启动恢复队列数量或活跃数异常: %+v", recovered)
	}
	// Summary.Tasks 为入队逆序：c4, c2, c1, c3。
	wantOrder := []string{"c4", "c2", "c1", "c3"}
	for i, wantID := range wantOrder {
		if recovered.Tasks[i].ChapterID != wantID {
			t.Fatalf("队列顺序未完整保留: got[%d]=%s want=%s (all=%+v)", i, recovered.Tasks[i].ChapterID, wantID, recovered.Tasks)
		}
	}

	c1Task, _ := findTaskByChapter(recovered.Tasks, "c1")
	if c1Task.Status != "paused" || !c1Task.PendingResume || c1Task.CompletedPages != 63 ||
		c1Task.TotalPages != 100 || c1Task.BytesWritten != int64(63*len(pageImage)) {
		t.Fatalf("c1 冷开挂起状态或 63/100 页进度不正确: %+v", c1Task)
	}
	c2Task, _ := findTaskByChapter(recovered.Tasks, "c2")
	if c2Task.Status != "paused" || !c2Task.PendingResume {
		t.Fatalf("原 queued 的 c2 冷开应转为 paused + PendingResume=true: %+v", c2Task)
	}
	c3Task, _ := findTaskByChapter(recovered.Tasks, "c3")
	if c3Task.Status != "failed" || c3Task.PendingResume {
		t.Fatalf("原 failed 的 c3 冷开应保持原状: %+v", c3Task)
	}
	c4Task, _ := findTaskByChapter(recovered.Tasks, "c4")
	if c4Task.Status != "paused" || c4Task.PendingResume {
		t.Fatalf("原手动 paused 的 c4 冷开应保持 paused 且 PendingResume=false: %+v", c4Task)
	}

	// 未完成 .staging 在冷开任何入口可读数均为 0。
	if got := len(d2.DownloadedMap(detail.BookKey)); got != 0 {
		t.Fatalf("未完成 .staging 不得被 DownloadedMap 计入可读章: %d", got)
	}
	if ov := d2.Overview(0); len(ov.OfflineBooks) != 0 {
		t.Fatalf("未完成 .staging 不得被 Overview 计入离线可读章: %+v", ov.OfflineBooks)
	}

	// 清空磁盘图片缓存后调用 ResumeAll，确保续传仅依赖 .staging 候选文件并精确只拉取剩余 37 页。
	baselineCheck(t, svc2.Store().ClearDiskCache())
	phase2C1ImageCalls.Store(0)

	if resumed := d2.ResumeAll(); resumed != 3 {
		t.Fatalf("ResumeAll 应恢复 3 个暂停任务，实际 %d", resumed)
	}
	doneSummary := waitDownloaderIdle(t, d2)

	if got := phase2C1ImageCalls.Load(); got != 37 {
		t.Fatalf("100 页章节从 63 页断点续传应精确请求 37 页，实际请求 %d 页", got)
	}
	c1Done, _ := findTaskByChapter(doneSummary.Tasks, "c1")
	if c1Done.Status != "completed" || c1Done.PendingResume || c1Done.CompletedPages != 100 || c1Done.TotalPages != 100 {
		t.Fatalf("c1 续传完成后终态异常: %+v", c1Done)
	}
	m, ok := d2.LoadOfflineChapter(detail.BookKey, "c1")
	if !ok || len(m.Pages) != 100 {
		t.Fatalf("c1 未正式发布完整 100 页清单: ok=%v pages=%d", ok, len(m.Pages))
	}
	if _, err := os.Stat(d2.stagingDir(detail.BookKey, "c1")); !os.IsNotExist(err) {
		t.Fatalf("正式发布后 .staging 应已原子切换移除: %v", err)
	}
}

// TestDownloadBatchActions 验证 M4-1 批量控制动作：PauseAll、ResumeAll、RetryFailed、ClearFinished（清理后离线章仍在）。
func TestDownloadBatchActions(t *testing.T) {
	dataDir := t.TempDir()
	src := &reliabilitySource{
		stubSource: &stubSource{
			name:    "batchsrc",
			baseURL: "https://jmcomic.invalid",
			detail:  sources.MangaInfo{Title: "批量控制样书", MangaID: "batch-1", URL: "book"},
			chapters: []sources.Chapter{
				{Title: "第 1 话", URL: "ch1"},
				{Title: "第 2 话", URL: "ch2"},
				{Title: "第 3 话", URL: "ch3"},
				{Title: "第 4 话", URL: "ch4"},
			},
			pageURLs: map[string][]string{
				"ch1": {guardMedia + "-b-ch1-1", guardMedia + "-b-ch1-2"},
				"ch2": {guardMedia + "-b-ch2-1"},
				"ch3": {guardMedia + "-b-ch3-1"},
				"ch4": {guardMedia + "-b-ch4-1"},
			},
		},
	}

	svc, err := NewService(ServiceOptions{DataDir: dataDir, GeneralSources: []sources.Source{src}})
	baselineCheck(t, err)
	defer svc.Close()

	pngBytes := makeSamplePNG(t, 16, 24)
	blockCh1 := make(chan struct{})
	var failCh3 atomic.Bool
	failCh3.Store(true)

	svc.engine.SetJMImageReader(func(ctx context.Context, rawURL string) ([]byte, error) {
		if strings.HasSuffix(rawURL, "-b-ch1-2") {
			select {
			case <-blockCh1:
			case <-ctx.Done():
				return nil, ctx.Err()
			}
		}
		if strings.HasSuffix(rawURL, "-b-ch3-1") && failCh3.Load() {
			return nil, errors.New("ch3 temporary failure")
		}
		return pngBytes, nil
	})

	detail, err := svc.GetDetail(t.Context(), src.name, "book")
	baselineCheck(t, err)
	d := svc.Downloader()

	tasks, err := d.enqueue(EnqueueDownloadRequest{
		SourceID: detail.SourceID, BookID: detail.BookID, BookTitle: detail.Title,
		Chapters: detail.Chapters,
	})
	baselineCheck(t, err)

	waitCtx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	cur := d.Summary()
	for {
		t1, ok := findTaskByChapter(cur.Tasks, "ch1")
		if ok && t1.Status == "downloading" && t1.CompletedPages == 1 {
			break
		}
		if waitCtx.Err() != nil {
			t.Fatalf("等待 ch1 进入在途态超时: %+v", cur.Tasks)
		}
		cur = d.WaitSummary(waitCtx, cur.Epoch, cur.Cursor)
	}

	// 1. PauseAll 暂停所有 downloading + queued 任务，且 PendingResume 必须为 false。
	if paused := d.PauseAll(); paused != 4 {
		t.Fatalf("PauseAll 应暂停 4 个任务，实际 %d", paused)
	}
	afterPause := d.Summary()
	if afterPause.Active != 0 {
		t.Fatalf("PauseAll 后活跃数应为 0: %+v", afterPause)
	}
	for _, tk := range afterPause.Tasks {
		if tk.Status != "paused" || tk.PendingResume {
			t.Fatalf("显式 PauseAll 后任务应为 paused 且 PendingResume=false: %+v", tk)
		}
	}

	// 2. 取消 ch4（验证 Cancel 清理 .staging），放行 ch1 后调用 ResumeAll。
	if !d.Cancel(tasks[3].TaskID) {
		t.Fatal("Cancel ch4 失败")
	}
	close(blockCh1)
	if resumed := d.ResumeAll(); resumed != 3 {
		t.Fatalf("ResumeAll 应恢复剩余 3 个 paused 任务，实际 %d", resumed)
	}
	afterResume := waitDownloaderIdle(t, d)

	t1, _ := findTaskByChapter(afterResume.Tasks, "ch1")
	t2, _ := findTaskByChapter(afterResume.Tasks, "ch2")
	t3, _ := findTaskByChapter(afterResume.Tasks, "ch3")
	t4, _ := findTaskByChapter(afterResume.Tasks, "ch4")
	if t1.Status != "completed" || t2.Status != "completed" || t3.Status != "failed" || t4.Status != "cancelled" {
		t.Fatalf("执行后各任务状态不符: %+v", afterResume.Tasks)
	}

	// 3. ClearFinished 仅清理 completed 与 cancelled（ch1, ch2, ch4 共 3 项），保留 failed（ch3），且已发布离线章仍在！
	if cleared := d.ClearFinished(); cleared != 3 {
		t.Fatalf("ClearFinished 应清理 3 条终态记录，实际 %d", cleared)
	}
	afterClear := d.Summary()
	if len(afterClear.Tasks) != 1 || afterClear.Tasks[0].ChapterID != "ch3" || afterClear.Tasks[0].Status != "failed" {
		t.Fatalf("ClearFinished 后队列应仅剩 failed 的 ch3: %+v", afterClear.Tasks)
	}
	if _, ok := d.LoadOfflineChapter(detail.BookKey, "ch1"); !ok {
		t.Fatal("ClearFinished 不得删除已发布的 ch1 离线章节")
	}
	if _, ok := d.LoadOfflineChapter(detail.BookKey, "ch2"); !ok {
		t.Fatal("ClearFinished 不得删除已发布的 ch2 离线章节")
	}
	if ov := d.Overview(0); len(ov.OfflineBooks) != 1 || ov.OfflineBooks[0].ChapterCount != 2 {
		t.Fatalf("ClearFinished 后已发布离线总览应保持 2 章: %+v", ov.OfflineBooks)
	}

	// 4. RetryFailed 将 ch3 重新排队并在上游恢复后下载完成。
	failCh3.Store(false)
	if retried := d.RetryFailed(); retried != 1 {
		t.Fatalf("RetryFailed 应重试 1 条失败记录，实际 %d", retried)
	}
	finalSummary := waitDownloaderIdle(t, d)
	if len(finalSummary.Tasks) != 1 || finalSummary.Tasks[0].Status != "completed" {
		t.Fatalf("RetryFailed 后 ch3 应下载完成: %+v", finalSummary.Tasks)
	}
	if got := d.DownloadCounts()[detail.BookKey]; got != 3 {
		t.Fatalf("3 章均应已离线发布，实际计数 %d", got)
	}
}

// TestDownloadStagingIsolationDamageDetectionAndPageRepair 验证 M4-2：
// 1. 已下载 10 页章节，重下至第 4 页时上游报错失败：未完成 .staging 不计入可读章，原 10 页旧副本仍可经 OfflineDetail / ReadOfflineImage 正常读取；
// 2. 人为破坏正式目录第 3、7 页文件后，Overview() 报告 Damaged: true，调用 RepairChapter 仅重拉 2 页即修复恢复可读；
// 3. 调用 store.ClearDiskCache() 不影响已下载章和待续传 .staging 候选页。
func TestDownloadStagingIsolationDamageDetectionAndPageRepair(t *testing.T) {
	dataDir := t.TempDir()

	makeChapterURLs := func(rev string, count int) []string {
		out := make([]string, count)
		for i := range count {
			out[i] = fmt.Sprintf("%s-%s-page-%02d", guardMedia, rev, i+1)
		}
		return out
	}

	src := &reliabilitySource{
		stubSource: &stubSource{
			name:    "repairsrc",
			baseURL: "https://jmcomic.invalid",
			detail:  sources.MangaInfo{Title: "按页修复样书", MangaID: "repair-book", URL: "book"},
			chapters: []sources.Chapter{
				{Title: "第 1 话", URL: "ch1"},
				{Title: "第 2 话", URL: "ch2"},
			},
			pageURLs: map[string][]string{
				"ch1": makeChapterURLs("v1", 10),
				"ch2": makeChapterURLs("ch2v1", 6),
			},
		},
	}

	svc, err := NewService(ServiceOptions{DataDir: dataDir, GeneralSources: []sources.Source{src}})
	baselineCheck(t, err)
	defer svc.Close()

	v1Pages := make([][]byte, 10)
	for i := range v1Pages {
		v1Pages[i] = makeSamplePNG(t, 20+i, 30+i)
	}
	v2Page := makeSamplePNG(t, 60, 80)

	var upstreamImageHits atomic.Int64
	var failCh2After3 atomic.Bool

	svc.engine.SetJMImageReader(func(_ context.Context, rawURL string) ([]byte, error) {
		upstreamImageHits.Add(1)
		var idx int
		if _, scanErr := fmt.Sscanf(rawURL, guardMedia+"-v1-page-%02d", &idx); scanErr == nil && idx >= 1 && idx <= 10 {
			return v1Pages[idx-1], nil
		}
		if _, scanErr := fmt.Sscanf(rawURL, guardMedia+"-v2-page-%02d", &idx); scanErr == nil {
			if idx >= 4 {
				return nil, errors.New("upstream error at page 4")
			}
			return v2Page, nil
		}
		if _, scanErr := fmt.Sscanf(rawURL, guardMedia+"-ch2v1-page-%02d", &idx); scanErr == nil {
			if failCh2After3.Load() && idx > 3 {
				return nil, errors.New("ch2 temporary upstream failure")
			}
			return v1Pages[idx-1], nil
		}
		return nil, fmt.Errorf("unexpected url: %s", rawURL)
	})

	detail, err := svc.GetDetail(t.Context(), src.name, "book")
	baselineCheck(t, err)
	baselineCheck(t, svc.Store().UpsertShelf(ShelfEntry{
		BookKey: detail.BookKey, SourceID: detail.SourceID, BookID: detail.BookID, Title: detail.Title,
	}))

	d := svc.Downloader()
	// 第一步：首次完整下载 ch1（10 页 v1）。
	_, err = d.enqueue(EnqueueDownloadRequest{
		SourceID: detail.SourceID, BookID: detail.BookID, BookTitle: detail.Title,
		Chapters: []ChapterSummary{detail.Chapters[0]},
	})
	baselineCheck(t, err)
	s1 := waitDownloaderIdle(t, d)
	if tk, ok := findTaskByChapter(s1.Tasks, "ch1"); !ok || tk.Status != "completed" || tk.CompletedPages != 10 {
		t.Fatalf("ch1 首次 10 页下载应成功: %+v", s1.Tasks)
	}

	origManifest, ok := d.LoadOfflineChapter(detail.BookKey, "ch1")
	if !ok || len(origManifest.Pages) != 10 {
		t.Fatalf("应已发布 10 页正式清单: ok=%v", ok)
	}

	// 第二步：上游切换到 v2，重下 ch1 至第 4 页时报错失败；同时让新章节 ch2 下到第 3 页报错失败（留在 .staging）。
	src.setPageURLs("ch1", makeChapterURLs("v2", 10))
	failCh2After3.Store(true)
	_, err = d.enqueue(EnqueueDownloadRequest{
		SourceID: detail.SourceID, BookID: detail.BookID, BookTitle: detail.Title,
		Chapters: []ChapterSummary{detail.Chapters[0], detail.Chapters[1]},
	})
	baselineCheck(t, err)
	s2 := waitDownloaderIdle(t, d)
	for _, cid := range []string{"ch1", "ch2"} {
		if tk, ok := findTaskByChapter(s2.Tasks, cid); !ok || tk.Status != "failed" {
			t.Fatalf("%s 重下/下载遇错应处于 failed: %+v", cid, s2.Tasks)
		}
	}

	// 断言两章的 .staging 候选目录均在磁盘，但未完成 ch2.staging 在任何入口可读数均为 0，且 ch1 原 10 页旧副本毫发无损！
	if _, err := os.Stat(d.stagingDir(detail.BookKey, "ch1")); err != nil {
		t.Fatalf("ch1 失败后候选目录 .staging 应存在: %v", err)
	}
	if _, err := os.Stat(d.stagingDir(detail.BookKey, "ch2")); err != nil {
		t.Fatalf("ch2 失败后候选目录 .staging 应存在: %v", err)
	}
	if got := d.DownloadCounts()[detail.BookKey]; got != 1 {
		t.Fatalf("未完成 .staging 误报可读数必须为 0，已下载章计数应仍为 1，实际 %d", got)
	}
	if dm := d.DownloadedMap(detail.BookKey); len(dm) != 1 || dm["ch1"] != 10 {
		t.Fatalf("DownloadedMap 应仅含原 10 页 ch1: %v", dm)
	}
	ovBeforeDamage := d.Overview(svc.Store().CacheBytes())
	if len(ovBeforeDamage.OfflineBooks) != 1 || ovBeforeDamage.OfflineBooks[0].ChapterCount != 1 ||
		ovBeforeDamage.OfflineBooks[0].Chapters[0].Damaged {
		t.Fatalf("重下失败不得污染原正式章节总览: %+v", ovBeforeDamage.OfflineBooks)
	}

	offDetail, ok := svc.OfflineDetail(detail.SourceID, detail.BookID, "ch1")
	if !ok || !offDetail.Chapters[0].Downloaded || offDetail.Chapters[0].OfflinePages != 10 || offDetail.Chapters[1].Downloaded {
		t.Fatalf("OfflineDetail 应命中原 10 页 ch1 且忽略未完成 ch2: ok=%v chapters=%+v", ok, offDetail.Chapters)
	}
	for i, rec := range origManifest.Pages {
		raw, readErr := d.ReadOfflineImage(detail.BookKey, "ch1", rec.FileName)
		baselineCheck(t, readErr)
		if !bytes.Equal(raw, v1Pages[i]) {
			t.Fatalf("重下中途失败破坏了原正式副本第 %d 页", i+1)
		}
	}

	// 第三步：验证 ClearDiskCache() 绝不清理已发布离线章或待续传 .staging 候选页。
	baselineCheck(t, svc.Store().ClearDiskCache())
	if got := svc.Store().CacheBytes(); got != 0 {
		t.Fatalf("ClearDiskCache 后缓存字节应为 0，实际 %d", got)
	}
	failCh2After3.Store(false)
	upstreamImageHits.Store(0)
	if !d.Resume(StableHash(detail.BookKey + "::ch2")) {
		t.Fatal("恢复 ch2 失败")
	}
	waitDownloaderIdle(t, d)
	if got := upstreamImageHits.Load(); got != 3 {
		t.Fatalf("ClearDiskCache 后 ch2 的 .staging 候选 3 页应完好复用，仅需请求剩余 3 页，实际请求 %d 页", got)
	}

	// 第四步：人为破坏 ch1 正式目录第 3 页（篡改截断）与第 7 页（缺失），验证 Overview 报告 Damaged=true 且按页修复仅重拉 2 页！
	src.setPageURLs("ch1", makeChapterURLs("v1", 10))
	ch1Dir := d.chapterDir(detail.BookKey, "ch1")
	baselineCheck(t, os.WriteFile(filepath.Join(ch1Dir, origManifest.Pages[2].FileName), []byte("corrupted-bytes"), 0o644))
	baselineCheck(t, os.Remove(filepath.Join(ch1Dir, origManifest.Pages[6].FileName)))

	if _, ok := svc.OfflineDetail(detail.SourceID, detail.BookID, "ch1"); ok {
		t.Fatal("第 3、7 页损坏后 OfflineDetail 应拒绝直接打开损坏副本")
	}

	ovDamaged := d.Overview(0)
	var ch1Summary ChapterSummary
	var foundCh1 bool
	for _, ch := range ovDamaged.OfflineBooks[0].Chapters {
		if ch.ID == "ch1" {
			ch1Summary, foundCh1 = ch, true
			break
		}
	}
	if !foundCh1 || !ch1Summary.Damaged || !ch1Summary.Downloaded {
		t.Fatalf("破坏第 3、7 页后 Overview 应保留章节并报告 Damaged=true: %+v", ch1Summary)
	}

	upstreamImageHits.Store(0)
	baselineCheck(t, d.RepairChapter(detail.BookKey, "ch1"))
	sRepair := waitDownloaderIdle(t, d)
	repairTask, ok := findTaskByChapter(sRepair.Tasks, "ch1")
	if !ok || !repairTask.RepairOnly || repairTask.Status != "completed" || repairTask.CompletedPages != 10 {
		t.Fatalf("RepairChapter 任务完成状态异常: %+v", repairTask)
	}
	if got := upstreamImageHits.Load(); got != 2 {
		t.Fatalf("10 页章节仅破坏第 3、7 页时 RepairChapter 应精确重拉 2 页，实际重拉 %d 页", got)
	}

	ovRepaired := d.Overview(0)
	for _, ch := range ovRepaired.OfflineBooks[0].Chapters {
		if ch.ID == "ch1" && ch.Damaged {
			t.Fatalf("修复完成后 Overview 仍报告 Damaged=true: %+v", ch)
		}
	}
	if _, ok := svc.OfflineDetail(detail.SourceID, detail.BookID, "ch1"); !ok {
		t.Fatal("修复完成后 OfflineDetail 应恢复正常离线可读")
	}
	repairedManifest, ok := d.LoadOfflineChapter(detail.BookKey, "ch1")
	if !ok || len(repairedManifest.Pages) != 10 ||
		repairedManifest.EditionKey != detail.Chapters[0].EditionKey ||
		repairedManifest.ChapterKey != detail.Chapters[0].ChapterKey {
		t.Fatalf("修复后正式清单或版本双键不一致: %+v", repairedManifest)
	}
	for i, rec := range repairedManifest.Pages {
		raw, readErr := d.ReadOfflineImage(detail.BookKey, "ch1", rec.FileName)
		baselineCheck(t, readErr)
		if !bytes.Equal(raw, v1Pages[i]) {
			t.Fatalf("修复后第 %d 页图像内容不匹配", i+1)
		}
	}

	// 验证 ReverifyOfflineIndex + Overview 顺手清扫残留 .old-* 目录。
	oldResidual := ch1Dir + ".old-residual"
	baselineCheck(t, os.MkdirAll(oldResidual, 0o755))
	d.ReverifyOfflineIndex()
	_ = d.Overview(0)
	if _, err := os.Stat(oldResidual); !os.IsNotExist(err) {
		t.Fatalf("ReverifyOfflineIndex + Overview 应清扫残留 .old-* 目录: %v", err)
	}
}

// TestDownloadRepairGuardsAndCancelPreservesPublishedCopy 验证 RepairChapter 门禁（缺清单、禁源、异版冲突）、
// Cancel 仅删 .staging 不碰正式副本，以及 HTTP /v1/downloads/action 批量与修复路由。
func TestDownloadRepairGuardsAndCancelPreservesPublishedCopy(t *testing.T) {
	dataDir := t.TempDir()
	src := &reliabilitySource{
		stubSource: &stubSource{
			name:    "guardsrc",
			baseURL: "https://jmcomic.invalid",
			detail:  sources.MangaInfo{Title: "门禁样书", MangaID: "edition-a", URL: "book"},
			chapters: []sources.Chapter{
				{Title: "第 1 话", URL: "ch1"},
			},
			pageURLs: map[string][]string{
				"ch1": {guardMedia + "-g-v1-1", guardMedia + "-g-v1-2"},
			},
		},
	}

	srv, err := StartServer(ServiceOptions{DataDir: dataDir, GeneralSources: []sources.Source{src}})
	baselineCheck(t, err)
	defer srv.Stop()

	svc := srv.Service()
	d := svc.Downloader()
	img := makeSamplePNG(t, 18, 22)
	var failSecondPage atomic.Bool

	svc.engine.SetJMImageReader(func(_ context.Context, rawURL string) ([]byte, error) {
		if failSecondPage.Load() && strings.HasSuffix(rawURL, "-2") {
			return nil, errors.New("page 2 error")
		}
		return img, nil
	})

	detail, err := svc.GetDetail(t.Context(), src.name, "book")
	baselineCheck(t, err)

	// 未下载章节调用 RepairChapter 应拒绝返回 errLibraryInvalid。
	if err := d.RepairChapter(detail.BookKey, "ch1"); !errors.Is(err, errLibraryInvalid) {
		t.Fatalf("无正式清单时 RepairChapter 应返回 errLibraryInvalid，实际 %v", err)
	}

	_, err = d.enqueue(EnqueueDownloadRequest{
		SourceID: detail.SourceID, BookID: detail.BookID, BookTitle: detail.Title,
		Chapters: detail.Chapters,
	})
	baselineCheck(t, err)
	waitDownloaderIdle(t, d)

	// 重下新修订中途失败产生 .staging，调用 Cancel 应删除 .staging 且保留正式目录可读。
	src.setPageURLs("ch1", []string{guardMedia + "-g-v2-1", guardMedia + "-g-v2-2"})
	failSecondPage.Store(true)
	tasks, err := d.enqueue(EnqueueDownloadRequest{
		SourceID: detail.SourceID, BookID: detail.BookID, BookTitle: detail.Title,
		Chapters: detail.Chapters,
	})
	baselineCheck(t, err)
	waitDownloaderIdle(t, d)
	if _, err := os.Stat(d.stagingDir(detail.BookKey, "ch1")); err != nil {
		t.Fatalf("重下失败后 .staging 应存在: %v", err)
	}
	if !d.Cancel(tasks[0].TaskID) {
		t.Fatal("Cancel 失败")
	}
	if _, err := os.Stat(d.stagingDir(detail.BookKey, "ch1")); !os.IsNotExist(err) {
		t.Fatalf("Cancel 后应清理 .staging 候选目录: %v", err)
	}
	if m, ok := d.LoadOfflineChapter(detail.BookKey, "ch1"); !ok || len(m.Pages) != 2 {
		t.Fatal("Cancel 不得破坏已发布的正式章节目录")
	}

	// 禁源后调用 RepairChapter 应返回 errLibraryInvalid。
	_, err = svc.SetSourceEnabled(src.name, false)
	baselineCheck(t, err)
	if err := d.RepairChapter(detail.BookKey, "ch1"); !errors.Is(err, errLibraryInvalid) {
		t.Fatalf("来源已停用时 RepairChapter 应返回 errLibraryInvalid，实际 %v", err)
	}
	_, err = svc.SetSourceEnabled(src.name, true)
	baselineCheck(t, err)

	// 经 HTTP /v1/downloads/action 触发 repair_chapter 与 clear_finished。
	failSecondPage.Store(false)
	src.setPageURLs("ch1", []string{guardMedia + "-g-v1-1", guardMedia + "-g-v1-2"})
	baselineCheck(t, os.Remove(filepath.Join(d.chapterDir(detail.BookKey, "ch1"), "0002.png")))

	postAction := func(payload string) (int, DownloadsOverview) {
		t.Helper()
		req, err := http.NewRequestWithContext(t.Context(), http.MethodPost, "http://"+srv.Addr()+"/v1/downloads/action", strings.NewReader(payload))
		baselineCheck(t, err)
		req.Header.Set("X-Jove-Token", srv.Token())
		res, err := http.DefaultClient.Do(req)
		baselineCheck(t, err)
		defer res.Body.Close()
		raw, err := io.ReadAll(res.Body)
		baselineCheck(t, err)
		var ov DownloadsOverview
		if res.StatusCode == http.StatusOK {
			baselineCheck(t, json.Unmarshal(raw, &ov))
		}
		return res.StatusCode, ov
	}

	code, _ := postAction(fmt.Sprintf(`{"action":"repair_chapter","bookKey":%q,"chapterId":"ch1"}`, detail.BookKey))
	if code != http.StatusOK {
		t.Fatalf("HTTP repair_chapter 应返回 200，实际 %d", code)
	}
	waitDownloaderIdle(t, d)
	code, ov := postAction(`{"action":"clear_finished"}`)
	if code != http.StatusOK || len(ov.Tasks) != 0 || len(ov.OfflineBooks) != 1 || ov.OfflineBooks[0].Chapters[0].Damaged {
		t.Fatalf("HTTP clear_finished 后队列应清空且修复章节完好: code=%d ov=%+v", code, ov)
	}

	// 来源目录换版后调用 RepairChapter 应拒绝覆盖异版并返回 409 REVISION_CONFLICT。
	src.mu.Lock()
	src.detail.MangaID = "edition-b"
	src.mu.Unlock()
	_, err = svc.GetDetail(t.Context(), src.name, "book")
	baselineCheck(t, err)
	code, _ = postAction(fmt.Sprintf(`{"action":"repair_chapter","bookKey":%q,"chapterId":"ch1"}`, detail.BookKey))
	if code != http.StatusConflict {
		t.Fatalf("异版目录冲突时 HTTP repair_chapter 应返回 409，实际 %d", code)
	}
}

type blockingManifestSource struct {
	*reliabilitySource
	beforeImages func(context.Context) error
}

func (s *blockingManifestSource) GetChapterImages(ctx context.Context, chapterURL string) ([]string, error) {
	if s.beforeImages != nil {
		if err := s.beforeImages(ctx); err != nil {
			return nil, err
		}
	}
	return s.reliabilitySource.GetChapterImages(ctx, chapterURL)
}

func TestDownloaderCatalogDamagedProjectionAndResumePending(t *testing.T) {
	blockManifest := make(chan struct{})
	inManifest := make(chan struct{}, 1)
	var gateManifest atomic.Bool

	baseSrc := &reliabilitySource{
		stubSource: &stubSource{
			name:    "projsrc",
			baseURL: "https://jmcomic.invalid",
			detail:  sources.MangaInfo{Title: "目录损坏投影样书", MangaID: "edition-p", URL: "book"},
			chapters: []sources.Chapter{
				{Title: "第1话", URL: "ch1"},
				{Title: "第2话", URL: "ch2"},
			},
			pageURLs: map[string][]string{
				"ch1": {guardMedia + "-p1-1", guardMedia + "-p1-2"},
				"ch2": {guardMedia + "-p2-1", guardMedia + "-p2-2"},
			},
		},
	}
	src := &blockingManifestSource{
		reliabilitySource: baseSrc,
		beforeImages: func(ctx context.Context) error {
			if gateManifest.Load() {
				select {
				case inManifest <- struct{}{}:
				default:
				}
				select {
				case <-blockManifest:
				case <-ctx.Done():
					return ctx.Err()
				}
			}
			return nil
		},
	}

	root := t.TempDir()
	srv, err := StartServer(ServiceOptions{DataDir: root, GeneralSources: []sources.Source{src}})
	baselineCheck(t, err)
	stopped := false
	defer func() {
		if !stopped {
			srv.Stop()
		}
	}()

	svc := srv.Service()
	img := makeSamplePNG(t, 18, 22)
	svc.engine.SetJMImageReader(func(_ context.Context, _ string) ([]byte, error) {
		return img, nil
	})
	detail, err := svc.GetDetail(t.Context(), baseSrc.name, "book")
	baselineCheck(t, err)
	d := svc.Downloader()

	_, err = d.enqueue(EnqueueDownloadRequest{
		SourceID: detail.SourceID, BookID: detail.BookID, BookTitle: detail.Title,
		Chapters: detail.Chapters[:1],
	})
	baselineCheck(t, err)
	waitDownloaderIdle(t, d)

	// 破坏 ch1 第 2 页，验证 /v1/books/chapters?cached=1 与 /v1/detail 透出 Damaged: true，而 /v1/reader/offline 严格拦截。
	baselineCheck(t, os.Remove(filepath.Join(d.chapterDir(detail.BookKey, "ch1"), "0002.png")))

	cachedProj, err := svc.cachedCatalog(baseSrc.name, "book")
	baselineCheck(t, err)
	if cachedProj.Chapters[0].Downloaded || !cachedProj.Chapters[0].Damaged {
		t.Fatalf("cachedCatalog 应标注离线缺页章节 Downloaded=false 且 Damaged=true，实际 %+v", cachedProj.Chapters[0])
	}
	liveProj, err := svc.GetDetail(t.Context(), baseSrc.name, "book")
	baselineCheck(t, err)
	if liveProj.Chapters[0].Downloaded || !liveProj.Chapters[0].Damaged {
		t.Fatalf("GetDetail 应标注离线缺页章节 Downloaded=false 且 Damaged=true，实际 %+v", liveProj.Chapters[0])
	}
	if _, ok := svc.OfflineDetail(baseSrc.name, "book", "ch1"); ok {
		t.Fatal("OfflineDetail 必须拒绝损坏章节")
	}

	// 修复后 Damaged 归零。
	baselineCheck(t, d.RepairChapter(detail.BookKey, "ch1"))
	waitDownloaderIdle(t, d)
	repairedProj, err := svc.cachedCatalog(baseSrc.name, "book")
	baselineCheck(t, err)
	if !repairedProj.Chapters[0].Downloaded || repairedProj.Chapters[0].Damaged {
		t.Fatalf("修复后 cachedCatalog 应恢复 Damaged=false，实际 %+v", repairedProj.Chapters[0])
	}

	// 测试在拉取章节清单中途关闭服务：不得标为 failed，重启后应恢复为 paused + PendingResume=true，
	// 且 ResumePending 不唤醒用户手动暂停的任务。
	gateManifest.Store(true)
	tasks, err := d.enqueue(EnqueueDownloadRequest{
		SourceID: detail.SourceID, BookID: detail.BookID, BookTitle: detail.Title,
		Chapters: detail.Chapters,
	})
	baselineCheck(t, err)
	<-inManifest
	// 将第 2 个排队任务手动暂停（PendingResume=false），第 1 个任务在清单拉取阶段遇服务关闭。
	if !d.Pause(tasks[1].TaskID) {
		t.Fatal("手动暂停第 2 个任务失败")
	}
	srv.Stop()
	stopped = true
	close(blockManifest)
	gateManifest.Store(false)

	srv2, err := StartServer(ServiceOptions{DataDir: root, GeneralSources: []sources.Source{src}})
	baselineCheck(t, err)
	defer srv2.Stop()
	srv2.Service().engine.SetJMImageReader(func(_ context.Context, _ string) ([]byte, error) {
		return img, nil
	})

	d2 := srv2.Service().Downloader()
	sum := d2.Summary()
	if len(sum.Tasks) != 2 {
		t.Fatalf("重启后应恢复 2 项任务，实际 %+v", sum.Tasks)
	}
	t1, ok1 := findTaskByChapter(sum.Tasks, "ch1")
	t2, ok2 := findTaskByChapter(sum.Tasks, "ch2")
	if !ok1 || t1.Status != "paused" || !t1.PendingResume {
		t.Fatalf("清单拉取阶段关闭的任务应恢复为 paused+PendingResume=true，实际 %+v", t1)
	}
	if !ok2 || t2.Status != "paused" || t2.PendingResume {
		t.Fatalf("手动暂停的任务重启后应保持 PendingResume=false，实际 %+v", t2)
	}

	if resumed := d2.ResumePending(); resumed != 1 {
		t.Fatalf("ResumePending 应仅唤醒 1 项待继续任务，实际 %d", resumed)
	}
	waitDownloaderIdle(t, d2)
	afterSum := d2.Summary()
	afterT1, _ := findTaskByChapter(afterSum.Tasks, "ch1")
	afterT2, _ := findTaskByChapter(afterSum.Tasks, "ch2")
	if afterT1.Status != "completed" || afterT2.Status != "paused" {
		t.Fatalf("ResumePending 后待继续任务应完成、手动暂停任务应保持 paused，实际 t1=%+v t2=%+v", afterT1, afterT2)
	}
}
