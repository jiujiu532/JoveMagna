package api

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"jovecomic/internal/cache"
	"jovecomic/internal/config"
	"jovecomic/internal/httpclient"
	"jovecomic/internal/store"
)

func TestJMCatalogOnly(t *testing.T) {
	provider := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/v1/detail":
			io.WriteString(w, `{"id":"12","title":"样本","media_disabled":true}`)
		case "/v1/chapters":
			io.WriteString(w, `{"id":"12","chapters":[{"id":"91","title":"第一章"}]}`)
		case "/v1/images":
			w.WriteHeader(http.StatusNotImplemented)
		default:
			t.Error("只读目录不应访问其他接口")
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer provider.Close()
	account, dir := testAccount(t)
	s := &Server{account: account, cfg: config.NewManagerAt(dir), engine: httpclient.NewEngine(2),
		imgCache: cache.NewImageCache(0, 0), favs: store.NewFavoritesStore(dir)}
	s.openPlatform(Options{JMProvider: provider.URL})
	h := s.Handler(false)
	device := loginTestDevice(t, h)
	const album = "https://jmcomic.invalid/album/12"
	detail := requestOwner(t, h, "GET", "/api/manga?source=JMComic&url="+album, "", device, 200)
	if !strings.Contains(detail.Body.String(), `"media_disabled":true`) || !strings.Contains(detail.Body.String(), "第一章") {
		t.Fatal("仅目录模式应保留章节，并告知两端禁用在线阅读")
	}
	requestOwner(t, h, "GET", "/api/chapter-images?source=JMComic&url="+album+"/chapter/91", "", device, 501)
}

func TestJMProviderKeyPlatform(t *testing.T) {
	key := strings.Repeat("c", 64)
	page := baselineImages(t)[0]
	provider := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer "+key || r.Header.Get("Referer") != "" || r.Header.Get("Cookie") != "" {
			t.Error("JSON 与图片只能携带本站专用提供方授权")
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		switch r.URL.Path {
		case "/jm/v1/images":
			io.WriteString(w, `{"id":"12","chapter_id":"3","images":["3_A-1.png"]}`)
		case "/jm/v1/media/3_A-1.png", "/jm/v1/media/cover.png":
			w.Header().Set("Content-Type", "image/png")
			w.Write(page)
		default:
			t.Error("请求地址不属于配置的提供方")
		}
	}))
	defer provider.Close()
	open := func(secret string) *Server {
		s := &Server{cfg: config.NewManagerAt(t.TempDir()), engine: httpclient.NewEngine(2), imgCache: cache.NewImageCache(0, 0)}
		opts := Options{JMProvider: provider.URL + "/jm/", JMProviderKey: secret, NoCatalog: true}
		if data, err := json.Marshal(opts); err != nil || bytes.Contains(data, []byte(key)) {
			t.Fatal("启动密钥不能序列化到配置")
		}
		s.openPlatform(opts)
		return s
	}
	if bad := open(key + "\n"); bad.jm.Enabled() || len(bad.sources) != 0 {
		t.Fatal("无效的已解析密钥必须停用提供方")
	}
	s := open(key)
	images, err := s.jm.GetChapterImages(t.Context(), "https://jmcomic.invalid/album/12/chapter/3")
	if err != nil || len(images) != 1 || images[0] != provider.URL+"/jm/v1/media/3_A-1.png" {
		t.Fatal("鉴权后应只返回不带密钥的资源地址")
	}
	for i, raw := range []string{images[0], s.jm.NormalizeCover("cover.png")} {
		data, _, err := s.image(t.Context(), s.jm, raw, i == 1, true)
		if err != nil || !bytes.Equal(data, page) {
			t.Error("正文或封面未使用当前提供方授权")
		}
	}
}
