package jm

import (
	"bytes"
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"image"
	"image/color"
	"image/png"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"jovecomic/internal/httpclient"
)

const sampleAlbum = `<span class="number">编号：JM12</span><h1 id="book-name">书 &amp; 画</h1><span data-type="tags"><a>标签</a></span><span data-type="author"><a>作者</a></span><span class="pagecount">页数:2</span><div data-album="91">第2话 终</div><div data-album="90">第1话 初</div>`
const samplePhoto = `<meta property="og:url" content="https://example.invalid/photo/91/chapter"><script>var series_id = 12; var page_arr = ["001.webp", "002.gif"]; var scramble_id = 50;</script><img data-original="https://cdn-msp.jmapiproxy1.cc/media/photos/91/001.webp?v=123" id="album_photo_0" data-page="0">`

func fixtureNative(t *testing.T, media bool, serve http.HandlerFunc) *Client {
	t.Helper()
	c, err := NewNative(NativeOptions{Media: media, Transport: accountTransport(func(req *http.Request) (*http.Response, error) {
		if req.Header.Get("Cookie") != "" || req.Header.Get("Authorization") != "" || req.URL.Scheme != "https" || (req.URL.Host != "18comic.vip" && req.URL.Host != "cdn-msp.jmapiproxy1.cc") {
			t.Error("公开请求泄露身份或目标不正确")
			return nil, ErrInvalid
		}
		if req.Body != nil {
			defer req.Body.Close()
		}
		w := httptest.NewRecorder()
		serve(w, req)
		return w.Result(), nil
	})})
	if err != nil {
		t.Fatal(err)
	}
	return c
}

func TestNativePublicFlow(t *testing.T) {
	ctx := t.Context()
	var details, search, photos atomic.Int32
	c := fixtureNative(t, true, func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/search/photos":
			search.Add(1)
			switch r.URL.Query().Get("search_query") {
			case "0012":
				http.Redirect(w, r, "/album/12/title", 302)
			case "blank":
				fmt.Fprint(w, `<div class="list-col"><a href="/album/12/"></a></div>`)
			case "wrong":
				http.Redirect(w, r, "https://example.invalid/album/12/", 302)
			case "13":
				http.Redirect(w, r, "/album/12/", 302)
			default:
				t.Error("搜索参数丢失")
			}
		case "/album/12/":
			details.Add(1)
			fmt.Fprintf(w, `<script>const html = base64DecodeUtf8("%s")</script>`, base64.StdEncoding.EncodeToString([]byte(sampleAlbum)))
		case "/photo/91/":
			photos.Add(1)
			fmt.Fprint(w, samplePhoto)
		case "/ajax/album_pagination":
			http.Error(w, "invalid", 502)
		default:
			t.Errorf("意外回源 %s", r.URL.Path)
			w.WriteHeader(404)
		}
	})
	for _, q := range []string{"0012", "blank"} {
		cards, err := c.Search(ctx, q)
		if err != nil || len(cards) != 1 || cards[0].URL != albums+"12" || cards[0].Title != "书 & 画" || cards[0].Genres != "标签" || cards[0].Cover != origin+"/v1/media/nc-12.jpg" {
			t.Fatalf("精确跳转或补题失败 %+v: %v", cards, err)
		}
	}
	if search.Load() != 2 {
		t.Fatal("数字关键词被错误地当成精确编号")
	}
	for _, q := range []string{"13", "wrong"} {
		if _, err := c.Search(ctx, q); err != ErrUnavailable {
			t.Fatal("错误重定向", err)
		}
	}
	if cards, err := c.Browse(ctx, "weekly", "", "", 2); err != nil || len(cards) != 0 {
		t.Fatal(cards, err)
	}
	if cards, err := c.Browse(ctx, "id", "012", "", 1); err != nil || len(cards) != 1 || cards[0].URL != albums+"12" {
		t.Fatal(cards, err)
	}
	a, err := c.Album(ctx, "12")
	if err != nil || !a.CommentsUnavailable || len(a.Comments) != 0 || len(a.Authors) != 1 || a.Favorited != nil {
		t.Fatal(a, err)
	}
	chapters, err := c.GetChapters(ctx, albums+"12", "12")
	if err != nil || len(chapters) != 2 || chapters[1].URL != albums+"12/chapter/91" || chapters[0].Title != "第1话 初" || chapters[1].Title != "第2话 终" {
		t.Fatal(chapters, err)
	}
	if _, err = c.GetChapterImages(ctx, albums+"12/chapter/99"); err != ErrRejected {
		t.Fatal("未拒绝无关章节", err)
	}
	pages, err := c.GetChapterImages(ctx, chapters[1].URL)
	if err != nil || len(pages) != 2 || !strings.HasSuffix(pages[0], ".png") || !strings.HasSuffix(pages[1], ".gif") || strings.Contains(strings.Join(pages, ""), "cdn-") {
		t.Fatal(pages, err)
	}
	for _, bad := range []string{pages[0] + "?", strings.Replace(pages[0], ".png", ".webp", 1), strings.Replace(pages[0], "-1-", "-2-", 1), "https://cdn.example/test.png"} {
		if _, err := c.ReadMedia(ctx, bad); err == nil {
			t.Fatal("未拒绝篡改键")
		}
	}
	if details.Load() != 1 || photos.Load() != 1 {
		t.Fatalf("未复用详情和清单: %d %d", details.Load(), photos.Load())
	}
}

