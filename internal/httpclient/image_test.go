package httpclient

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"fmt"
	"hash/crc32"
	"image"
	"image/color"
	"image/gif"
	"image/jpeg"
	"image/png"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func originalImages(t *testing.T) map[string][]byte {
	t.Helper()
	var jpg, p, g, longPNG, longJPEG, longGIF bytes.Buffer
	img := image.NewGray(image.Rect(0, 0, 16, 16))
	thumb := image.NewPaletted(image.Rect(0, 0, 1, 1), color.Palette{color.Black, color.White})
	long := image.NewPaletted(image.Rect(0, 0, 64, 5000), thumb.Palette)
	if jpeg.Encode(&jpg, img, nil) != nil || png.Encode(&p, img) != nil || gif.Encode(&g, thumb, nil) != nil ||
		png.Encode(&longPNG, long) != nil || jpeg.Encode(&longJPEG, long, nil) != nil || gif.Encode(&longGIF, long, nil) != nil {
		t.Fatal("生成测试图失败")
	}
	// 本地编码的 2×2 纯蓝原图，测试时无须外部编解码器。
	decode := func(s string) []byte {
		data, err := base64.StdEncoding.DecodeString(s)
		if err != nil {
			t.Fatal(err)
		}
		return data
	}
	return map[string][]byte{
		"jpeg": jpg.Bytes(), "png": p.Bytes(), "gif": g.Bytes(),
		"png/long": longPNG.Bytes(), "jpeg/long": longJPEG.Bytes(), "gif/long": longGIF.Bytes(),
		"webp/lossless": decode("UklGRhwAAABXRUJQVlA4TA8AAAAvAUAAAAcQ0f/+ByKi/wEA"),
		"webp/lossy":    decode("UklGRjgAAABXRUJQVlA4ICwAAACQAQCdASoCAAIAAgA0JaACdLoAA5gA/vmTb/+QH/+QH/+QH/8gP+IXeyAwAA=="),
		"avif":          decode("AAAAIGZ0eXBhdmlmAAAAAGF2aWZtaWYxbWlhZk1BMUIAAAD5bWV0YQAAAAAAAAAvaGRscgAAAAAAAAAAcGljdAAAAAAAAAAAAAAAAFBpY3R1cmVIYW5kbGVyAAAAAA5waXRtAAAAAAABAAAAHmlsb2MAAAAARAAAAQABAAAAAQAAASEAAAAbAAAAKGlpbmYAAAAAAAEAAAAaaW5mZQIAAAAAAQAAYXYwMUNvbG9yAAAAAGppcHJwAAAAS2lwY28AAAAUaXNwZQAAAAAAAAACAAAAAgAAABBwaXhpAAAAAAMICAgAAAAMYXYxQ4EADAAAAAATY29scm5jbHgAAgACAAIAAAAAF2lwbWEAAAAAAAAAAQABBAECgwQAAAAjbWRhdAoFGAA2wCAyEhgAAABQAAAAALATUT8UTny0YA=="),
	}
}

func TestOriginalImages(t *testing.T) {
	engine := NewEngine(4)
	for name, imageData := range originalImages(t) {
		t.Run(name, func(t *testing.T) {
			host := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				w.Header().Set("Content-Type", "application/octet-stream")
				w.Write(imageData)
			}))
			defer host.Close()
			data, ct, err := engine.DownloadBytes(t.Context(), host.URL, "")
			format, _, _ := strings.Cut(name, "/")
			if err != nil || ct != "image/"+format || !bytes.Equal(data, imageData) {
				t.Fatalf("原始字节或格式错误: %s %v", ct, err)
			}
			dest := filepath.Join(t.TempDir(), "page.jpg")
			n, err := engine.DownloadToFile(t.Context(), host.URL, "", dest)
			if err != nil || n != int64(len(data)) {
				t.Fatalf("落盘: %d %v", n, err)
			}
			if got, err := os.ReadFile(dest); err != nil || !bytes.Equal(got, data) {
				t.Fatal("落盘字节与原图不一致")
			}
			if ok, err := ReusableImage(dest); !ok || err != nil {
				t.Fatalf("无法复用有效旧图: %v", err)
			}
			for _, cut := range []int{len(data) - 1, len(data) / 2} {
				if err := os.Truncate(dest, int64(cut)); err != nil {
					t.Fatal(err)
				}
				if ok, err := ReusableImage(dest); ok || err != nil {
					t.Fatalf("误判残片: %d 字节, %v", cut, err)
				}
			}
		})
	}
}

