package downloader

import (
	"archive/zip"
	"bytes"
	"context"
	"errors"
	"fmt"
	"image"
	"image/png"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"jovecomic/internal/httpclient"
)

type zipTestSource func(context.Context, string) ([]string, error)

func (zipTestSource) Name() string    { return "fixture" }
func (zipTestSource) BaseURL() string { return "http://127.0.0.1" }
func (s zipTestSource) GetChapterImages(ctx context.Context, raw string) ([]string, error) {
	return s(ctx, raw)
}

type zipTestWriter func([]byte) (int, error)

func (w zipTestWriter) Write(p []byte) (int, error) { return w(p) }

func zipTestPNG(t *testing.T, seed byte) []byte {
	t.Helper()
	img := image.NewGray(image.Rect(0, 0, 16, 16))
	for i := range img.Pix {
		img.Pix[i] = seed + byte(i)
	}
	var data bytes.Buffer
	if err := png.Encode(&data, img); err != nil {
		t.Fatal(err)
	}
	return data.Bytes()
}

func TestStreamZipOverlapAndOrder(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	lastStarted, firstWritten, secondServed := make(chan struct{}), make(chan struct{}), make(chan struct{})
	images := [][]byte{zipTestPNG(t, 1), zipTestPNG(t, 2), zipTestPNG(t, 3), zipTestPNG(t, 4)}
	mux := http.NewServeMux()
	for i, data := range images {
		mux.HandleFunc(fmt.Sprintf("/%d", i), func(w http.ResponseWriter, r *http.Request) {
			// 首页故意等到末章开始解析、第二章图片返回，确保实际跨章并行。
			if i == 0 {
				for _, ready := range []chan struct{}{lastStarted, secondServed} {
					select {
					case <-ready:
					case <-r.Context().Done():
						return
					}
				}
			}
			_, _ = w.Write(data)
			if i == 2 {
				close(secondServed)
			}
		})
	}
	host := httptest.NewServer(mux)
	t.Cleanup(host.Close)
	src := zipTestSource(func(ctx context.Context, ch string) ([]string, error) {
		switch ch {
		case "one":
			return []string{host.URL + "/0", host.URL + "/1"}, nil
		case "two":
			return []string{host.URL + "/2"}, nil
		default:
			close(lastStarted)
			// 末章等首章实际写出，不依靠耗时差推断先后关系。
			select {
			case <-firstWritten:
				return []string{host.URL + "/3"}, nil
			case <-ctx.Done():
				return nil, ctx.Err()
			}
		}
	})
	var buf bytes.Buffer
	writer := zipTestWriter(func(p []byte) (int, error) {
		if buf.Len() == 0 {
			close(firstWritten)
		}
		return buf.Write(p)
	})
	chapters := []ChapterInput{{"c1", "one"}, {"c2 RAW", "two"}, {"c3", "three"}}
	if err := StreamZip(ctx, writer, httpclient.NewEngine(8), "a/b", src, chapters); err != nil {
		t.Fatal(err)
	}
	archive, err := zip.NewReader(bytes.NewReader(buf.Bytes()), int64(buf.Len()))
	if err != nil || len(archive.File) != len(images) {
		t.Fatalf("归档损坏或页数错误：%v", err)
	}
	names := []string{"a_b/第01话/001.png", "a_b/第01话/002.png", "a_b/第02话_raw/001.png", "a_b/第03话/001.png"}
	for i, f := range archive.File {
		if f.Method != zip.Store || f.Name != names[i] {
			t.Fatalf("条目 %d 的顺序、路径或压缩方式错误：%s", i, f.Name)
		}
		r, err := f.Open()
		if err != nil {
			t.Fatal(err)
		}
		got, err := io.ReadAll(r)
		if r.Close() != nil || err != nil || !bytes.Equal(got, images[i]) {
			t.Fatalf("条目 %d 的内容或 CRC 不符", i)
		}
	}
}

