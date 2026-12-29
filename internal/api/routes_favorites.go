package api

import (
	"context"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"

	"jovecomic/internal/downloader"
	"jovecomic/internal/sources"
	"jovecomic/internal/store"
)

func (s *Server) handleFavoritesList(w http.ResponseWriter, r *http.Request) {
	group := strings.TrimSpace(r.URL.Query().Get("group"))
	writeJSON(w, http.StatusOK, map[string]any{
		"groups": s.favs.GetGroups(),
		"items":  s.favs.GetAll(group),
	})
}

func (s *Server) handleFavoritesAdd(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Title  string `json:"title"`
		URL    string `json:"url"`
		Cover  string `json:"cover"`
		Source string `json:"source"`
		Group  string `json:"group"`
	}
	if err := decodeJSON(r, &body); err != nil || body.URL == "" {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "missing url"})
		return
	}
	cover := body.Cover
	if src := s.findSource(body.Source); src != nil {
		if norm := src.NormalizeCover(cover); norm != "" {
			cover = norm
		}
	}
	s.favs.Add(body.Title, body.URL, cover, body.Source, body.Group)
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleFavoritesRemove(w http.ResponseWriter, r *http.Request) {
	var body struct {
		URL string `json:"url"`
	}
	if err := decodeJSON(r, &body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "bad json"})
		return
	}
	s.favs.Remove(body.URL)
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleFavoritesUpdateGroup(w http.ResponseWriter, r *http.Request) {
	var body struct {
		URL   string `json:"url"`
		Group string `json:"group"`
	}
	if err := decodeJSON(r, &body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "bad json"})
		return
	}
	s.favs.UpdateGroup(body.URL, body.Group)
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleFavoritesCheck(w http.ResponseWriter, r *http.Request) {
	u := r.URL.Query().Get("url")
	writeJSON(w, http.StatusOK, map[string]bool{"favorited": s.favs.IsFavorited(u)})
}

func (s *Server) handleFavoritesAddGroup(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Name string `json:"name"`
	}
	if err := decodeJSON(r, &body); err == nil {
		s.favs.AddGroup(body.Name)
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "groups": s.favs.GetGroups()})
}

func (s *Server) handleFavoritesRemoveGroup(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Name string `json:"name"`
	}
	if err := decodeJSON(r, &body); err == nil {
		s.favs.RemoveGroup(body.Name)
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "groups": s.favs.GetGroups()})
}

func (s *Server) handleFavoritesImportURLs(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Text  string `json:"text"`
		Group string `json:"group"`
	}
	if err := decodeJSON(r, &body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "bad json"})
		return
	}
	lines := strings.Split(strings.ReplaceAll(body.Text, ",", "\n"), "\n")
	var pending []store.FavoriteItem
	failed := 0
	for _, ln := range lines {
		ln = strings.TrimSpace(ln)
		if ln == "" || strings.HasPrefix(ln, "#") {
			continue
		}
		fields := strings.Fields(ln)
		u := fields[0]
		src := s.findSource(u)
		if src == nil {
			failed++
			continue
		}
		ctx, cancel := context.WithTimeout(r.Context(), 12*time.Second)
		info, err := src.GetMangaInfo(ctx, u)
		cancel()
		if err != nil || info.Title == "" || info.Title == "Unknown" {
			failed++
			continue
		}
		pending = append(pending, store.FavoriteItem{
			Title:  info.Title,
			URL:    info.URL,
			Cover:  info.Cover,
			Source: src.Name(),
		})
	}
	res := s.favs.AddMany(pending, body.Group)
	res.Failed += failed
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":      true,
		"added":   res.Added,
		"skipped": res.Skipped,
		"failed":  res.Failed,
	})
}

func (s *Server) handleFavoritesSyncFromSource(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Source string `json:"source"`
		Group  string `json:"group"`
	}
	if err := decodeJSON(r, &body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "bad json"})
		return
	}
	src := s.findSource(body.Source)
	if src == nil {
		writeJSON(w, http.StatusOK, map[string]any{"ok": false, "error": "未知漫画源"})
		return
	}
	if !s.sessions.HasCookie(src.Name()) {
		writeJSON(w, http.StatusOK, map[string]any{"ok": false, "error": "尚未保存该源 Cookie，请先在设置页配置"})
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 20*time.Second)
	defer cancel()
	remote := src.GetRemoteFavorites(ctx)
	if !remote.OK {
		writeJSON(w, http.StatusOK, map[string]any{"ok": false, "error": remote.Error, "warning": remote.Warning})
		return
	}
	items := make([]store.FavoriteItem, 0, len(remote.Items))
	for _, it := range remote.Items {
		items = append(items, store.FavoriteItem{
			Title:  it.Title,
			URL:    it.URL,
			Cover:  src.NormalizeCover(it.Cover),
			Source: src.Name(),
		})
	}
	res := s.favs.AddMany(items, body.Group)
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":      true,
		"added":   res.Added,
		"skipped": res.Skipped,
		"failed":  res.Failed,
		"warning": remote.Warning,
	})
}

