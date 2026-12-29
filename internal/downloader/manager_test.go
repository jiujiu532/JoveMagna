package downloader

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"image"
	"image/png"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"jovecomic/internal/httpclient"
)

type queueSource func(context.Context, string) ([]string, error)

func (queueSource) Name() string    { return "queue" }
func (queueSource) BaseURL() string { return "http://127.0.0.1" }
func (s queueSource) GetChapterImages(ctx context.Context, raw string) ([]string, error) {
	return s(ctx, raw)
}

func queuePNG(t *testing.T) []byte {
	t.Helper()
	var b bytes.Buffer
	if err := png.Encode(&b, image.NewGray(image.Rect(0, 0, 16, 16))); err != nil {
		t.Fatal(err)
	}
	return b.Bytes()
}

func testQueue(t *testing.T) *Manager {
	t.Helper()
	m := NewManager(httpclient.NewEngine(32), 1, 8)
	t.Cleanup(func() {
		m.CancelAll()
		close(m.stopTicker)
	})
	return m
}

func waitQueue(t *testing.T, m *Manager, ready func(StatusPayload) bool) StatusPayload {
	t.Helper()
	updates := m.Subscribe()
	defer m.Unsubscribe(updates)
	deadline := time.After(5 * time.Second)
	for {
		s := m.Status()
		if ready(s) {
			return s
		}
		select {
		case <-updates:
		case <-deadline:
			t.Fatalf("队列超时: %+v", m.Status())
		}
	}
}

func idleQueue(s StatusPayload) bool { return !s.Running }

func TestQueueReuseRepairRetry(t *testing.T) {
	root := t.TempDir()
	page := queuePNG(t)
	dir := filepath.Join(root, "sample", "第01话_raw")
	if err := os.MkdirAll(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	for i, data := range [][]byte{page, page[:len(page)-1], bytes.Repeat([]byte("<html>"), 20)} {
		if err := os.WriteFile(filepath.Join(dir, fmt.Sprintf("%04d.png", i+1)), data, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	var requests, retries, recorded atomic.Int32
	host := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests.Add(1)
		switch r.URL.Path {
		case "/existing.png":
			t.Error("有效旧图不应回源")
		case "/retry.png":
			if retries.Add(1) == 1 {
				w.WriteHeader(http.StatusServiceUnavailable)
				return
			}
		}
		w.Write(page)
	}))
	t.Cleanup(host.Close)
	src := queueSource(func(context.Context, string) ([]string, error) {
		return []string{host.URL + "/existing.png", host.URL + "/fragment.png", host.URL + "/html.png", host.URL + "/retry.png"}, nil
	})
	m := testQueue(t)
	m.SetOnChapterComplete(func(url, chapter string, raw bool) {
		if url != "book" || chapter != "1" || !raw {
			t.Errorf("错误的追更记录: %s %s %v", url, chapter, raw)
		}
		recorded.Add(1)
	})
	m.Enqueue([]ChapterInput{{Title: "1 Raw", URL: "raw/1"}}, "sample", "book", src, root)
	s := waitQueue(t, m, idleQueue)
	if s.Total != 1 || s.Done != 1 || s.Tasks[0].Progress != 4 || s.Tasks[0].Bytes != 3*int64(len(page)) ||
		requests.Load() != 4 || retries.Load() != 2 || recorded.Load() != 1 {
		t.Fatalf("进度、实际取图字节或重试记录不符: %+v 请求 %d 重试页 %d 记录 %d", s, requests.Load(), retries.Load(), recorded.Load())
	}
	for i := 1; i <= 4; i++ {
		if got, err := os.ReadFile(filepath.Join(dir, fmt.Sprintf("%04d.png", i))); err != nil || !bytes.Equal(got, page) {
			t.Fatalf("第 %d 页未完整交付: %v", i, err)
		}
	}
	m.CancelTask(s.Tasks[0].ID)
	if m.Status().Done != 1 {
		t.Fatal("晚到的取消不应改写成功终态")
	}
}

func TestQueueRejectsMissingOrPartialChapters(t *testing.T) {
	root := t.TempDir()
	page := queuePNG(t)
	var calls, recorded atomic.Int32
	host := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		if r.URL.Path == "/missing.png" {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		w.Write(page)
	}))
	t.Cleanup(host.Close)
	src := queueSource(func(_ context.Context, raw string) ([]string, error) {
		switch raw {
		case "empty":
			return nil, nil
		case "partial":
			return []string{host.URL + "/good.png"}, errors.New("清单不完整")
		default:
			return []string{host.URL + "/good.png", host.URL + "/missing.png"}, nil
		}
	})
	m := testQueue(t)
	m.SetOnChapterComplete(func(string, string, bool) { recorded.Add(1) })
	m.Enqueue([]ChapterInput{{"1", "empty"}, {"2", "partial"}, {"3", "missing"}}, "sample", "book", src, root)
	s := waitQueue(t, m, idleQueue)
	if s.Failed != 3 || s.Done != 0 || recorded.Load() != 0 || calls.Load() != 2 || s.Tasks[2].Progress != 1 ||
		!strings.Contains(s.Tasks[2].Error, "第 2 页") || !strings.Contains(s.Tasks[2].Error, "404") {
		t.Fatalf("缺页或解析故障被误判: %+v 请求 %d 记录 %d", s, calls.Load(), recorded.Load())
	}
	m.CancelTask(s.Tasks[2].ID)
	if m.Status().Failed != 3 {
		t.Fatal("晚到的取消不应改写失败终态")
	}
}

