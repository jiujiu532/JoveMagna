package api

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"net/http/cookiejar"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
	"testing/fstest"
	"time"

	"jovecomic/internal/cache"
	"jovecomic/internal/config"
	"jovecomic/internal/downloader"
	"jovecomic/internal/httpclient"
	"jovecomic/internal/owner"
	"jovecomic/internal/sources"
	"jovecomic/internal/store"
)

const testLogin = `{"password":"合成用例专用-仅在临时目录中"}`

func testAccount(t *testing.T) (*owner.Manager, string) {
	t.Helper()
	dir := t.TempDir()
	if err := owner.Initialize(dir, []byte("合成用例专用-仅在临时目录中"), false); err != nil {
		t.Fatal(err)
	}
	m, err := owner.Open(dir)
	if err != nil {
		t.Fatal(err)
	}
	return m, dir
}

func requestOwner(t *testing.T, h http.Handler, method, path, body string, cookie *http.Cookie, want int) *httptest.ResponseRecorder {
	t.Helper()
	r := httptest.NewRequest(method, "https://library.test"+path, strings.NewReader(body))
	r.Header.Set("Content-Type", "application/json")
	r.Header.Set("Origin", "https://library.test")
	if cookie != nil {
		r.AddCookie(cookie)
	}
	w := httptest.NewRecorder()
	h.ServeHTTP(w, r)
	if w.Code != want {
		t.Fatalf("%s %s: HTTP %d, want %d", method, path, w.Code, want)
	}
	cache := "private, no-store"
	if strings.HasPrefix(path, "/assets/") {
		cache = "private, max-age=3600"
	}
	if w.Header().Get("Cache-Control") != cache || w.Header().Get("Access-Control-Allow-Origin") != "" {
		t.Fatal("响应不应被共享缓存或跨站读取")
	}
	return w
}

func loginTestDevice(t *testing.T, h http.Handler) *http.Cookie {
	t.Helper()
	w := requestOwner(t, h, "POST", "/api/owner/login", testLogin, nil, 200)
	cookies := w.Result().Cookies()
	if len(cookies) != 1 {
		t.Fatal("未设置唯一的登录 Cookie")
	}
	c := cookies[0]
	if !c.HttpOnly || !c.Secure || c.SameSite != http.SameSiteStrictMode || c.Path != "/" || !c.Expires.After(time.Now()) || strings.Contains(w.Body.String(), c.Value) {
		t.Fatal("登录响应不符合私有访问约定")
	}
	return c
}