func (s *Server) handleFavoritesCheckUpdates(w http.ResponseWriter, r *http.Request) {
	items := s.favs.GetAll("")
	// 只补本人确实请求过但失败的章节，不把故意跳过的旧章节判为缺页。
	type chapterKey struct{ source, manga, chapter string }
	failed := make(map[chapterKey]bool)
	if s.dl != nil {
		for _, task := range s.dl.Status().Tasks {
			key := chapterKey{task.Source, task.MangaURL, task.ChapterURL}
			failed[key] = task.Status == downloader.StatusFailed
		}
	}
	type updateItem struct {
		Title        string                    `json:"title"`
		URL          string                    `json:"url"`
		Source       string                    `json:"source"`
		Cover        string                    `json:"cover"`
		LastLocal    string                    `json:"last_local"`
		LatestRemote string                    `json:"latest_remote"`
		NewCount     int                       `json:"new_count"`
		NewChapters  []downloader.ChapterInput `json:"new_chapters"`
	}

	var (
		mu      sync.Mutex
		updates []updateItem
		wg      sync.WaitGroup
		sem     = make(chan struct{}, 10)
	)
	for _, fav := range items {
		src := s.findSource(fav.Source)
		if src == nil {
			src = s.findSource(fav.URL)
		}
		if src == nil {
			continue
		}
		wg.Add(1)
		go func(f store.FavoriteItem) {
			defer wg.Done()
			sem <- struct{}{}
			defer func() { <-sem }()

			ctx, cancel := context.WithTimeout(r.Context(), 15*time.Second)
			defer cancel()
			// 追更不读短期详情缓存，使用同页解析或依赖作品 ID 的完整目录。
			_, chs, err := sources.FetchDetail(ctx, src, f.URL)
			if err != nil || len(chs) == 0 {
				return
			}
			lastLocal := ""
			localNum := -1.0
			if h := f.DownloadHistory; h != nil && h.LastChapter != "" {
				lastLocal = h.LastChapter
				if v, err := strconv.ParseFloat(lastLocal, 64); err == nil {
					localNum = v
				}
			}
			latestNumStr := downloader.ExtractChapterNumber(chs[len(chs)-1].Title)
			var newChs []downloader.ChapterInput
			for _, c := range chs {
				v, err := strconv.ParseFloat(downloader.ExtractChapterNumber(c.Title), 64)
				// 番外等非数字标题无法比较进度，但仍可按来源和地址精确补回失败章节。
				if failed[chapterKey{src.Name(), f.URL, c.URL}] || (err == nil && v > localNum) {
					newChs = append(newChs, downloader.ChapterInput{Title: c.Title, URL: c.URL})
				}
			}
			if len(newChs) > 0 {
				mu.Lock()
				updates = append(updates, updateItem{
					Title:        f.Title,
					URL:          f.URL,
					Source:       src.Name(),
					Cover:        f.Cover,
					LastLocal:    lastLocal,
					LatestRemote: latestNumStr,
					NewCount:     len(newChs),
					NewChapters:  newChs,
				})
				mu.Unlock()
			}
		}(fav)
	}
	wg.Wait()
	if updates == nil {
		updates = []updateItem{}
	}
	writeJSON(w, http.StatusOK, map[string]any{"updates": updates})
}

func (s *Server) handleReadingHistoryList(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, s.favs.GetReadingLog())
}

func (s *Server) handleReadingHistoryAdd(w http.ResponseWriter, r *http.Request) {
	var entry store.ReadingLogEntry
	if err := decodeJSON(r, &entry); err != nil || entry.MangaURL == "" {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "invalid entry"})
		return
	}
	s.favs.AddReadingLog(entry)
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleReadingHistoryClear(w http.ResponseWriter, r *http.Request) {
	s.favs.ClearReadingLog()
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}
