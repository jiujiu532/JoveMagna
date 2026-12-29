package mobilecore

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"testing"
	"testing/synctest"
	"time"
)

func TestImageSchedulerPressureAndByteLRU(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		f := newImageFixture(t, 5)
		unit := maxMemCacheBytes / 4
		for _, key := range []string{"a", "b", "c", "d"} {
			f.writeMemCache(key, make([]byte, 1, unit), "image/png")
		}
		f.readMemCache("a")
		f.writeMemCache("e", make([]byte, 2, unit), "image/png")
		f.writeMemCache("large", make([]byte, 1, unit+1), "image/png")
		if _, ok := f.readMemCache("b"); ok || f.memCacheBytes != maxMemCacheBytes || len(f.memCache) != 4 {
			t.Fatalf("只应淘汰最旧图，超大图不得挤出热图：%v，%d", f.memCacheKeys, f.memCacheBytes)
		}
		f.writeMemCache("a", []byte{1}, "image/png")
		if f.memCacheBytes != 3*unit+1 {
			t.Fatal("同键替换没有归还原底层数组开销")
		}
		first := f.fetch(withImagePrefetch(t.Context()), 0)
		x := f.started(t, 0)
		second := f.fetch(withImagePrefetch(t.Context()), 1)
		if len(f.starts) != 0 {
			t.Fatal("字节预算接近耗尽时应收缩预取")
		}
		visible := f.fetch(t.Context(), 2)
		f.started(t, 2).reply <- f.png
		baselineCheck(t, <-visible)
		x.reply <- f.png
		baselineCheck(t, <-first)
		f.started(t, 1).reply <- f.png
		baselineCheck(t, <-second)
	})
}

func TestImageSchedulerLongChapter(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		f := newImageFixture(t, 300)
		samples := [][]byte{makeSamplePNG(t, 36, 48), makeSamplePNG(t, 72, 48), makeSamplePNG(t, 36, 540)}
		calls, peak := 0, 0
		f.engine.SetJMImageReader(func(ctx context.Context, url string) ([]byte, error) {
			calls++
			return samples[(calls-1)%len(samples)], nil
		})
		for pass := range 3 {
			for i := range f.pages {
				if pass%2 != 0 {
					i = len(f.pages) - 1 - i
				}
				data, _, err := f.FetchImageByToken(t.Context(), f.pages[i].ImageToken)
				baselineCheck(t, err)
				if !bytes.Equal(data, samples[i%len(samples)]) {
					t.Fatalf("第 %d 轮第 %d 页原图不符", pass+1, i+1)
				}
				peak = max(peak, f.memCacheBytes)
			}
			synctest.Wait()
			if peak > maxMemCacheBytes || len(f.memCache) != maxMemCacheItem || calls != len(f.pages) || len(f.images.active)+len(f.images.queue) != 0 {
				t.Fatalf("往返 %d 轮：上游 %d，缓存 %d 张，峰值 %d", pass+1, calls, len(f.memCache), peak)
			}
			far := 0
			if pass%2 != 0 {
				far = len(f.pages) - 1
			}
			if _, ok := f.readMemCache(f.imageTokens[f.pages[far].ImageToken].cacheKey); ok {
				t.Fatal("远图没有释放")
			}
		}
		f.Close()
		t.Logf("300 页正/反/正，原图获取 %d 次，Go 缓存峰值 %d 字节，退出保留 %d 字节", calls, peak, f.memCacheBytes)
		if f.memCacheBytes != 0 || len(f.memCache) != 0 {
			t.Fatal("核心退出后继续保留图片")
		}
	})
}

