package api

import (
	"bytes"
	"encoding/json"
	"fmt"
	"image"
	"image/color"
	"image/png"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/HugoSmits86/nativewebp"
	"jovecomic/internal/cache"
	"jovecomic/internal/config"
	"jovecomic/internal/downloader"
	"jovecomic/internal/httpclient"
	"jovecomic/internal/jm"
	"jovecomic/internal/sources"
	"jovecomic/internal/store"
)

type jmRoundTrip func(*http.Request) (*http.Response, error)

func (f jmRoundTrip) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func TestJMNativeSingleProcess(t *testing.T) { testJMNativeDelivery(t, false) }

func TestJMNativeTruncatedRetry(t *testing.T) { testJMNativeDelivery(t, true) }

// 不开端口：HTTP 合成传输只模拟来源网站，所有本站入口经过真实站主校验、阅读与下载管线。
func testJMNativeDelivery(t *testing.T, retry bool) {
	account, dir := testAccount(t)
	engine := httpclient.NewEngine(2)
	s := &Server{account: account, cfg: config.NewManagerAt(dir), engine: engine, sources: sources.AllSources(engine), imgCache: cache.NewImageCache(0, 0), favs: store.NewFavoritesStore(dir)}
	if retry {
		// 不让首张图进入缓存，保证阅读、归档和队列落盘各自实际处理一份残片。
		s.imgCache = cache.NewImageCache(1, 0)
	}
	if len(s.sources) != 6 {
		t.Fatalf("原始来源数 %d", len(s.sources))
	}
	im := image.NewNRGBA(image.Rect(0, 0, 12, 20))
	for y := 0; y < 20; y++ {
		for x := 0; x < 12; x++ {
			im.SetNRGBA(x, y, color.NRGBA{R: uint8(y * 10), G: uint8(x), A: 255})
		}
	}
	var original bytes.Buffer
	if err := nativewebp.Encode(&original, im, nil); err != nil {
		t.Fatal(err)
	}
	var downloads, photos, albums atomic.Int32
	client, err := jm.NewNative(jm.NativeOptions{Media: true, Transport: jmRoundTrip(func(req *http.Request) (*http.Response, error) {
		w := httptest.NewRecorder()
		if req.URL.Scheme != "https" || req.Method != "GET" || req.Header.Get("Cookie") != "" || req.Header.Get("Authorization") != "" {
			t.Error("非公开请求")
		}
		switch req.URL.Path {
		case "/album/12/":
			albums.Add(1)
			fmt.Fprint(w, `<span class="number">编号：JM12</span><h1 id="book-name">合成作品</h1><span class="pagecount">页数:1</span><a href="/photo/12/">阅读</a>`)
		case "/photo/12/":
			photos.Add(1)
			fmt.Fprintf(w, `<meta property="og:url" content="https://example.invalid/photo/12/"><script>var series_id = 0;var scramble_id = 1;var page_arr = ["00001.webp"];</script><img data-original="https://%s/media/photos/12/00001.webp?v=44" id="album_photo_0" data-page="0">`, "cdn-msp.jmapiproxy1.cc")
		case "/media/photos/12/00001.webp":
			if req.URL.Host != "cdn-msp.jmapiproxy1.cc" || req.URL.RawQuery != "v=44" {
				t.Error("图片版本或主机不符")
			}
			data := original.Bytes()
			if downloads.Add(1)%2 == 1 && retry {
				data = data[:len(data)-1]
			}
			_, _ = w.Write(data)
		default:
			t.Errorf("未知回源：%s", req.URL.Path)
			w.WriteHeader(404)
		}
		return w.Result(), nil
	})})
	if err != nil {
		t.Fatal(err)
	}
	s.openPlatform(Options{JMNative: client})
	if len(s.sources) != 7 || s.findSource("JMComic") != client {
		t.Fatal("未注册独立第七源")
	}
	s.dl = downloader.NewManager(s.engine, 1, 2)
	h := s.Handler(false)
	requestOwner(t, h, "GET", "/api/jm/status", "", nil, 401)
	a, b := loginTestDevice(t, h), loginTestDevice(t, h)
	read := func(path string, dst any) {
		t.Helper()
		r := requestOwner(t, h, "GET", "/api/"+path, "", a, 200)
		if strings.Contains(r.Body.String(), "8765") || strings.Contains(r.Body.String(), "cdn-") || json.Unmarshal(r.Body.Bytes(), dst) != nil {
			t.Fatalf("响应包含外部地址或格式错误 %s", path)
		}
	}
	const raw = "https://jmcomic.invalid/album/12"
	var found struct{ Items []sources.MangaCard }
	read("jm/browse?kind=id&q=12", &found)
	if len(found.Items) != 1 || found.Items[0].URL != raw {
		t.Fatal(found)
	}
	var detail struct{ Chapters []sources.Chapter }
	read("manga?url="+url.QueryEscape(raw), &detail)
	if len(detail.Chapters) != 1 || detail.Chapters[0].URL != raw+"/chapter/12" {
		t.Fatal(detail)
	}
	var list struct {
		Images   []string
		Manifest string
	}
	read("chapter-images?url="+url.QueryEscape(detail.Chapters[0].URL), &list)
	if len(list.Images) != 1 || !strings.HasPrefix(list.Images[0], "https://jmcomic.invalid/v1/media/np-") || !strings.HasSuffix(list.Images[0], ".png") || len(list.Manifest) != 64 {
		t.Fatal(list)
	}
	picture := requestOwner(t, h, "GET", "/api/img-proxy?reader=1&source=JMComic&url="+url.QueryEscape(list.Images[0]), "", b, 200)
	img, err := png.Decode(bytes.NewReader(picture.Body.Bytes()))
	if err != nil {
		t.Fatal(err)
	}
	for y := 0; y < 20; y++ {
		for x := 0; x < 12; x++ {
			want := im.NRGBAAt(x, 18-2*(y/2)+y%2)
			if got := color.NRGBAModel.Convert(img.At(x, y)); got != want {
				t.Fatalf("像素 %d,%d 未正确复原: %v != %v", x, y, got, want)
			}
		}
	}
	body, _ := json.Marshal(map[string]any{"manga_url": raw, "title": "合成作品", "source": "JMComic", "chapters": detail.Chapters})
	zip := requestOwner(t, h, "POST", "/api/download/zip", string(body), a, 200)
	if pages := baselineZipFiles(t, zip.Body.Bytes()); len(pages) != 1 || !bytes.Equal(pages[0].data, picture.Body.Bytes()) {
		t.Fatal("阅读与 ZIP 字节不一致")
	}
	updates := s.dl.Subscribe()
	defer s.dl.Unsubscribe(updates)
	requestOwner(t, h, "POST", "/api/download", string(body), b, 200)
	timeout := time.After(5 * time.Second)
	for s.dl.Status().Done != 1 {
		select {
		case <-updates:
		case <-timeout:
			t.Fatal("未完成落盘")
		}
	}
	pages := baselineDiskFiles(t, s.cfg.Get().DownloadDir)
	if len(pages) != 1 || !strings.HasSuffix(pages[0].name, ".png") || !bytes.Equal(pages[0].data, picture.Body.Bytes()) {
		t.Fatal("阅读与落盘字节不一致")
	}
	want := int32(1)
	if retry {
		want = 6 // 三条冷路径分别尝试一次残片、一次完整图。
	}
	if downloads.Load() != want || photos.Load() != 1 || albums.Load() != 1 {
		t.Fatalf("首图/清单/详情总回源次数 %d/%d/%d", downloads.Load(), photos.Load(), albums.Load())
	}
}
