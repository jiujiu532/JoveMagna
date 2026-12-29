package jmgo

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"image/png"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

const mediaPhoto = `<meta property="og:url" content="https://example.invalid/photo/91/chapter">
<script>var series_id = 12; var page_arr = ["001.webp", "002.gif"]; var scramble_id = 50;</script>
<img data-original="https://cdn-msp.jmapiproxy1.cc/media/photos/91/001.webp?v=123" id="album_photo_0" data-page="0">`

type mediaTransport func(http.ResponseWriter, *http.Request)

func (f mediaTransport) RoundTrip(r *http.Request) (*http.Response, error) {
	w := httptest.NewRecorder()
	f(w, r)
	return w.Result(), nil
}

func mediaClient(t *testing.T, enabled bool, serve mediaTransport) *Client {
	t.Helper()
	c, err := NewClient(Options{Media: enabled, Transport: mediaTransport(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != "GET" || r.URL.Scheme != "https" || r.Header.Get("Cookie") != "" || r.Header.Get("Authorization") != "" {
			t.Error("非公开读取")
		}
		if strings.HasPrefix(r.URL.Path, "/media/") && r.Referer() != webOrigin+"/" {
			t.Error("图片来源页不正确")
		}
		if serve == nil {
			t.Error("无效请求不应访问传输层")
			w.WriteHeader(500)
			return
		}
		serve(w, r)
	})})
	if err != nil {
		t.Fatal(err)
	}
	return c
}

func mediaAlbum(c *Client) Album {
	a := Album{ID: "12", Episodes: []Episode{{PhotoID: "90"}, {PhotoID: "91"}}, PageCount: 3}
	a.source = &albumRef{client: c, id: a.ID, episodes: append([]Episode(nil), a.Episodes...), count: a.PageCount}
	return a
}

func TestMediaPagesVersion(t *testing.T) {
	ctx := t.Context()
	animation := mediaGIF(t)
	for _, tc := range []struct{ query, version string }{
		{"?v=123", "0216d13b7fee0f1a6692949edc37d05d"},
		{"?v=124", "f9be831d2bf6dc87ddb606d5ff53aab8"},
		{"", "b1035e8f8f5d201a7bca7029b9a9dca8"},
	} {
		photo := strings.Replace(mediaPhoto, "?v=123", tc.query, 1)
		if tc.query == "" {
			photo = strings.Replace(photo, `["001.webp", "002.gif"]`, `['001.webp','002.gif']`, 1)
		}
		c := mediaClient(t, true, func(w http.ResponseWriter, r *http.Request) {
			switch r.URL.String() {
			case webOrigin + "/photo/91/":
				fmt.Fprint(w, photo)
			case "https://cdn-msp.jmapiproxy1.cc/media/photos/91/001.webp" + tc.query:
				w.Write(mediaWebP(2, 23))
			case "https://cdn-msp.jmapiproxy1.cc/media/photos/91/002.gif" + tc.query:
				w.Write(animation)
			default:
				t.Error("意外回源", r.URL)
			}
		})
		pages, err := c.Pages(ctx, mediaAlbum(c), "91")
		if err != nil || len(pages) != 2 {
			t.Fatal("清单读取失败", err)
		}
		for i, ext := range []string{".png", ".gif"} {
			p := pages[i]
			if p.Index() != i+1 || p.Extension() != ext || p.Version() != tc.version {
				t.Fatalf("清单不兼容: %d %s %s", p.Index(), p.Extension(), p.Version())
			}
			if raw, _ := json.Marshal(p); string(raw) != "{}" || strings.Contains(fmt.Sprintf("%+v", p), "cdn-") {
				t.Fatal("不应公开图片地址")
			}
		}
		pages[0], pages[1] = pages[1], pages[0]
		data, err := c.ReadImage(ctx, pages[0])
		if err != nil || !bytes.Equal(data, animation) || pages[0].Index() != 2 {
			t.Fatal("换序改变页码或动画字节", err)
		}
		data, err = c.ReadImage(ctx, pages[1])
		if err != nil {
			t.Fatal(err)
		}
		img, err := png.Decode(bytes.NewReader(data))
		if err != nil || img.Bounds().Dx() != 2 || img.Bounds().Dy() != 23 {
			t.Fatal("WebP 未正确排版为 PNG", err)
		}
	}
}