func TestImageSchedulerFairnessAndQueueWithdrawal(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		f := newImageFixture(t, 16)
		ctx, stop := context.WithCancel(t.Context())
		defer stop()
		var running []imageTransfer
		for i := range imageSlots {
			f.fetch(ctx, i)
			running = append(running, f.started(t, i))
		}
		download := f.fetch(withImageDownload(ctx), 6)
		prefetch := f.fetch(withImagePrefetch(ctx), 7)
		visible, cancel := context.WithCancel(ctx)
		abandoned := f.fetch(visible, 6)
		cancel()
		synctest.Wait()
		if !errors.Is(<-abandoned, context.Canceled) {
			t.Fatal("排队中的前台消费者应能单独退出")
		}
		for i := 8; i < 12; i++ {
			f.fetch(ctx, i)
		}
		// 前台消费者离开后第 6 页应退回下载级；持续前台流量中第 4 次让最早排队者推进。
		for i, want := range []int{8, 9, 10, 6, 11, 7} {
			running[i].reply <- f.png
			running[i] = f.started(t, want)
		}
		if len(download)+len(prefetch) != 0 {
			t.Fatal("未放行前不应返回成功")
		}
		for _, x := range running {
			x.reply <- f.png
		}
		synctest.Wait()
		baselineCheck(t, <-download)
		baselineCheck(t, <-prefetch)
	})
}

func TestImageSchedulerPrioritiesAndCancellation(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		f := newImageFixture(t, 11)
		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		var active []imageTransfer
		for i := range imageSlots {
			f.fetch(ctx, i)
			active = append(active, f.started(t, i))
		}
		cover := make(chan error, 1)
		go func() {
			_, _, err := f.FetchCover(ctx, f.book.SourceID, f.book.BookID, guardMedia+"6", "")
			cover <- err
		}()
		synctest.Wait()
		f.fetch(withImageDownload(ctx), 7)
		f.fetch(withImagePrefetch(ctx), 8)
		aborted, withdraw := context.WithCancel(ctx)
		obsolete := f.fetch(aborted, 9)
		withdraw()
		synctest.Wait()
		if !errors.Is(<-obsolete, context.Canceled) || len(f.starts) != 0 {
			t.Fatal("已撤销的独占页不应回源")
		}
		for i, page := range []int{8, 7, 6} {
			active[i].reply <- f.png
			active[i] = f.started(t, page)
		}
		active[2].reply <- f.png
		baselineCheck(t, <-cover)
		synctest.Wait()
		if len(f.starts) != 0 || len(f.images.queue) != 0 {
			t.Fatal("取消后队列仍有无效需求")
		}
	})
}

func TestImageSchedulerDisableAndLateReturn(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		f := newImageFixture(t, 10)
		// 即使上游不及时遵守取消，也要即时返回，不得缓存或重放旧任务。
		f.engine.SetJMImageReader(func(ctx context.Context, url string) ([]byte, error) {
			x := imageTransfer{url, ctx, make(chan []byte, 1)}
			f.starts <- x
			return <-x.reply, nil
		})
		var calls []<-chan error
		var active []imageTransfer
		for i := range imageBackgroundSlots {
			calls = append(calls, f.fetch(withImagePrefetch(t.Context()), i))
			active = append(active, f.started(t, i))
		}
		calls = append(calls, f.fetch(withImageDownload(t.Context()), 6))
		_, err := f.SetSourceEnabled(f.book.SourceID, false)
		baselineCheck(t, err)
		calls = append(calls, f.fetch(t.Context(), 7))
		_, err = f.SetSourceEnabled(f.book.SourceID, true)
		baselineCheck(t, err)
		synctest.Wait()
		for _, done := range calls {
			if len(done) == 0 || !errors.Is(<-done, context.Canceled) {
				t.Fatal("禁源未唤醒全部等待者")
			}
		}
		fresh := f.fetch(t.Context(), 0)
		if len(f.starts) != 0 {
			t.Fatal("重启来源后重放排队页，或旧传输结束前已重复取图")
		}
		for _, x := range active {
			if x.ctx.Err() == nil {
				t.Fatal("未向在途传输传递取消")
			}
			x.reply <- f.png
		}
		x := f.started(t, 0)
		if f.memCacheBytes != 0 || f.store.CacheBytes() != 0 {
			t.Fatal("旧代迟到图进入了缓存")
		}
		x.reply <- f.png
		baselineCheck(t, <-fresh)
		_, err = f.SetSourceEnabled(f.book.SourceID, false)
		baselineCheck(t, err)
		if !errors.Is(<-f.fetch(t.Context(), 0), context.Canceled) {
			t.Fatal("禁源后在线句柄不应借缓存充当离线副本")
		}
	})
}