func TestImageRejectsContainerShells(t *testing.T) {
	// 声明 1024×1024 的 GIF 头和终止符，中间没有任何图像帧。
	emptyGIF := []byte("GIF89a\x00\x04\x00\x04\x00\x00\x00;")
	if _, err := validateImage(bytes.NewReader(emptyGIF), int64(len(emptyGIF))); err == nil {
		t.Fatal("无帧大图被当作有效图片")
	}
	pages := originalImages(t)
	long := pages["png/long"]
	empty := append(bytes.Clone(long[:33]), long[len(long)-12:]...)
	badCRC := bytes.Clone(long)
	badCRC[len(badCRC)-13] ^= 1
	for _, data := range [][]byte{
		empty, badCRC,
		bytes.ReplaceAll(pages["avif"], []byte("avif"), []byte("mif1")),
		bytes.ReplaceAll(pages["avif"], []byte("mdat"), []byte("free")),
		bytes.ReplaceAll(pages["webp/lossless"], []byte("VP8L"), []byte("JUNK")),
		bytes.ReplaceAll(pages["webp/lossy"], []byte("\x9d\x01\x2a"), []byte("bad")),
		append([]byte{0xff, 0xd8}, append(make([]byte, 64), 0xff, 0xd9)...),
	} {
		if ct, err := validateImage(bytes.NewReader(data), int64(len(data))); err == nil {
			t.Fatalf("无效内容被判为 %s", ct)
		}
	}
}

func TestRejectedImagePreservesFiles(t *testing.T) {
	page := originalImages(t)["png"]
	host := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "image/png")
		switch r.URL.Path {
		case "/partial":
			w.WriteHeader(http.StatusPartialContent)
		case "/range":
			w.Header().Set("Content-Range", "bytes 0-9/100")
		case "/html":
			w.Header().Set("Content-Type", "Text/HTML; charset=utf-8")
		case "/spoof":
			fmt.Fprint(w, "<html>"+strings.Repeat("not an image", 10)+"</html>")
			return
		case "/unknown":
			w.Write(make([]byte, 256))
			return
		case "/oversized":
			w.Header().Set("Content-Length", strconv.Itoa(maxImageBytes+1))
		case "/short":
			w.Header().Set("Content-Length", strconv.Itoa(len(page)+1))
		case "/truncated":
			w.Write(page[:len(page)-1])
			return
		}
		w.Write(page)
	}))
	t.Cleanup(host.Close)
	engine := NewEngine(4)
	for _, test := range []string{"partial", "range", "html", "spoof", "unknown", "oversized", "short", "truncated"} {
		t.Run(test, func(t *testing.T) {
			t.Parallel()
			raw := host.URL + "/" + test
			dir := t.TempDir()
			dest := filepath.Join(dir, "page.png")
			for _, path := range []string{dest, dest + ".tmp"} {
				if err := os.WriteFile(path, page, 0o600); err != nil {
					t.Fatal(err)
				}
			}
			if data, ct, err := engine.DownloadBytes(t.Context(), raw, ""); err == nil || data != nil || ct != "" {
				t.Fatalf("字节下载误报成功: %d %q %v", len(data), ct, err)
			}
			if n, err := engine.DownloadToFile(t.Context(), raw, "", dest); err == nil || n != 0 {
				t.Fatalf("文件下载误报成功: %d %v", n, err)
			}
			for _, path := range []string{dest, dest + ".tmp"} {
				if got, err := os.ReadFile(path); err != nil || !bytes.Equal(got, page) {
					t.Errorf("已有文件被误改: %v", err)
				}
			}
			if names, err := os.ReadDir(dir); err != nil || len(names) != 2 {
				t.Fatalf("临时文件未清理: %v %v", names, err)
			}
		})
	}
}

func TestChunkedImageLimit(t *testing.T) {
	// 填入有正确 CRC 的 PNG 附加块，使前 32 MiB 恰好构成合法原图。
	// 超限样本不能依赖格式检查拦住，必须实际探测多出的一个字节。
	page := originalImages(t)["png"]
	host := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "image/png")
		w.(http.Flusher).Flush()
		w.Write(page[:len(page)-12])
		size := maxImageBytes - len(page) - 12
		binary.Write(w, binary.BigEndian, uint32(size))
		digest := crc32.NewIEEE()
		chunk := io.MultiWriter(w, digest)
		chunk.Write([]byte("teSt"))
		buf := make([]byte, 32<<10)
		for size > 0 {
			n := min(size, len(buf))
			chunk.Write(buf[:n])
			size -= n
		}
		binary.Write(w, binary.BigEndian, digest.Sum32())
		w.Write(page[len(page)-12:])
		if r.URL.Path == "/over" {
			w.Write([]byte{1})
		}
	}))
	defer host.Close()
	engine := NewEngine(4)
	dest := filepath.Join(t.TempDir(), "page.png")
	if n, err := engine.DownloadToFile(t.Context(), host.URL, "", dest); err != nil || n != maxImageBytes {
		t.Fatalf("上限内的原图: %d %v", n, err)
	}
	if n, err := engine.DownloadToFile(t.Context(), host.URL+"/over", "", dest); n != 0 || !errors.Is(err, errImageTooLarge) {
		t.Fatalf("超限落盘: %d %v", n, err)
	}
	if data, _, err := engine.DownloadBytes(t.Context(), host.URL+"/over", ""); data != nil || !errors.Is(err, errImageTooLarge) {
		t.Fatalf("超限字节: %d %v", len(data), err)
	}
	if ok, err := ReusableImage(dest); !ok || err != nil {
		t.Fatalf("上限内的旧图未保留: %v", err)
	}
}

