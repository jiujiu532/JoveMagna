package jm

import (
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
)

func TestJMProviderKeyFile(t *testing.T) {
	const endpoint = "http://localhost:8765/bridge/"
	key := strings.Repeat("0123456789abcdef", 4)
	filename := filepath.Join(t.TempDir(), "provider.key")
	for _, path := range []string{"", filename, filepath.Dir(filename)} {
		if got, err := LoadProviderKey(endpoint, path); err == nil || got != "" {
			t.Fatal("显式指定空路径、缺失文件或目录不能降级")
		}
	}
	for _, raw := range []string{key, key + "\n", key + "\r\n", "", "\n", key[:63], key + "a", strings.ToUpper(key),
		" " + key, key + " ", key + "\r", key + "\n\n", key + "\r\nx", string(rune(0xfeff)) + key, strings.Repeat("g", 64)} {
		if err := os.WriteFile(filename, []byte(raw), 0o600); err != nil {
			t.Fatal(err)
		}
		got, err := LoadProviderKey(endpoint, filename)
		if raw == key || raw == key+"\n" || raw == key+"\r\n" {
			if err != nil || got != key {
				t.Fatal("合法密钥读取失败")
			}
		} else if err == nil || got != "" || strings.Contains(err.Error(), key) {
			t.Fatal("未拒绝非法文件或错误中暴露了内容")
		}
	}
	for _, addr := range []string{"", "http://localhost//", "http://localhost/../bridge", "http://localhost?x", "http://other.invalid"} {
		if c, err := NewWithKey(addr, key); err == nil || c.Enabled() {
			t.Error("带密钥时必须指定合法回环地址")
		}
	}
}

func TestJMProviderKeyJSON(t *testing.T) {
	key := strings.Repeat("a", 64)
	var hits atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		body, err := io.ReadAll(r.Body)
		if err != nil || strings.Contains(r.RequestURI, key) || strings.Contains(string(body), key) || r.Header.Get("Cookie") != "" {
			t.Error("密钥只应出现在提供方的授权头中")
		}
		if r.Header.Get("Authorization") != "Bearer "+key {
			http.Error(w, "not authorized", http.StatusUnauthorized)
			return
		}
		switch r.Method + " " + r.URL.Path {
		case "GET /bridge/v1/status", "POST /bridge/v1/action":
			io.WriteString(w, `{}`)
		case "GET /bridge/v1/browse":
			http.Redirect(w, r, "/outside", http.StatusTemporaryRedirect)
		default:
			t.Error("不应跟随提供方跳转")
		}
	}))
	defer srv.Close()
	for _, candidate := range []string{"", strings.Repeat("b", 64), key} {
		c, err := NewWithKey(srv.URL+"/bridge/", candidate)
		if err != nil {
			t.Fatal(err)
		}
		err = c.request(t.Context(), "/status", nil, nil, new(struct{}))
		if candidate != key {
			if err != ErrIdentity {
				t.Error("无密钥或错误密钥未按提供方拒绝处理")
			}
			continue
		}
		if err != nil || c.request(t.Context(), "/action", nil, []byte(`{}`), new(struct{})) != nil ||
			c.request(t.Context(), "/browse", nil, nil, new(struct{})) != ErrUnavailable {
			t.Fatal("JSON 读写鉴权或跳转处理错误")
		}
	}
	if hits.Load() != 5 {
		t.Error("提供方拒绝或跳转后不能重发请求")
	}
}