func TestMediaOriginalAndOrder(t *testing.T) {
	data := mediaJPEG(t)
	photo := `<meta property="og:url" content="/photo/91"><script>var series_id=12; var scramble_id=500;
	var page_arr=["front.jpeg","left.jpg","right.png"];</script>
	<img id="album_photo_0" data-page="0" data-original="https://cdn-msp.jmapiproxy1.cc/media/photos/91/front.jpeg?v=00123">`
	c := mediaClient(t, true, func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.String() {
		case webOrigin + "/photo/91/":
			fmt.Fprint(w, photo)
		case "https://cdn-msp.jmapiproxy1.cc/media/photos/91/front.jpeg?v=00123":
			w.Write(data)
		default:
			t.Error("原图请求目标或版本错误", r.URL)
		}
	})
	load := func() []Page {
		pages, err := c.Pages(t.Context(), mediaAlbum(c), "91")
		if err != nil || len(pages) != 3 {
			t.Fatal("原图清单错误", err)
		}
		return pages
	}
	first := load()[0]
	if first.Version() != "3724abda64babdfdf707fccdaab5ed0c" || first.Extension() != ".jpeg" {
		t.Fatal("原图后缀或带前导零的版本被改写")
	}
	photo = strings.Replace(photo, "cdn-msp.jmapiproxy1.cc", "cdn-msp2.jmapiproxy3.cc", 1)
	if load()[0].Version() != first.Version() {
		t.Fatal("仅更换图床不应改变清单摘要")
	}
	photo = strings.Replace(photo, `"left.jpg","right.png"`, `"right.png","left.jpg"`, 1)
	if load()[0].Version() == first.Version() {
		t.Fatal("后续页换序应使首图版本也变化")
	}
	if got, err := c.ReadImage(t.Context(), first); err != nil || !bytes.Equal(got, data) {
		t.Fatal("新清单不应改写既有快照或原图字节", err)
	}
}

func TestMediaBinding(t *testing.T) {
	ctx := t.Context()
	off := mediaClient(t, false, nil)
	if _, err := off.Pages(ctx, mediaAlbum(off), "91"); err != ErrUnsupported {
		t.Fatal(err)
	}
	if _, err := off.ReadImage(ctx, Page{}); err != ErrUnsupported {
		t.Fatal(err)
	}
	if _, err := off.Cover(ctx, "12"); err != ErrUnsupported {
		t.Fatal(err)
	}
	c := mediaClient(t, true, nil)
	check := func(a Album, id string, want error) {
		t.Helper()
		if pages, err := c.Pages(ctx, a, id); err != want || pages != nil {
			t.Fatalf("错误作品获准读取或错误分类不符: %v", err)
		}
	}
	check(Album{ID: "12", Episodes: []Episode{{PhotoID: "91"}}}, "91", ErrInvalid)
	check(mediaAlbum(off), "91", ErrInvalid)
	check(mediaAlbum(c), "../91", ErrInvalid)
	a := mediaAlbum(c)
	a.ID = "99"
	check(a, "91", ErrInvalid)
	a = mediaAlbum(c)
	a.Episodes[1].PhotoID = "99"
	check(a, "99", ErrRejected)
	a.source.restricted = true
	a.Restricted = false
	check(a, "91", ErrUnsupported)
	other := mediaClient(t, true, func(w http.ResponseWriter, _ *http.Request) { fmt.Fprint(w, mediaPhoto) })
	pages, err := other.Pages(ctx, mediaAlbum(other), "91")
	if err != nil {
		t.Fatal(err)
	}
	var forged Page
	if json.Unmarshal([]byte(`{"index":1,"image":{"target":"https://other.invalid"}}`), &forged) != nil || forged.Index() != 0 || forged.Extension() != "" || forged.Version() != "" {
		t.Fatal("零值页或反序列化不安全")
	}
	for _, p := range []Page{pages[0], forged} {
		if _, err := c.ReadImage(ctx, p); err != ErrInvalid {
			t.Fatal("跨实例或伪造页未拒绝", err)
		}
	}
	if _, err := c.Cover(ctx, "12/../91"); err != ErrInvalid {
		t.Fatal(err)
	}
}

