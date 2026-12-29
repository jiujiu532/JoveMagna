package api

import (
	"context"
	"encoding/json"
	"io"
	"mime"
	"net"
	"net/http"
	"strings"
	"sync"
	"time"

	"jovecomic/internal/owner"
)

// 站主只有一个。按站点限制登录尝试，不依赖客户端传来的来源地址。
type ownerAccess struct {
	account *owner.Manager
	proxy   bool
	mu      sync.Mutex
	start   time.Time
	tries   int
}

func (a *ownerAccess) allowLogin(now time.Time) bool {
	a.mu.Lock()
	defer a.mu.Unlock()
	if now.Sub(a.start) >= time.Minute {
		a.start, a.tries = now, 0
	}
	if a.tries >= 8 {
		return false
	}
	a.tries++
	return true
}

func loopback(hostport string) bool {
	host, _, err := net.SplitHostPort(hostport)
	if err != nil {
		host = strings.Trim(hostport, "[]")
	}
	return strings.EqualFold(host, "localhost") || net.ParseIP(host).IsLoopback()
}

func (a *ownerAccess) secure(r *http.Request) bool {
	return r.TLS != nil || (a.proxy && loopback(r.RemoteAddr) && r.Header.Get("X-Forwarded-Proto") == "https")
}

func ownerCookie(secure bool) *http.Cookie {
	name := "jove-owner-local"
	if secure {
		name = "__Host-jove-owner"
	}
	return &http.Cookie{Name: name, Path: "/", HttpOnly: true, Secure: secure, SameSite: http.SameSiteStrictMode}
}

func (a *ownerAccess) device(r *http.Request) (owner.Device, <-chan struct{}, bool) {
	cookie, err := r.Cookie(ownerCookie(a.secure(r)).Name)
	if err != nil || !a.account.Configured() {
		return owner.Device{}, nil, false
	}
	return a.account.Lookup(cookie.Value)
}

func ownerError(w http.ResponseWriter, code int, msg string) {
	writeJSON(w, code, map[string]string{"error": msg})
}

// 使用标准库的同源检查，同一入口同时保护登录、业务写操作和设备管理。
func (a *ownerAccess) protect(next http.Handler) http.Handler {
	origins := http.NewCrossOriginProtection()
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "private, no-store")
		w.Header().Set("X-Content-Type-Options", "nosniff")
		w.Header().Set("X-Frame-Options", "DENY")
		w.Header().Set("Referrer-Policy", "no-referrer")
		if !a.secure(r) && (a.proxy || !loopback(r.RemoteAddr) || !loopback(r.Host)) {
			ownerError(w, http.StatusForbidden, "远程访问需要 HTTPS")
			return
		}
		if origins.Check(r) != nil {
			ownerError(w, http.StatusForbidden, "请从本站操作")
			return
		}
		next.ServeHTTP(w, r)
	})
}

func (a *ownerAccess) status(w http.ResponseWriter, r *http.Request) {
	_, _, ok := a.device(r)
	writeJSON(w, http.StatusOK, map[string]bool{"configured": a.account.Configured(), "authenticated": ok})
}

func (a *ownerAccess) login(w http.ResponseWriter, r *http.Request) {
	if !a.account.Configured() {
		ownerError(w, http.StatusServiceUnavailable, "请在服务器本机初始化站主密码")
		return
	}
	kind, _, _ := mime.ParseMediaType(r.Header.Get("Content-Type"))
	if kind != "application/json" {
		ownerError(w, http.StatusUnsupportedMediaType, "需要 JSON 请求")
		return
	}
	var body struct {
		Password string `json:"password"`
	}
	decoder := json.NewDecoder(http.MaxBytesReader(w, r.Body, 8192))
	decoder.DisallowUnknownFields()
	if decoder.Decode(&body) != nil || decoder.Decode(new(any)) != io.EOF || len(body.Password) > 1024 {
		ownerError(w, http.StatusBadRequest, "登录请求无效")
		return
	}
	if !a.allowLogin(time.Now()) {
		w.Header().Set("Retry-After", "60")
		ownerError(w, http.StatusTooManyRequests, "尝试过于频繁，请稍后重试")
		return
	}
	old, _, _ := a.device(r)
	token, err := a.account.LoginReplacing([]byte(body.Password), r.UserAgent(), old.ID)
	if err != nil {
		ownerError(w, http.StatusUnauthorized, "站主密码不正确")
		return
	}
	cookie := ownerCookie(a.secure(r))
	device, _, _ := a.account.Lookup(token)
	cookie.Value, cookie.Expires = token, device.ExpiresAt
	http.SetCookie(w, cookie)
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (a *ownerAccess) private(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		device, done, ok := a.device(r)
		if !ok {
			ownerError(w, http.StatusUnauthorized, "请先登录本站")
			return
		}
		// 让已建立的 SSE 和 ZIP 流也能感知授权结束，保留原生 Flusher。
		ctx, cancel := context.WithCancel(r.Context())
		defer cancel()
		go func() {
			select {
			case <-done:
				cancel()
			case <-ctx.Done():
			}
		}()
		next.ServeHTTP(w, r.WithContext(context.WithValue(ctx, deviceKey{}, device.ID)))
	})
}

type deviceKey struct{}

func (a *ownerAccess) devices(w http.ResponseWriter, r *http.Request) {
	type item struct {
		owner.Device
		Current bool `json:"current"`
	}
	list := []item{}
	for _, device := range a.account.Devices() {
		list = append(list, item{device, device.ID == r.Context().Value(deviceKey{})})
	}
	writeJSON(w, http.StatusOK, map[string]any{"devices": list})
}

func (a *ownerAccess) revoke(w http.ResponseWriter, r *http.Request) {
	current := r.Context().Value(deviceKey{}).(string)
	id := r.PathValue("id")
	if id == "" {
		id = current
	}
	a.account.Revoke(id)
	if id == current {
		cookie := ownerCookie(a.secure(r))
		cookie.MaxAge = -1
		http.SetCookie(w, cookie)
	}
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}