func TestImageSchedulerBackoffAndClose(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		f := newImageFixture(t, 8)
		failed := f.fetch(withImagePrefetch(t.Context()), 0)
		f.started(t, 0)
		time.Sleep(26 * time.Second)
		synctest.Wait()
		if err := <-failed; !errors.Is(err, context.DeadlineExceeded) {
			t.Fatalf("超时未反馈：%v", err)
		}
		first := f.fetch(withImagePrefetch(t.Context()), 1)
		f.started(t, 1)
		queued := f.fetch(withImagePrefetch(t.Context()), 2)
		if len(f.starts) != 0 {
			t.Fatal("超时后应收缩预取窗口")
		}
		retry := f.fetch(t.Context(), 0)
		f.started(t, 0).reply <- f.png
		baselineCheck(t, <-retry)
		if f.memCacheBytes == 0 {
			t.Fatal("手动重试应能越过受限预取并写入缓存")
		}
		f.Close()
		synctest.Wait()
		if !errors.Is(<-first, context.Canceled) || !errors.Is(<-queued, context.Canceled) ||
			len(f.images.active)+len(f.images.queue)+len(f.starts)+f.memCacheBytes != 0 {
			t.Fatal("关闭后应撤销在途、排队请求并释放内存")
		}
	})
}

// 引擎的进程内读取器逐个放行请求；不打开端口、不等待真实时钟。
type imageTransfer struct {
	url   string
	ctx   context.Context
	reply chan []byte
}

type imageFixture struct {
	*Service
	book   MangaDetail
	pages  []PageEntry
	starts chan imageTransfer
	png    []byte
}

