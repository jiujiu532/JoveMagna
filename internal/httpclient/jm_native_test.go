package httpclient

import (
	"bytes"
	"context"
	"errors"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"testing/synctest"
	"time"
)

const (
	nativeRef   = "https://jmcomic.invalid/"
	nativeMedia = nativeRef + "v1/media/"
)

type jmTestTransport func(*http.Request) *http.Response

func (f jmTestTransport) RoundTrip(r *http.Request) (*http.Response, error) { return f(r), nil }

func TestJMNativeImageIsolation(t *testing.T) {
	const other = "https://images.test/"
	const loopback = "http://127.0.0.1/v1/media/a"
	page := originalImages(t)["png"]
	raw := nativeMedia + "Z" + strings.Repeat("a", 249) + "_1.png"
	transport := jmTestTransport(func(r *http.Request) *http.Response {
		switch r.URL.String() {
		case other + "page":
			return &http.Response{StatusCode: 200, ContentLength: int64(len(page)), Body: io.NopCloser(bytes.NewReader(page))}
		case other + "redirect":
			return &http.Response{StatusCode: 302, Header: http.Header{"Location": {raw}}, Body: http.NoBody}
		default:
			t.Errorf("虚拟地址或回环请求意外进入传输层：%s", r.URL)
			return &http.Response{StatusCode: 403, Body: http.NoBody}
		}
	})
	e, legacy := NewEngine(4), NewEngine(4)
	for _, engine := range []*Engine{e, legacy} {
		engine.imageClient.Transport = transport
		engine.localImages.Transport = transport
	}
	var reads, authorizations int
	denied := errors.New("不在清单中")
	e.SetJMImageAuthorizer(func(string, http.Header) bool { authorizations++; return false })
	e.SetJMImageReader(func(_ context.Context, got string) ([]byte, error) {
		reads++
		if got != raw {
			t.Errorf("读取器收到非预期地址：%q", got)
		}
		return page, denied
	})
	reject := func(engine *Engine, target, referer string) {
		t.Helper()
		if data, _, err := engine.DownloadBytes(t.Context(), target, referer); data != nil || err == nil || RetryableImageError(err) {
			t.Errorf("应直接拒绝 %q 来源 %q：%v", target, referer, err)
		}
	}
	for _, target := range []string{
		loopback, other + "page", "http://jmcomic.invalid/v1/media/a", "https://JMComic.invalid/v1/media/a",
		"https://user@jmcomic.invalid/v1/media/a", "https://jmcomic.invalid:443/v1/media/a", nativeRef + "album/1",
		nativeMedia, nativeMedia + ".a", nativeMedia + "../a", nativeMedia + "a/b", nativeMedia + "a%2Fb",
		nativeMedia + "%61", nativeMedia + "a?", nativeMedia + "a#", nativeMedia + "a?x", nativeMedia + "a#x", raw + "a",
	} {
		reject(e, target, nativeRef)
	}
	for _, ref := range []string{"", other, "https://jmcomic.invalid", nativeRef + "extra"} {
		reject(e, raw, ref)
	}
	reject(legacy, raw, nativeRef)
	reject(legacy, "https://JMComic.invalid.:443/v1/media/a", "")
	reject(e, other+"redirect", other)
	if data, _, err := e.DownloadBytes(t.Context(), raw, nativeRef); data != nil || !errors.Is(err, denied) {
		t.Fatalf("读取器拒绝后不应交付或回退：%v", err)
	}
	if data, _, err := e.DownloadBytes(t.Context(), other+"page", other); err != nil || !bytes.Equal(data, page) {
		t.Fatalf("普通来源下载受到影响：%v", err)
	}
	if reads != 1 || authorizations != 0 {
		t.Fatalf("混用了进程内读取和回环授权：%d / %d", reads, authorizations)
	}
	e.SetJMImageReader(nil)
	reject(e, loopback, nativeRef)
	if authorizations != 1 {
		t.Fatal("停用读取器后未恢复原回环授权")
	}
}