func TestOwnerEntryAndPrivateResources(t *testing.T) {
	assets := fstest.MapFS{"index.html": {Data: []byte("login shell")}, "assets/main.js": {Data: []byte("app")}}
	unconfigured, err := owner.Open(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	s := NewServer(assets, unconfigured)
	if s.dl != nil || s.cfg != nil {
		t.Fatal("未初始化时不应加载业务状态")
	}
	h := s.Handler(false)
	requestOwner(t, h, "GET", "/", "", nil, 200)
	requestOwner(t, h, "GET", "/assets/main.js", "", nil, 200)
	w := requestOwner(t, h, "GET", "/api/owner/status", "", nil, 200)
	if !strings.Contains(w.Body.String(), `"configured":false`) {
		t.Fatal("初始化提示状态不符")
	}
	requestOwner(t, h, "POST", "/api/owner/login", testLogin, nil, 503)
	for _, path := range []string{"/api/config", "/api/sources", "/api/stats", "/api/favorites", "/api/reading-history", "/api/img-proxy", "/api/download/status", "/api/download/events", "/api/owner/devices", "/api/source-sessions"} {
		requestOwner(t, h, "GET", path, "", nil, 401)
	}
	for _, path := range []string{"/api/download", "/api/download/zip", "/api/config", "/api/img-prefetch", "/api/owner/logout"} {
		requestOwner(t, h, "POST", path, "{}", nil, 401)
	}
}

func TestOwnerDevicesAndRestart(t *testing.T) {
	m, dir := testAccount(t)
	h := (&Server{account: m}).Handler(false)
	requestOwner(t, h, "GET", "/api/sources", "", nil, 401)
	requestOwner(t, h, "POST", "/api/owner/login", `{"password":"不同的合成用例"}`, nil, 401)
	a := loginTestDevice(t, h)
	b := loginTestDevice(t, h)
	requestOwner(t, h, "GET", "/api/sources", "", a, 200)
	w := requestOwner(t, h, "GET", "/api/owner/devices", "", a, 200)
	var list struct {
		Devices []struct {
			owner.Device
			Current bool `json:"current"`
		} `json:"devices"`
	}
	if json.Unmarshal(w.Body.Bytes(), &list) != nil || len(list.Devices) != 2 || !list.Devices[1].Current || list.Devices[0].Current || strings.Contains(w.Body.String(), b.Value) {
		t.Fatal("设备列表或当前设备标记不正确")
	}
	requestOwner(t, h, "POST", "/api/owner/devices/"+list.Devices[0].ID+"/revoke", "{}", a, 200)
	requestOwner(t, h, "GET", "/api/owner/devices", "", b, 401)
	requestOwner(t, h, "GET", "/api/owner/devices", "", a, 200)
	another := loginTestDevice(t, h)
	w = requestOwner(t, h, "POST", "/api/owner/logout", "{}", a, 200)
	if len(w.Result().Cookies()) != 1 || w.Result().Cookies()[0].MaxAge >= 0 {
		t.Fatal("退出未清除当前设备登录")
	}
	requestOwner(t, h, "GET", "/api/sources", "", a, 401)
	requestOwner(t, h, "GET", "/api/sources", "", another, 200)
	reopened, err := owner.Open(dir)
	if err != nil {
		t.Fatal(err)
	}
	after := (&Server{account: reopened}).Handler(false)
	requestOwner(t, after, "GET", "/api/owner/devices", "", another, 401)
	requestOwner(t, after, "GET", "/api/owner/devices", "", b, 401)
}

// 与离线计时分开：走正式入口和回环 HTTPS，不加载默认目录或预热外部来源。
func TestOwnerPrivateContentAndStream(t *testing.T) {
	m, dir := testAccount(t)
	src := baselineSource{newBaselineOrigin(t, "normal", baselineImages(t)), "a"}
	engine := httpclient.NewEngine(4)
	s := &Server{
		account: m, cfg: config.NewManagerAt(dir), favs: store.NewFavoritesStore(dir),
		engine: engine, sources: []sources.Source{src}, imgCache: cache.NewImageCache(0, 0),
		dl: downloader.NewManager(engine, 1, 8),
	}
	server := httptest.NewTLSServer(s.Handler(false))
	defer server.Close()
	client := server.Client()
	jar, err := cookiejar.New(nil)
	if err != nil {
		t.Fatal(err)
	}
	client.Jar, client.Timeout = jar, 5*time.Second
	request := func(method, path, body string, want int) []byte {
		t.Helper()
		r, err := http.NewRequestWithContext(t.Context(), method, server.URL+path, strings.NewReader(body))
		if err != nil {
			t.Fatal(err)
		}
		r.Header.Set("Origin", server.URL)
		r.Header.Set("Content-Type", "application/json")
		res, err := client.Do(r)
		if err != nil {
			t.Fatal(err)
		}
		defer res.Body.Close()
		data, err := io.ReadAll(res.Body)
		if err != nil || res.StatusCode != want || res.Header.Get("Cache-Control") != "private, no-store" {
			t.Fatalf("%s %s：响应读取、状态或私有缓存约定不符（HTTP %d）", method, path, res.StatusCode)
		}
		return data
	}

	src.begin()
	request("POST", "/api/owner/login", testLogin, 200)
	before := m.Devices()
	request("POST", "/api/owner/login", testLogin, 200)
	if after := m.Devices(); len(before) != 1 || len(after) != 1 || before[0].ID == after[0].ID {
		t.Fatal("同一浏览器重新登录应只替换自己的设备记录")
	}
	request("GET", "/api/config", "", 200)
	var cards []sources.MangaCard
	if json.Unmarshal(request("GET", "/api/search?q=fixture", "", 200), &cards) != nil || len(cards) != 1 || cards[0].Source != src.id {
		t.Fatal("登录后没有返回模拟来源的搜索结果")
	}
	imagePath := "/api/img-proxy?source=a&reader=1&url=" + url.QueryEscape(src.imageURL(0))
	if !bytes.Equal(request("GET", imagePath, "", 200), src.pages[0]) {
		t.Fatal("登录后首图内容不符")
	}
	payload, err := json.Marshal(map[string]any{"title": "sample", "source": src.id, "chapters": src.chapters})
	if err != nil {
		t.Fatal(err)
	}
	archive := request("POST", "/api/download/zip", string(payload), 200)
	baselineRun{baselineSource: src}.checkPages(t, "zip", baselineZipFiles(t, archive))

	// 收到首个事件的响应头后退出，流必须由服务端结束，不能等客户端超时。
	events, err := client.Get(server.URL + "/api/download/events")
	if err != nil {
		t.Fatal(err)
	}
	defer events.Body.Close()
	if events.StatusCode != 200 || events.Header.Get("Content-Type") != "text/event-stream" || events.Header.Get("Cache-Control") != "private, no-store" {
		t.Fatal("未建立私有事件流")
	}
	request("POST", "/api/owner/logout", "{}", 200)
	data, err := io.ReadAll(events.Body)
	if err != nil || !bytes.HasPrefix(data, []byte("data: ")) {
		t.Fatal("未收到下载快照，或退出后事件流未正常结束")
	}
	request("GET", imagePath, "", 401)
}

func TestPrivateTransportAndLoginLimits(t *testing.T) {
	for _, tc := range []struct {
		url, peer, proto string
		proxy            bool
		want             int
	}{
		{"http://localhost:5000", "127.0.0.1:3000", "", false, 200},
		{"http://library.test", "192.0.2.20:3000", "", false, 403},
		{"http://library.test", "127.0.0.1:3000", "https", true, 200},
		{"http://library.test", "127.0.0.1:3000", "http", true, 403},
		{"http://library.test", "192.0.2.20:3000", "https", true, 403},
	} {
		r := httptest.NewRequest("GET", tc.url+"/api/owner/status", nil)
		r.RemoteAddr = tc.peer
		r.Header.Set("X-Forwarded-Proto", tc.proto)
		w := httptest.NewRecorder()
		(&Server{}).Handler(tc.proxy).ServeHTTP(w, r)
		if w.Code != tc.want {
			t.Fatalf("传输配置 %+v 得到 %d", tc, w.Code)
		}
	}
	r := httptest.NewRequest("POST", "https://library.test/api/owner/login", nil)
	r.Header.Set("Origin", "https://unrelated.test")
	w := httptest.NewRecorder()
	(&Server{}).Handler(false).ServeHTTP(w, r)
	if w.Code != http.StatusForbidden {
		t.Fatal("写入必须同源")
	}
	gate := ownerAccess{}
	now := time.Now()
	for range 8 {
		if !gate.allowLogin(now) {
			t.Fatal("过早限速")
		}
	}
	if gate.allowLogin(now) || !gate.allowLogin(now.Add(time.Minute)) {
		t.Fatal("登录限速窗口失效")
	}
}