func newImageFixture(t *testing.T, count int) *imageFixture {
	t.Helper()
	s, src := newCatalogFixture(t, 1)
	src.baseURL = "https://jmcomic.invalid"
	src.pageURLs = map[string][]string{"c1": {}}
	for i := range count {
		src.pageURLs["c1"] = append(src.pageURLs["c1"], fmt.Sprint(guardMedia, i))
	}
	book := fixtureDetail(t, s, true)
	m, err := s.chapterManifest(t.Context(), book.SourceID, book.BookID, book.Chapters[0])
	baselineCheck(t, err)
	f := &imageFixture{s, book, m.Pages, make(chan imageTransfer, count+5), makeSamplePNG(t, 24, 36)}
	s.engine.SetJMImageReader(func(ctx context.Context, url string) ([]byte, error) {
		x := imageTransfer{url, ctx, make(chan []byte, 1)}
		f.starts <- x
		select {
		case data := <-x.reply:
			return data, nil
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	})
	return f
}

func (f *imageFixture) fetch(ctx context.Context, i int) <-chan error {
	done := make(chan error, 1)
	go func() {
		data, ct, err := f.FetchImageByToken(ctx, f.pages[i].ImageToken)
		if err == nil && (ct != "image/png" || !bytes.Equal(data, f.png)) {
			err = fmt.Errorf("第 %d 页未收到完整原图", i)
		}
		done <- err
	}()
	synctest.Wait()
	return done
}

func (f *imageFixture) started(t *testing.T, page int) imageTransfer {
	t.Helper()
	synctest.Wait()
	if len(f.starts) != 1 {
		t.Fatalf("应只开始第 %d 页，实际新增 %d 次请求", page, len(f.starts))
	}
	got := <-f.starts
	if got.url != fmt.Sprint(guardMedia, page) {
		t.Fatalf("应先调度第 %d 页，实际 %s", page, got.url)
	}
	return got
}

func TestImageSchedulerDownloadAndReader(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		f := newImageFixture(t, imageSlots+1)
		book := f.book
		baselineCheck(t, f.changeChapters(catalogCommand(book, "download", book.Chapters[0])))
		synctest.Wait()
		if len(f.starts) != imageBackgroundSlots {
			t.Fatalf("下载没有保留前台额度：%d", len(f.starts))
		}
		pending := map[string]imageTransfer{}
		for len(f.starts) > 0 {
			x := <-f.starts
			pending[x.url] = x
		}
		var active, queued int
		for i := range imageSlots {
			if _, ok := pending[fmt.Sprint(guardMedia, i)]; ok {
				active = i
			} else {
				queued = i
			}
		}
		ctx, cancel := context.WithCancel(t.Context())
		done := f.fetch(ctx, active)
		cancel()
		synctest.Wait()
		if !errors.Is(<-done, context.Canceled) || pending[fmt.Sprint(guardMedia, active)].ctx.Err() != nil {
			t.Fatal("读者离开不应中断下载仍需要的同页请求")
		}
		visible := f.fetch(t.Context(), queued)
		x := f.started(t, queued)
		x.reply <- f.png
		baselineCheck(t, <-visible)
		for _, p := range pending {
			p.reply <- f.png
		}
		synctest.Wait()
		seen := len(pending) + 1
		for len(f.starts) != 0 {
			x := <-f.starts
			if _, duplicate := pending[x.url]; duplicate || x.url == fmt.Sprint(guardMedia, queued) {
				t.Fatal("上游重复取图")
			}
			seen++
			x.reply <- f.png
			synctest.Wait()
		}
		m, ok := f.downloader.LoadOfflineChapter(book.BookKey, book.Chapters[0].ID)
		if _, hit := f.readMemCache(f.imageTokens[f.pages[queued].ImageToken].cacheKey); !hit || len(f.memCache) != 1 {
			t.Fatal("下载独占页挤占了前台缓存，或共享页未缓存")
		}
		if !ok || len(m.Pages) != len(f.pages) || seen != len(f.pages) || f.downloader.Summary().OfflineRevision != 1 {
			t.Fatalf("下载应只取每页一次并完整发布：%d/%d，%+v", seen, len(f.pages), f.downloader.Summary())
		}
	})
}

func TestImageSchedulerHostPromotionAndLastConsumer(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		f := newImageFixture(t, 5)
		f.engine.SetPerHostLimit(4)
		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		for i := range 3 {
			f.fetch(withImageDownload(ctx), i)
			f.started(t, i)
		}
		prefetch, stop := context.WithCancel(withImagePrefetch(ctx))
		first := f.fetch(prefetch, 3)
		if len(f.starts) != 0 {
			t.Fatal("主机最后一个名额不应被预取占据")
		}
		visible, leave := context.WithCancel(ctx)
		second := f.fetch(visible, 3)
		x := f.started(t, 3)
		stop()
		synctest.Wait()
		if !errors.Is(<-first, context.Canceled) || x.ctx.Err() != nil || len(second) != 0 {
			t.Fatal("预取撤回不应取消已接管的正文")
		}
		leave()
		synctest.Wait()
		if !errors.Is(<-second, context.Canceled) || x.ctx.Err() == nil || len(f.starts) != 0 {
			t.Fatal("最后一个消费者撤回未中断上游，或请求被重复发出")
		}
		retry := f.fetch(ctx, 3)
		f.started(t, 3).reply <- f.png
		baselineCheck(t, <-retry)
		baselineCheck(t, <-f.fetch(ctx, 3))
		if len(f.starts) != 0 {
			t.Fatal("重试成功后应命中缓存")
		}
	})
}