func TestStreamZipBoundedWindowAndCancel(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	data := zipTestPNG(t, 1)
	started := make(chan struct{}, zipPageWindow+1)
	host := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		select {
		case started <- struct{}{}:
		case <-r.Context().Done():
			return
		}
		if r.URL.Path == "/0" {
			<-r.Context().Done()
			return
		}
		_, _ = w.Write(data)
	}))
	t.Cleanup(host.Close)
	images := make([]string, 10*zipPageWindow)
	for i := range images {
		images[i] = fmt.Sprintf("%s/%d", host.URL, i)
	}
	parsed := make(chan struct{}, 2*zipChapterWindow)
	src := zipTestSource(func(context.Context, string) ([]string, error) {
		parsed <- struct{}{}
		return images, nil
	})
	chapters := make([]ChapterInput, cap(parsed))
	for i := range chapters {
		chapters[i] = ChapterInput{Title: fmt.Sprint(i), URL: fmt.Sprint(i)}
	}
	done := make(chan error, 1)
	go func() {
		done <- StreamZip(ctx, io.Discard, httpclient.NewEngine(2*zipPageWindow), "sample", src, chapters)
	}()
	for _, window := range []struct {
		ch chan struct{}
		n  int
	}{{parsed, zipChapterWindow}, {started, zipPageWindow}} {
		for range window.n {
			select {
			case <-window.ch:
			case <-ctx.Done():
				t.Fatal("未启动预期数量的并行工作")
			}
		}
	}
	// 首页阻塞但其他页已可完成，检查的是占位窗口而非仅在途的 HTTP 数。
	select {
	case <-parsed:
		t.Error("解析超出章节窗口")
	case <-started:
		t.Error("下载超出图片窗口")
	case <-time.After(50 * time.Millisecond):
	}
	cancel()
	select {
	case err := <-done:
		if !errors.Is(err, context.Canceled) {
			t.Fatalf("取消未传播：%v", err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("取消后仍在等待图片或窗口")
	}
}

func TestStreamZipMissingPageStopsEarlierWork(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	firstStarted, secondStarted, secondStopped := make(chan struct{}), make(chan struct{}), make(chan struct{})
	var missing atomic.Int32
	host := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/slow" {
			close(firstStarted)
			<-r.Context().Done()
			return
		}
		for _, ready := range []chan struct{}{firstStarted, secondStarted} {
			select {
			case <-ready:
			case <-r.Context().Done():
				return
			}
		}
		missing.Add(1)
		w.WriteHeader(http.StatusNotFound)
	}))
	t.Cleanup(host.Close)
	src := zipTestSource(func(ctx context.Context, ch string) ([]string, error) {
		if ch == "one" {
			return []string{host.URL + "/slow", host.URL + "/missing"}, nil
		}
		close(secondStarted)
		defer close(secondStopped)
		<-ctx.Done()
		return nil, ctx.Err()
	})
	err := StreamZip(ctx, io.Discard, httpclient.NewEngine(4), "sample", src, []ChapterInput{{"1", "one"}, {"2", "two"}})
	var sourceErr *ZIPSourceError
	if !errors.As(err, &sourceErr) || !strings.Contains(err.Error(), "第 1 章第 2 页") || ctx.Err() != nil || missing.Load() != 1 {
		t.Fatalf("缺页未及时终止或被重复请求：%v，次数 %d", err, missing.Load())
	}
	select {
	case <-secondStopped:
	default:
		t.Error("返回时仍有章节解析工作未退出")
	}
}

func TestStreamZipErrors(t *testing.T) {
	data := zipTestPNG(t, 1)
	host := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write(data) }))
	t.Cleanup(host.Close)
	engine := httpclient.NewEngine(4)
	chapter := []ChapterInput{{"1", "one"}}
	failure := errors.New("模拟失败，含不可公开的请求地址")
	for _, tc := range []struct {
		name   string
		images []string
		err    error
	}{
		{"解析失败", nil, failure},
		{"空章", nil, nil},
		{"空页地址", []string{""}, nil},
	} {
		t.Run(tc.name, func(t *testing.T) {
			src := zipTestSource(func(context.Context, string) ([]string, error) { return tc.images, tc.err })
			err := StreamZip(t.Context(), io.Discard, engine, "sample", src, chapter)
			var sourceErr *ZIPSourceError
			if !errors.As(err, &sourceErr) || (tc.err != nil && !errors.Is(err, tc.err)) || strings.Contains(err.Error(), failure.Error()) {
				t.Fatalf("未正确传播来源错误：%v", err)
			}
		})
	}
	src := zipTestSource(func(context.Context, string) ([]string, error) { return []string{host.URL}, nil })
	if StreamZip(t.Context(), io.Discard, engine, "sample", src, nil) == nil {
		t.Fatal("空清单不能成功")
	}
	for _, stage := range []string{"写入", "关闭"} {
		t.Run(stage, func(t *testing.T) {
			w := zipTestWriter(func(p []byte) (int, error) {
				// 中央目录仅由 zip.Writer.Close 写出。
				if stage == "写入" || bytes.Contains(p, []byte("PK\x01\x02")) {
					return 0, failure
				}
				return len(p), nil
			})
			if err := StreamZip(t.Context(), w, engine, "sample", src, chapter); !errors.Is(err, failure) {
				t.Fatalf("未返回%s错误：%v", stage, err)
			}
		})
	}
}