func TestQueuePauseAppendAndResume(t *testing.T) {
	root := t.TempDir()
	page := queuePNG(t)
	started, release := make(chan struct{}), make(chan struct{})
	host := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/1.png" {
			close(started)
			select {
			case <-release:
			case <-r.Context().Done():
				return
			}
		}
		w.Write(page)
	}))
	t.Cleanup(host.Close)
	src := queueSource(func(_ context.Context, ch string) ([]string, error) {
		return []string{host.URL + "/" + ch + ".png"}, nil
	})
	m := testQueue(t)
	history := make(chan string, 2)
	m.SetOnChapterComplete(func(_ string, n string, _ bool) { history <- n })
	m.Enqueue([]ChapterInput{{"1", "1"}}, "sample", "book", src, root)
	select {
	case <-started:
	case <-time.After(3 * time.Second):
		t.Fatal("首章未发起")
	}
	id := m.Status().Tasks[0].ID
	m.PauseTask(id)
	m.Enqueue([]ChapterInput{{"2", "2"}}, "sample", "book", src, root)
	close(release)
	s := waitQueue(t, m, func(s StatusPayload) bool { return s.Done == 1 && s.Tasks[0].Progress == 1 && len(history) == 1 })
	if s.Tasks[0].Status != StatusPaused || !s.Running || <-history != "2" {
		t.Fatalf("暂停不能阻塞追加章节，也不能提前推进追更: %+v", s)
	}
	m.ResumeTask(id)
	if s := waitQueue(t, m, idleQueue); s.Done != 2 || len(history) != 1 || <-history != "1" {
		t.Fatalf("恢复后未正确完成: %+v", s)
	}
}

func TestQueueCancelDuringParse(t *testing.T) {
	root := t.TempDir()
	started, stopped := make(chan struct{}), make(chan struct{})
	src := queueSource(func(ctx context.Context, _ string) ([]string, error) {
		close(started)
		<-ctx.Done()
		close(stopped)
		return nil, ctx.Err()
	})
	m := testQueue(t)
	m.SetOnChapterComplete(func(string, string, bool) { t.Error("取消不应记录完成") })
	m.Enqueue([]ChapterInput{{"1", "1"}}, "sample", "book", src, root)
	select {
	case <-started:
	case <-time.After(3 * time.Second):
		t.Fatal("未开始解析")
	}
	m.PauseTask(m.Status().Tasks[0].ID)
	m.CancelAll()
	select {
	case <-stopped:
	case <-time.After(3 * time.Second):
		t.Fatal("取消未传递到解析器")
	}
	if s := waitQueue(t, m, idleQueue); s.Tasks[0].Status != StatusCancelled || s.Failed != 0 || s.Done != 0 {
		t.Fatalf("取消被错误覆盖: %+v", s)
	}
}

func TestQueueLiveConcurrency(t *testing.T) {
	root := t.TempDir()
	page := queuePNG(t)
	started, release := make(chan struct{}, 24), make(chan struct{})
	host := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		started <- struct{}{}
		select {
		case <-release:
			w.Write(page)
		case <-r.Context().Done():
		}
	}))
	t.Cleanup(host.Close)
	src := queueSource(func(context.Context, string) ([]string, error) {
		urls := make([]string, 12)
		for i := range urls {
			urls[i] = fmt.Sprintf("%s/%d.png", host.URL, i)
		}
		return urls, nil
	})
	m := testQueue(t)
	m.Enqueue([]ChapterInput{{"1", "1"}, {"2", "2"}}, "sample", "book", src, root)
	for count := 1; count <= 16; count++ {
		select {
		case <-started:
		case <-time.After(3 * time.Second):
			t.Fatalf("第 %d 个请求未得到并发名额: %+v", count, m.Status())
		}
		if count == 8 {
			if m.Status().Downloading != 1 {
				t.Fatal("初始章节并发未生效")
			}
			m.UpdateConcurrency(2, 16)
		}
	}
	m.UpdateConcurrency(1, 8)
	var updates sync.WaitGroup
	updates.Go(func() {
		for i := range 50 {
			m.UpdateConcurrency(i%2+1, i%8+8)
			m.Status()
		}
	})
	close(release)
	updates.Wait()
	s := waitQueue(t, m, idleQueue)
	if s.Done != 2 || s.Tasks[0].Progress != 12 || s.Tasks[1].Progress != 12 || len(started) != 8 {
		t.Fatalf("并发更新丢失、重复或阻塞任务: %+v", s)
	}
}
