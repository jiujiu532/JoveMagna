package httpclient

import (
	"bytes"
	"context"
	"errors"
	"io"
	"net/http"
	"testing"
	"testing/synctest"
	"time"
)

type timedImageTransport struct{ png []byte }

func (tr timedImageTransport) RoundTrip(r *http.Request) (*http.Response, error) {
	select {
	case <-r.Context().Done():
		return nil, r.Context().Err()
	case <-time.After(1600 * time.Millisecond):
		return &http.Response{StatusCode: 200, ContentLength: int64(len(tr.png)), Body: io.NopCloser(bytes.NewReader(tr.png))}, nil
	}
}

func TestArchiveTransferBudgetAfterQueue(t *testing.T) {
	png := originalImages(t)["png"]
	synctest.Test(t, func(t *testing.T) {
		e := NewEngine(4)
		e.imageClient.Transport = timedImageTransport{png}
		ctx, cancel := context.WithTimeout(t.Context(), 40*time.Second)
		defer cancel()
		start := time.Now()
		done := make(chan error, 32)
		for range cap(done) {
			go func() {
				r, _, err := e.DownloadArchivePage(ctx, "https://images.test/page", "")
				if err == nil {
					err = r.Close()
				}
				done <- err
			}()
		}
		for range cap(done) {
			if err := <-done; err != nil {
				t.Errorf("在主机队列中耗尽了单页时限：%v", err)
			}
		}
		// 4 个位置保留 1 个给阅读，32 页应分 11 轮完成，末轮排队已超过 15 秒。
		if elapsed := time.Since(start); elapsed != 11*1600*time.Millisecond {
			t.Fatalf("实际耗时 %v，未按共享主机配额完成", elapsed)
		}
	})
}

func TestReaderBudgetDuringDownloads(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		const raw = "https://images.test/a"
		limit := NewHostLimiter(4)
		var slots []func()
		for range 3 {
			release, err := limit.Acquire(t.Context(), raw)
			if err != nil {
				t.Fatal(err)
			}
			slots = append(slots, release)
		}
		waiting := make(chan func(), 1)
		go func() {
			release, _ := limit.Acquire(t.Context(), raw)
			waiting <- release
		}()
		synctest.Wait()
		if len(waiting) != 0 {
			t.Fatal("后台下载不应占用最后一个阅读位置")
		}
		promote := make(chan struct{})
		visible := WithReaderPriority(t.Context(), promote)
		acquired := make(chan func(), 1)
		go func() {
			release, _ := limit.Acquire(visible, raw)
			acquired <- release
		}()
		synctest.Wait()
		if len(acquired) != 0 {
			t.Fatal("预读不应使用阅读器保留额度")
		}
		close(promote)
		reader := <-acquired
		ctx, cancel := context.WithCancel(visible)
		go func() {
			if _, err := limit.Acquire(ctx, raw); !errors.Is(err, context.Canceled) {
				t.Error("超过总额度或未取消等待")
			}
		}()
		synctest.Wait()
		cancel()
		synctest.Wait()
		limit.SetLimit(5)
		extra := <-waiting
		limit.SetLimit(4)
		reader()
		extra()
		for _, release := range slots {
			release()
		}
		if len(limit.buckets) != 0 {
			t.Fatal("额度或排队项未归还")
		}
	})
}