func TestNativeCatalogOnlyAndCancellations(t *testing.T) {
	ctx := t.Context()
	var calls atomic.Int32
	c := fixtureNative(t, false, func(w http.ResponseWriter, r *http.Request) { calls.Add(1); fmt.Fprint(w, sampleAlbum) })
	var wg sync.WaitGroup
	for range 8 {
		wg.Go(func() {
			info, err := c.GetMangaInfo(ctx, albums+"12")
			if err != nil || info.Cover != "" || !info.MediaDisabled {
				t.Error(info, err)
			}
		})
	}
	wg.Wait()
	if _, err := c.GetChapterImages(ctx, albums+"12/chapter/91"); err != ErrUnsupported || calls.Load() != 1 {
		t.Fatal(calls.Load(), err)
	}
	started, done := make(chan struct{}), make(chan struct{})
	c = fixtureNative(t, true, func(w http.ResponseWriter, r *http.Request) { close(started); <-r.Context().Done(); close(done) })
	child, cancel := context.WithCancel(ctx)
	defer cancel()
	result := make(chan error, 1)
	go func() { _, err := c.Search(child, "stop"); result <- err }()
	select {
	case <-started:
		cancel()
	case <-time.After(2 * time.Second):
		t.Fatal("未请求")
	}
	if !errors.Is(<-result, context.Canceled) {
		t.Fatal("未向调用方报告取消")
	}
	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("末位读者取消未停止回源")
	}
}