func TestJMNativeImageDelivery(t *testing.T) {
	const raw = nativeMedia + "p1-1.png"
	page := originalImages(t)["png"]
	dir := t.TempDir()
	dest := filepath.Join(dir, "page.png")
	synctest.Test(t, func(t *testing.T) {
		e := NewEngine(4)
		ctx := t.Context()
		for _, tc := range []struct {
			data []byte
			want error
		}{
			{page, nil}, {page[:len(page)-1], ErrBrokenImage}, {nil, io.ErrUnexpectedEOF},
			{make([]byte, maxImageBytes+1), errImageTooLarge},
		} {
			timeout := 25 * time.Second
			e.SetJMImageReader(func(ctx context.Context, got string) ([]byte, error) {
				deadline, ok := ctx.Deadline()
				if got != raw || !ok || time.Until(deadline) != timeout {
					t.Errorf("地址或传输时限不符：%q %v，期望 %v", got, time.Until(deadline), timeout)
				}
				return tc.data, nil
			})
			data, kind, err := e.DownloadBytes(ctx, raw, nativeRef)
			if !errors.Is(err, tc.want) || (err == nil && (kind != "image/png" || !bytes.Equal(data, page))) || (err != nil && data != nil) {
				t.Fatalf("阅读返回 %s %v，期望 %v", kind, err, tc.want)
			}
			timeout = 15 * time.Second
			r, kind, err := e.DownloadArchivePage(ctx, raw, nativeRef)
			if !errors.Is(err, tc.want) || (err != nil && r != nil) {
				t.Fatalf("归档返回 %s %v，期望 %v", kind, err, tc.want)
			}
			if err == nil {
				data, err = io.ReadAll(r)
				if closeErr := r.Close(); closeErr != nil || err != nil || kind != "image/png" || !bytes.Equal(data, page) {
					t.Fatalf("归档页与原图不符：%v / %v", err, closeErr)
				}
			}
			timeout = 18 * time.Second
			n, err := e.DownloadQueued(ctx, ctx, raw, nativeRef, dest)
			if !errors.Is(err, tc.want) || (err == nil && n != int64(len(page))) || (err != nil && n != 0) {
				t.Fatalf("落盘返回 %d %v，期望 %v", n, err, tc.want)
			}
			if saved, err := os.ReadFile(dest); err != nil || !bytes.Equal(saved, page) {
				t.Fatalf("原图未保存或被错误替换：%v", err)
			}
		}
	})
	if files, err := os.ReadDir(dir); err != nil || len(files) != 1 {
		t.Fatalf("落盘临时文件未清理：%v %v", files, err)
	}
}

func TestJMNativeImageQueueAndCancel(t *testing.T) {
	page := originalImages(t)["png"]
	dir := t.TempDir()
	dest := filepath.Join(dir, "page.png")
	synctest.Test(t, func(t *testing.T) {
		e := NewEngine(4)
		ctx := t.Context()
		for range 3 {
			release, err := e.limiter.Acquire(ctx, nativeMedia+"busy")
			if err != nil {
				t.Fatal(err)
			}
			defer release()
		}
		e.SetJMImageReader(func(_ context.Context, raw string) ([]byte, error) {
			if raw != nativeMedia+"visible" {
				t.Error("后台页绕过了虚拟主机的排队额度")
			}
			return page, nil
		})
		queue, pause := context.WithCancel(ctx)
		defer pause()
		done := make(chan error, 1)
		go func() {
			_, err := e.DownloadQueued(ctx, queue, nativeMedia+"waiting", nativeRef, dest)
			done <- err
		}()
		synctest.Wait()
		promote := make(chan struct{})
		close(promote)
		visible := WithReaderPriority(ctx, promote)
		if data, _, err := e.DownloadBytes(visible, nativeMedia+"visible", nativeRef); err != nil || !bytes.Equal(data, page) {
			t.Fatalf("交互阅读未使用保留额度：%v", err)
		}
		pause()
		if err := <-done; !errors.Is(err, context.Canceled) {
			t.Fatalf("暂停未撤回排队页：%v", err)
		}
		active, cancel := context.WithCancel(visible)
		defer cancel()
		e.SetJMImageReader(func(ctx context.Context, _ string) ([]byte, error) {
			cancel()
			if !errors.Is(ctx.Err(), context.Canceled) {
				t.Error("取消未传递给在途读取器")
			}
			return page, nil
		})
		if n, err := e.DownloadQueued(active, active, nativeMedia+"active", nativeRef, dest); n != 0 || !errors.Is(err, context.Canceled) {
			t.Fatalf("在途取消后仍接受迟到结果：%d %v", n, err)
		}
	})
	if files, err := os.ReadDir(dir); err != nil || len(files) != 0 {
		t.Fatalf("取消后残留文件：%v %v", files, err)
	}
}