func TestDownloadBytesRetry(t *testing.T) {
	page := originalImages(t)["png"]
	var attempts atomic.Int32
	host := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch attempts.Add(1) {
		case 1:
			w.WriteHeader(http.StatusServiceUnavailable)
		case 2:
			w.Write(page[:len(page)-1])
		default:
			w.Write(page)
		}
	}))
	defer host.Close()
	data, _, err := NewEngine(4).DownloadBytes(t.Context(), host.URL, "")
	if err != nil || attempts.Load() != 3 || !bytes.Equal(data, page) {
		t.Fatalf("503/残片重试: %d %v", attempts.Load(), err)
	}
}

func TestDownloadBytesRetryLimit(t *testing.T) {
	t.Parallel()
	var attempts atomic.Int32
	host := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		attempts.Add(1)
		w.WriteHeader(http.StatusTooManyRequests)
	}))
	defer host.Close()
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	if data, _, err := NewEngine(4).DownloadBytes(ctx, host.URL, ""); data != nil || err == nil || attempts.Load() != 3 || ctx.Err() != nil {
		t.Fatalf("失败重试未按三次封顶: %d %v", attempts.Load(), err)
	}
}

type closeFailureBody struct{ io.Reader }

func (closeFailureBody) Close() error { return errors.New("关闭失败") }

type closeFailureTransport struct{ page []byte }

func (s closeFailureTransport) RoundTrip(*http.Request) (*http.Response, error) {
	return &http.Response{StatusCode: http.StatusOK, ContentLength: int64(len(s.page)), Body: closeFailureBody{bytes.NewReader(s.page)}}, nil
}

func TestImageCloseFailure(t *testing.T) {
	engine := NewEngine(4)
	engine.imageClient.Transport = closeFailureTransport{originalImages(t)["png"]}
	dir := t.TempDir()
	n, err := engine.DownloadToFile(t.Context(), "http://127.0.0.1/page", "", filepath.Join(dir, "page.png"))
	if err == nil || n != 0 || !strings.Contains(err.Error(), "关闭失败") {
		t.Fatalf("关闭失败未透传: %d %v", n, err)
	}
	if files, err := os.ReadDir(dir); err != nil || len(files) != 0 {
		t.Fatalf("关闭失败后残留文件: %v %v", files, err)
	}
}

func TestFailedRenameLeavesOnlyExistingFiles(t *testing.T) {
	page := originalImages(t)["png"]
	host := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { w.Write(page) }))
	defer host.Close()
	dir := t.TempDir()
	dest := filepath.Join(dir, "existing")
	if err := os.Mkdir(dest, 0o700); err != nil {
		t.Fatal(err)
	}
	if n, err := NewEngine(4).DownloadToFile(t.Context(), host.URL, "", dest); err == nil || n != 0 {
		t.Fatalf("重命名失败却宣告成功: %d %v", n, err)
	}
	if entries, err := os.ReadDir(dir); err != nil || len(entries) != 1 || !entries[0].IsDir() || entries[0].Name() != "existing" {
		t.Fatalf("临时文件或已有目录处理有误: %v %v", entries, err)
	}
}

func TestDownloadToFileCancel(t *testing.T) {
	started := make(chan struct{})
	host := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Write(make([]byte, 1024))
		w.(http.Flusher).Flush()
		close(started)
		<-r.Context().Done()
	}))
	defer host.Close()
	dir := t.TempDir()
	ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
	defer cancel()
	done := make(chan error, 1)
	go func() {
		_, err := NewEngine(4).DownloadToFile(ctx, host.URL, "", filepath.Join(dir, "page.png"))
		done <- err
	}()
	select {
	case <-started:
		cancel()
	case <-ctx.Done():
		t.Fatal("没有等到在途请求")
	}
	if err := <-done; !errors.Is(err, context.Canceled) {
		t.Fatal(err)
	}
	if files, err := os.ReadDir(dir); err != nil || len(files) != 0 {
		t.Fatalf("取消后残留文件: %v %v", files, err)
	}
}
