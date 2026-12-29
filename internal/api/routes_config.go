package api

import (
	"context"
	"encoding/json"
	"net/http"
	"strings"
	"sync"
	"time"

	"jovecomic/internal/config"
	"jovecomic/internal/sources"
	"jovecomic/internal/store"
)

func jsonMarshal(v any) ([]byte, error) {
	return json.Marshal(v)
}

func (s *Server) handleSessionsList(w http.ResponseWriter, r *http.Request) {
	type sessItem struct {
		Source                  string `json:"source"`
		Icon                    string `json:"icon"`
		BaseURL                 string `json:"base_url"`
		CookieSet               bool   `json:"cookie_set"`
		UpdatedAt               string `json:"updated_at"`
		SupportsRemoteFavorites bool   `json:"supports_remote_favorites"`
	}
	out := make([]sessItem, 0, len(s.sources))
	for _, src := range s.sources {
		if src.Name() == "JMComic" {
			continue // JM 身份独立关联，不进入通用来源登录设置。
		}
		out = append(out, sessItem{
			Source:                  src.Name(),
			Icon:                    src.Icon(),
			BaseURL:                 src.BaseURL(),
			CookieSet:               s.sessions.HasCookie(src.Name()),
			UpdatedAt:               s.sessions.UpdatedAt(src.Name()),
			SupportsRemoteFavorites: src.SupportsRemoteFavorites(),
		})
	}
	writeJSON(w, http.StatusOK, map[string]any{"sessions": out})
}

func (s *Server) handleSessionsSave(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Source string `json:"source"`
		Cookie string `json:"cookie"`
	}
	if err := decodeJSON(r, &body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "invalid payload"})
		return
	}
	src := s.findSource(body.Source)
	if src == nil || src.Name() == "JMComic" {
		writeJSON(w, http.StatusOK, map[string]any{"ok": false, "error": "未知漫画源"})
		return
	}
	cookies, err := store.ParseCookieInput(body.Cookie, src.BaseURL())
	if err != nil {
		writeJSON(w, http.StatusOK, map[string]any{"ok": false, "error": "Cookie 格式无法解析"})
		return
	}
	if err := s.engine.SetSourceCookies(src.Name(), src.BaseURL(), cookies); err != nil {
		writeJSON(w, http.StatusOK, map[string]any{"ok": false, "error": "应用 Cookie 失败"})
		return
	}
	s.sourceEpoch.Add(1)
	if err := s.sessions.SetCookie(src.Name(), body.Cookie); err != nil {
		writeJSON(w, http.StatusOK, map[string]any{"ok": false, "error": "持久化 Cookie 失败"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "cookie_set": true})
}

func (s *Server) handleSessionsClear(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Source string `json:"source"`
	}
	if err := decodeJSON(r, &body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "invalid payload"})
		return
	}
	src := s.findSource(body.Source)
	if src == nil || src.Name() == "JMComic" {
		writeJSON(w, http.StatusOK, map[string]any{"ok": false, "error": "未知漫画源"})
		return
	}
	s.engine.ClearSourceCookies(src.Name())
	s.sourceEpoch.Add(1)
	_ = s.sessions.Clear(src.Name())
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "cookie_set": false})
}

func (s *Server) handleConfigGet(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, s.cfg.Get())
}

func (s *Server) handleConfigSave(w http.ResponseWriter, r *http.Request) {
	var patch config.UpdatePatch
	if err := decodeJSON(r, &patch); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "invalid json"})
		return
	}
	if err := s.cfg.Update(patch); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
		return
	}
	c := s.cfg.Get()
	s.engine.SetPerHostLimit(c.PerHostConcurrency)
	s.dl.UpdateConcurrency(c.ChapterConcurrency, c.ImageConcurrency)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "config": c})
}

func (s *Server) handleClearSearchHistory(w http.ResponseWriter, r *http.Request) {
	s.cfg.ClearSearchHistory()
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleHealth(w http.ResponseWriter, r *http.Request) {
	type healthItem struct {
		OK bool  `json:"ok"`
		MS int64 `json:"ms"`
	}
	res := make(map[string]healthItem, len(s.sources))
	var (
		mu sync.Mutex
		wg sync.WaitGroup
	)
	for _, src := range s.sources {
		if src.Name() == "JMComic" {
			continue // 提供方状态由 /api/jm/status 返回，不探测占位作品域名。
		}
		wg.Add(1)
		go func(sc sources.Source) {
			defer wg.Done()
			ctx, cancel := context.WithTimeout(r.Context(), 5*time.Second)
			defer cancel()
			probeURL := strings.TrimRight(sc.BaseURL(), "/") + sc.ProbePath()
			ok, _, ms := s.engine.Probe(ctx, sc.Name(), probeURL)
			if !ok {
				ms = -1
			}
			mu.Lock()
			res[sc.Name()] = healthItem{OK: ok, MS: ms}
			mu.Unlock()
		}(src)
	}
	wg.Wait()
	writeJSON(w, http.StatusOK, res)
}

func (s *Server) handleStats(w http.ResponseWriter, r *http.Request) {
	stats := s.favs.BuildStats(s.cfg.Get().DownloadDir)
	cacheCount, cacheBytes := s.imgCache.Stats()
	writeJSON(w, http.StatusOK, map[string]any{
		"manga_count": stats.MangaCount,
		"total_bytes": stats.TotalBytes,
		"size_mb":     stats.SizeMB,
		"favorites":   stats.Favorites,
		"cache_items": cacheCount,
		"cache_mb":    float64(cacheBytes) / (1024 * 1024),
	})
}