func TestNativeManifestValidation(t *testing.T) {
	count := 2
	parse := func(s string) ([]string, error) {
		c := fixtureNative(t, true, func(w http.ResponseWriter, r *http.Request) {
			switch r.URL.Path {
			case "/album/12/":
				fmt.Fprintf(w, `<span class="number">JM12</span><h1 id="book-name">作品</h1><span class="pagecount">%d</span><div data-album="91">第1话</div>`, count)
			case "/photo/91/":
				fmt.Fprint(w, s)
			default:
				t.Error("清单不应访问图片", r.URL.Path)
			}
		})
		return c.GetChapterImages(t.Context(), albums+"12/chapter/91")
	}
	for _, bad := range []string{
		strings.Replace(samplePhoto, "series_id = 12", "series_id = 0", 1), strings.Replace(samplePhoto, "series_id = 12", "series_id = 19", 1),
		strings.Replace(samplePhoto, "/91/chapter", "/92/chapter", 1), strings.Replace(samplePhoto, "scramble_id", "missing", 1),
		strings.Replace(samplePhoto, "002.gif", "001.webp", 1), strings.Replace(samplePhoto, "002.gif", "../002.png", 1),
		strings.Replace(samplePhoto, "cdn-msp.jmapiproxy1.cc", "other.invalid", 1), strings.Replace(samplePhoto, "v=123", "other=1", 1),
		strings.Replace(samplePhoto, "/photos/91/", "/photos/92/", 1), samplePhoto + `<section data-price="8"></section>`,
	} {
		if _, err := parse(bad); err == nil {
			t.Errorf("错误清单被接受 %s", bad)
		}
	}
	old, err := parse(samplePhoto)
	if err != nil {
		t.Fatal(err)
	}
	fresh, err := parse(strings.Replace(samplePhoto, "v=123", "v=124", 1))
	const oldPrefix = origin + "/v1/media/np-12-91-"
	const digest = "0216d13b7fee0f1a6692949edc37d05d"
	if len(old) != 2 || old[0] != oldPrefix+"1-"+digest+".png" || old[1] != oldPrefix+"2-"+digest+".gif" {
		t.Fatal("旧版清单标识发生漂移", old)
	}
	if err != nil || len(fresh) != 2 || old[1] == fresh[1] {
		t.Fatal("版本变化未换键", err)
	}
	raw := strings.Replace(samplePhoto, "?v=123", "", 1)
	noVersion, err := parse(raw)
	if err != nil || len(noVersion) != 2 {
		t.Fatal(noVersion, err)
	}
	if next, err := parse(raw); err != nil || len(next) != 2 || next[0] != noVersion[0] {
		t.Fatal("重建清单引入动态版本", err)
	}
	count = 3
	if _, err := parse(samplePhoto); err == nil {
		t.Fatal("页数不符")
	}
}

func TestNativeRenderOrderAndIntegrity(t *testing.T) {
	// 23 行切 10 段，源排列为 9 个双行块和一个 5 行块，逐像素检查余数归属。
	im := image.NewNRGBA(image.Rect(0, 0, 2, 23))
	for y := 0; y < 23; y++ {
		im.SetNRGBA(0, y, color.NRGBA{R: uint8(y), A: 255})
	}
	var buf bytes.Buffer
	if err := png.Encode(&buf, im); err != nil {
		t.Fatal(err)
	}
	read := func(raw []byte, original bool) ([]byte, error) {
		c := fixtureNative(t, true, func(w http.ResponseWriter, r *http.Request) {
			switch r.URL.Path {
			case "/album/12/":
				fmt.Fprint(w, sampleAlbum)
			case "/photo/91/":
				photo := strings.ReplaceAll(samplePhoto, "001.webp", "001.png")
				if original {
					photo = strings.Replace(photo, "scramble_id = 50", "scramble_id = 100", 1)
				}
				fmt.Fprint(w, photo)
			case "/media/photos/91/001.png":
				_, _ = w.Write(raw)
			default:
				t.Error("意外图片路径", r.URL.Path)
			}
		})
		pages, err := c.GetChapterImages(t.Context(), albums+"12/chapter/91")
		if err != nil || len(pages) != 2 {
			t.Fatal(pages, err)
		}
		return c.ReadMedia(t.Context(), pages[0])
	}
	data, err := read(buf.Bytes(), false)
	if err != nil {
		t.Fatal(err)
	}
	decoded, err := png.Decode(bytes.NewReader(data))
	if err != nil {
		t.Fatal(err)
	}
	for y, want := range []int{18, 19, 20, 21, 22, 16, 17, 14, 15, 12, 13, 10, 11, 8, 9, 6, 7, 4, 5, 2, 3, 0, 1} {
		r, _, _, _ := decoded.At(0, y).RGBA()
		if int(r>>8) != want {
			t.Errorf("输出第 %d 行：%d != %d", y, r>>8, want)
		}
	}
	if _, err := read(buf.Bytes()[:buf.Len()-1], false); !httpclient.RetryableImageError(err) {
		t.Fatal("残片应交给引擎重取，不能重新编码", err)
	}
	if _, err := read([]byte("<html>不可用</html>"), false); err != ErrUnavailable || httpclient.RetryableImageError(err) {
		t.Fatal("普通不可用响应不得自动重试", err)
	}
	data, err = read(buf.Bytes(), true)
	if err != nil || !bytes.Equal(data, buf.Bytes()) {
		t.Fatal("普通图被重编码", err)
	}
}
