package httpclient_test

import (
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"

	"jovecomic/internal/httpclient"
	"jovecomic/internal/jm"
)

func TestJMProviderKeyImageIsolation(t *testing.T) {
	const ref = "https://jmcomic.invalid/"
	const media = "/bridge/v1/media/"
	key, wrong := strings.Repeat("a", 64), strings.Repeat("b", 64)
	blocked := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		t.Error("不应连接代理、跳转目标或其他回环端口")
		w.WriteHeader(http.StatusForbidden)
	}))
	defer blocked.Close()
	var hits atomic.Int32
	want := map[string]string{"jump": "Bearer " + key, "wrong": "Bearer " + wrong, "legacy": "", "other": ""}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		name := strings.TrimPrefix(r.URL.Path, media)
		if auth, ok := want[name]; !ok || r.Header.Get("Authorization") != auth {
			t.Error("图片鉴权越界或引擎间混用了密钥")
		}
		if name == "jump" {
			http.Redirect(w, r, blocked.URL+media+"jump", http.StatusTemporaryRedirect)
			return
		}
		w.WriteHeader(http.StatusUnauthorized)
	}))
	defer srv.Close()
	engine := func(secret string) *httpclient.Engine {
		c, err := jm.NewWithKey(srv.URL+"/bridge", secret)
		if err != nil {
			t.Fatal(err)
		}
		e := httpclient.NewEngine(2)
		e.SetJMImageAuthorizer(c.AuthorizeMedia)
		return e
	}
	a, b, legacy := engine(key), engine(wrong), engine("")
	a.SetProxy("http", "127.0.0.1", blocked.Listener.Addr().(*net.TCPAddr).Port)
	reject := func(e *httpclient.Engine, raw, referer string) {
		t.Helper()
		if _, _, err := e.DownloadBytes(t.Context(), raw, referer); err == nil || httpclient.RetryableImageError(err) {
			t.Error("越界、拒绝或跳转不能视为成功或重试")
		}
	}
	base := srv.URL + media
	reject(a, base+"jump", ref)
	reject(b, base+"wrong", ref)
	reject(legacy, base+"legacy", ref)
	a.SetProxy("none", "", 0)
	reject(a, base+"other", "https://other.invalid/")
	for _, raw := range []string{blocked.URL + media + "jump", strings.Replace(base, "http:", "https:", 1) + "jump",
		srv.URL + "/v1/media/jump", srv.URL + "/bridge/v1/status", base, base + ".x", base + "../jump", base + "a/b",
		base + "a%2Fb", base + "%6Aump", base + "jump?", base + "jump?x", base + "jump#", base + "jump#x",
		base + strings.Repeat("x", 257), strings.Replace(base, "://", "://user@", 1) + "jump"} {
		reject(a, raw, ref)
	}
	if hits.Load() != 4 {
		t.Error("仅允许合法请求到达目标，不得无鉴权重试")
	}
}