func TestMediaManifestValidation(t *testing.T) {
	var photo string
	c := mediaClient(t, true, func(w http.ResponseWriter, _ *http.Request) { fmt.Fprint(w, photo) })
	a := mediaAlbum(c)
	for _, tc := range []struct{ from, to string }{
		{"series_id = 12", "series_id = 0"}, {"series_id = 12", "series_id = 91"},
		{"/91/chapter", "/92/chapter"}, {"scramble_id", "missing"}, {"50;", "50;var scramble_id=51;"},
		{"50;", "18446744073709551616;"}, {"002.gif", "001.webp"}, {"002.gif", "../002.gif"},
		{"002.gif", "002.svg"}, {`"002.gif"`, `buildName()`}, {"cdn-msp.jmapiproxy1.cc", "other.invalid"},
		{"https://cdn", "http://cdn"}, {"https://cdn", "https://user@cdn"}, {".cc/media", ".cc:443/media"},
		{"v=123", "v=123&v=124"}, {"v=123", "v=123#x"}, {"v=123", "v=123#"}, {"v=123", ""},
		{"/photos/91/", "/photos/92/"}, {"/91/chapter", "/91/../92/"},
		{"001.webp?v", "002.gif?v"}, {"<script>", `<script src="other.js">`},
		{"<script>", `<form id="challenge-form"></form><script>`},
	} {
		photo = strings.Replace(mediaPhoto, tc.from, tc.to, 1)
		if pages, err := c.Pages(t.Context(), a, "91"); err != ErrUnavailable || pages != nil {
			t.Errorf("未拒绝异常清单 %q → %q: %v", tc.from, tc.to, err)
		}
	}
	for _, limit := range []string{`<div data-price="9"></div>`, `<section class="vip-only"></section>`, `<p>需要登录</p>`} {
		photo = mediaPhoto + limit
		if _, err := c.Pages(t.Context(), a, "91"); err != ErrUnsupported {
			t.Error("未拒绝受限章节", err)
		}
	}
	photo = mediaPhoto
	a.source.episodes = a.source.episodes[1:]
	a.PageCount = 2
	if _, err := c.Pages(t.Context(), a, "91"); err != ErrUnavailable {
		t.Fatal("公开信息不应覆盖单话页数", err)
	}
}

func TestMediaCoverAndTransport(t *testing.T) {
	data := mediaJPEG(t)
	for _, tc := range []struct {
		key, value string
		status     int
	}{
		{"", "", 200}, {"", "", 206}, {"Content-Range", "bytes 1-2/3", 200}, {"Cf-Mitigated", "challenge", 200},
		{"Content-Length", "33554433", 200}, {"Content-Length", "1", 200}, {"Location", "https://other.invalid/", 302},
	} {
		c := mediaClient(t, true, func(w http.ResponseWriter, r *http.Request) {
			if r.URL.String() != "https://cdn-msp.jmapiproxy1.cc/media/albums/12_3x4.jpg" {
				t.Error("封面地址不正确")
			}
			if tc.key != "" {
				w.Header().Set(tc.key, tc.value)
			}
			w.WriteHeader(tc.status)
			w.Write(data)
		})
		got, err := c.Cover(t.Context(), "0012")
		if tc.key == "" && tc.status == 200 {
			if err != nil || !bytes.Equal(got, data) {
				t.Fatal("封面未原样保留", err)
			}
		} else if !errors.Is(err, ErrUnavailable) || errors.Is(err, ErrBrokenImage) || got != nil {
			t.Errorf("传输异常未拒绝或误作可重取的残片: %+v %v", tc, err)
		}
	}
}

func TestMediaShortBody(t *testing.T) {
	calls := 0
	c := mediaClient(t, true, func(w http.ResponseWriter, r *http.Request) {
		calls++
		w.Header().Set("Content-Length", "9999")
		_, _ = w.Write(mediaJPEG(t))
	})
	if got, err := c.Cover(t.Context(), "12"); got != nil || !errors.Is(err, ErrBrokenImage) || !errors.Is(err, ErrUnavailable) || calls != 1 {
		t.Fatal("长度不足要标记图片残片，SDK 自身不重取", err, calls)
	}
}

func TestMediaCancellation(t *testing.T) {
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	c := mediaClient(t, true, nil)
	if _, err := c.Pages(ctx, mediaAlbum(c), "91"); !errors.Is(err, context.Canceled) {
		t.Fatal(err)
	}
	if _, err := c.Cover(ctx, "12"); !errors.Is(err, context.Canceled) {
		t.Fatal(err)
	}
	ctx, cancel = context.WithCancel(t.Context())
	defer cancel()
	c = mediaClient(t, true, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/photo/91/" {
			fmt.Fprint(w, mediaPhoto)
			return
		}
		cancel()
		<-r.Context().Done()
	})
	pages, err := c.Pages(ctx, mediaAlbum(c), "91")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := c.ReadImage(ctx, pages[0]); !errors.Is(err, context.Canceled) {
		t.Fatal("在途取消未返回原始上下文错误", err)
	}
}
