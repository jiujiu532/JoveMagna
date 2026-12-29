package downloader

import (
	"context"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestLongNameKeepsCompleteCharacters(t *testing.T) {
	name := strings.Repeat("漫", 39)
	if got := SanitizeFilename(name + ".画"); got != name {
		t.Fatalf("截断目录名时留下了残缺字符或尾点：%q", got)
	}
}

func TestQueueNoChapterPathCollision(t *testing.T) {
	root := t.TempDir()
	m := testQueue(t)
	src := queueSource(func(context.Context, string) ([]string, error) { return nil, nil })
	both := []ChapterInput{{"第1话 上", "first"}, {"第1话 下", "second"}}
	if m.Enqueue(both, "sample", "book", src, root) != 0 || m.Status().Total != 0 {
		t.Fatal("重名目录不应进入队列")
	}
	if m.Enqueue(both[:1], "sample", "book", src, root) != 1 {
		t.Fatal("第一章未入队")
	}
	waitQueue(t, m, idleQueue)
	if m.Enqueue(both[1:], "sample", "book", src, root) != 0 {
		t.Fatal("跨请求目录冲突未拦截")
	}
	both[1].Title = "第1话 Raw"
	if CheckChapterPaths(both) != nil {
		t.Fatal("不同版本不应误判为冲突")
	}
}

func TestPauseWithdrawsQueuedParse(t *testing.T) {
	m := testQueue(t)
	m.prefetch = make(chan struct{}, 1)
	m.prefetch <- struct{}{}
	calls := make(chan string, 2)
	src := queueSource(func(_ context.Context, ch string) ([]string, error) {
		calls <- ch
		return nil, nil
	})
	root := t.TempDir()
	m.Enqueue([]ChapterInput{{"1", "paused"}}, "book", "book", src, root)
	id := m.Status().Tasks[0].ID
	m.PauseTask(id)
	<-m.prefetch
	m.Enqueue([]ChapterInput{{"2", "active"}}, "book", "book", src, root)
	waitQueue(t, m, func(s StatusPayload) bool { return s.Tasks[1].Status == StatusFailed })
	if len(calls) != 1 || <-calls != "active" {
		t.Fatal("暂停的待解析任务不应发出请求或阻塞后续章节")
	}
	m.ResumeTask(id)
	waitQueue(t, m, idleQueue)
	if len(calls) != 1 || <-calls != "paused" {
		t.Fatal("恢复后应且仅应解析一次原章节")
	}
}

func TestPauseWithdrawsQueuedHostRequests(t *testing.T) {
	m := testQueue(t)
	m.engine.SetPerHostLimit(4)
	page := queuePNG(t)
	started := make(chan struct{}, 8)
	resume := make(chan struct{})
	var requests atomic.Int32
	host := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests.Add(1)
		started <- struct{}{}
		select {
		case <-resume:
			_, _ = w.Write(page)
		case <-r.Context().Done():
		}
	}))
	defer host.Close()
	defer m.CancelAll()
	src := queueSource(func(context.Context, string) ([]string, error) {
		images := make([]string, 8)
		for i := range images {
			images[i] = fmt.Sprintf("%s/%d.png", host.URL, i)
		}
		return images, nil
	})
	m.Enqueue([]ChapterInput{{"1", "first"}}, "book", "book", src, t.TempDir())
	for range 3 {
		select {
		case <-started:
		case <-time.After(3 * time.Second):
			t.Fatal("未用完下载配额")
		}
	}
	id := m.Status().Tasks[0].ID
	m.PauseTask(id)
	close(resume)
	deadline := time.Now().Add(3 * time.Second)
	for {
		m.mu.Lock()
		active := m.activeImages
		m.mu.Unlock()
		if active == 0 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("暂停未释放等待配额")
		}
		time.Sleep(time.Millisecond)
	}
	if requests.Load() != 3 {
		t.Fatalf("暂停后仍发出额外请求：%d", requests.Load())
	}
	m.ResumeTask(id)
	if waitQueue(t, m, idleQueue).Done != 1 || requests.Load() != 8 {
		t.Fatal("恢复后页面重复下载或缺失")
	}
}
