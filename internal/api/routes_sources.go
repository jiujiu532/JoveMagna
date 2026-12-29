package api

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net/http"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"jovecomic/internal/catalog"
	"jovecomic/internal/jm"
	"jovecomic/internal/sources"
)

func (s *Server) handleSources(w http.ResponseWriter, r *http.Request) {
	type srcResp struct {
		Name                    string `json:"name"`
		Icon                    string `json:"icon"`
		URL                     string `json:"url"`
		SupportsRemoteFavorites bool   `json:"supports_remote_favorites"`
	}
	out := make([]srcResp, 0, len(s.sources))
	for _, src := range s.sources {
		out = append(out, srcResp{
			Name:                    src.Name(),
			Icon:                    src.Icon(),
			URL:                     src.BaseURL(),
			SupportsRemoteFavorites: src.SupportsRemoteFavorites(),
		})
	}
	writeJSON(w, http.StatusOK, out)
}

func (s *Server) handleSearch(w http.ResponseWriter, r *http.Request) {
	query := r.URL.Query()
	s.serveBrowse(w, r, browseQuery{
		kind:    "search",
		keyword: strings.TrimSpace(query.Get("q")),
		source:  strings.TrimSpace(query.Get("source")),
	})
}

func rankSearch(kw string, results []sources.MangaCard) []sources.MangaCard {
	// 精确匹配优先，同分时保留来源返回顺序。
	kwLower := strings.ToLower(kw)
	words := strings.Fields(kwLower)
	type scored struct {
		score int
		card  sources.MangaCard
	}
	ranked := make([]scored, 0, len(results))
	for _, item := range results {
		tl := strings.ToLower(item.Title)
		sc := 100
		if tl == kwLower {
			sc = 0
		} else if strings.HasPrefix(tl, kwLower) {
			sc = 10
		} else if strings.Contains(tl, kwLower) {
			sc = 20
		} else {
			matched := 0
			for _, w := range words {
				if strings.Contains(tl, w) {
					matched++
				}
			}
			if len(words) > 0 && matched > 0 {
				sc = 50 - (matched*25)/len(words)
			}
		}
		ranked = append(ranked, scored{score: sc, card: item})
	}
	sort.SliceStable(ranked, func(i, j int) bool { return ranked[i].score < ranked[j].score })

	out := make([]sources.MangaCard, 0, len(ranked))
	for _, r := range ranked {
		out = append(out, r.card)
	}
	return out
}

func (s *Server) handlePopular(w http.ResponseWriter, r *http.Request) {
	s.handleListing(w, r, "popular")
}

func (s *Server) handleLatest(w http.ResponseWriter, r *http.Request) {
	s.handleListing(w, r, "latest")
}

var normTitleRe = regexp.MustCompile(`[^a-z0-9\p{Han}]`)

func normalizeTitle(t string) string {
	return normTitleRe.ReplaceAllString(strings.ToLower(t), "")
}

func (s *Server) handleListing(w http.ResponseWriter, r *http.Request, kind string) {
	srcName := strings.TrimSpace(r.URL.Query().Get("source"))
	page, _ := strconv.Atoi(r.URL.Query().Get("page"))
	if page < 1 {
		page = 1
	}
	s.serveBrowse(w, r, browseQuery{kind: kind, source: srcName, page: page})
}

func (s *Server) fetchListingItems(parentCtx context.Context, kind, srcName string, page int) []sources.MangaCard {
	return s.fetchBrowse(parentCtx, browseQuery{kind: kind, source: srcName, page: page}, nil).Items
}

func mergeListing(batches [][]sources.MangaCard, dedupe bool) []sources.MangaCard {
	// 按来源注册顺序交错取卡，慢源补齐后重算去重结果。
	merged := []sources.MangaCard{}
	maxLen := 0
	for _, b := range batches {
		if len(b) > maxLen {
			maxLen = len(b)
		}
	}
	seenTitle := map[string]bool{}
	seenURL := map[string]bool{}
	for pos := 0; pos < maxLen; pos++ {
		for _, b := range batches {
			if pos >= len(b) {
				continue
			}
			card := b[pos]
			if seenURL[card.URL] {
				continue
			}
			if dedupe {
				nt := normalizeTitle(card.Title)
				if nt != "" && seenTitle[nt] {
					continue
				}
				seenTitle[nt] = true
			}
			seenURL[card.URL] = true
			merged = append(merged, card)
		}
	}
	return merged
}

func (s *Server) handleMangaDetail(w http.ResponseWriter, r *http.Request) {
	mangaURL := strings.TrimSpace(r.URL.Query().Get("url"))
	srcName := strings.TrimSpace(r.URL.Query().Get("source"))
	if mangaURL == "" {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "missing url"})
		return
	}
	src := s.findSource(srcName)
	if src == nil {
		src = s.findSource(mangaURL)
	}
	if src == nil {
		if !s.serveKnownDetail(w, srcName, mangaURL) {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": "unknown source"})
		}
		return
	}

	// 旧书架仍保存初次收藏的链接；只有同源原生 ID 证实改址后才走新地址。
	_, mangaURL = s.catalog.Resolve(src.Name(), mangaURL)
	epoch := s.sourceEpoch.Load()
	key := s.resourceKey(src, mangaURL)
	detail, err := s.details.Load(r.Context(), key, 45*time.Second, 18*time.Second, func(ctx context.Context) (detailSnapshot, error) {
		info, chapters, err := sources.FetchDetail(ctx, src, mangaURL)
		if err == nil && len(chapters) == 0 {
			err = sources.ErrChapters
		}
		return detailSnapshot{info, chapters}, err
	})
	if r.Context().Err() != nil {
		return
	}
	if err != nil && (!errors.Is(err, sources.ErrChapters) || (detail.info.Title == "" && detail.info.MangaID == "")) {
		if s.serveKnownDetail(w, src.Name(), mangaURL) {
			return
		}
		if !errors.Is(err, sources.ErrChapters) {
			ownerError(w, http.StatusBadGateway, "无法获取作品信息")
			return
		}
	}
	var workID string
	stale := false
	if s.catalog != nil && s.sourceEpoch.Load() == epoch && detail.info.URL != "" {
		// 只缺章节时保留成功的实时简介和 ID；不得用空目录覆盖已知章节。
		if err != nil {
			detail.chapters = nil
		}
		saveErr := s.catalog.Detail(detail.info, detail.chapters)
		if errors.Is(saveErr, catalog.ErrIdentity) {
			ownerError(w, http.StatusConflict, saveErr.Error())
			return
		}
		s.catalogErr.Store(saveErr != nil)
		if saveErr == nil {
			workID, _ = s.catalog.Resolve(src.Name(), detail.info.URL)
			if err != nil {
				if item, ok := s.catalog.Find(src.Name(), detail.info.URL); ok && len(item.Chapters) > 0 {
					detail.chapters, stale = item.Chapters, true
				}
			}
		}
	}
	// 目录不可用时保留作品信息与换源入口，但不写入缓存。
	if detail.chapters == nil {
		detail.chapters = []sources.Chapter{}
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"info":         detail.info,
		"chapters":     detail.chapters,
		"favorited":    s.shelfURL(src.Name(), mangaURL, true) != "",
		"work_id":      workID,
		"stale":        stale,
		"tags_enabled": s.tags != nil && workID != "",
	})
}

func (s *Server) handleChapterImages(w http.ResponseWriter, r *http.Request) {
	chURL := strings.TrimSpace(r.URL.Query().Get("url"))
	srcName := strings.TrimSpace(r.URL.Query().Get("source"))
	if chURL == "" {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "missing url"})
		return
	}

	src := s.findSource(srcName)
	if src == nil {
		src = s.findSource(chURL)
	}
	if src == nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "unknown source"})
		return
	}

	key := s.resourceKey(src, chURL)
	// 原生 JM 的短清单由适配器合并、缓存；外层不能继续返回已被新清单淘汰的旧键。
	var imgs []string
	var err error
	if src == s.jm && s.jm.IsNative() {
		imgs, err = src.GetChapterImages(r.Context(), chURL)
	} else {
		imgs, err = s.chapters.Load(r.Context(), key, 30*time.Minute, 15*time.Second, func(ctx context.Context) ([]string, error) {
			images, err := src.GetChapterImages(ctx, chURL)
			if errors.Is(err, jm.ErrUnsupported) || errors.Is(err, jm.ErrRejected) {
				return nil, err
			}
			if err != nil || len(images) == 0 {
				return nil, sources.ErrChapters
			}
			for _, raw := range images {
				if strings.TrimSpace(raw) == "" {
					return nil, sources.ErrChapters
				}
			}
			return images, nil
		})
	}
	if errors.Is(err, jm.ErrUnsupported) || errors.Is(err, jm.ErrRejected) {
		jmError(w, err)
		return
	}
	if err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]string{"error": "章节图片列表不可用，请重试"})
		return
	}
	// 对实际页序与来源、章节一起取摘要，清单变化时客户端不得静默恢复到旧页号。
	raw, _ := json.Marshal([]any{src.Name(), chURL, imgs})
	digest := sha256.Sum256(raw)
	writeJSON(w, http.StatusOK, map[string]any{"images": imgs, "manifest": hex.EncodeToString(digest[:])})
}

func (s *Server) handleCrossSource(w http.ResponseWriter, r *http.Request) {
	title := strings.TrimSpace(r.URL.Query().Get("title"))
	current := strings.TrimSpace(r.URL.Query().Get("current_source"))
	if title == "" {
		writeJSON(w, http.StatusOK, []any{})
		return
	}
	nq := normalizeTitle(title)
	ctx, cancel := context.WithTimeout(r.Context(), 6*time.Second)
	defer cancel()

	type match struct {
		Source    string `json:"source"`
		Title     string `json:"title"`
		URL       string `json:"url"`
		Cover     string `json:"cover"`
		LatencyMS int64  `json:"latency_ms"`
	}
	var (
		mu  sync.Mutex
		out []match
		wg  sync.WaitGroup
	)
	for _, src := range s.sources {
		if strings.EqualFold(src.Name(), current) {
			continue
		}
		wg.Add(1)
		go func(sc sources.Source) {
			defer wg.Done()
			st := time.Now()
			hits, err := sc.Search(ctx, title)
			if err != nil || len(hits) == 0 {
				return
			}
			for _, h := range hits {
				nh := normalizeTitle(h.Title)
				if nh == nq || (len(nq) >= 4 && (strings.Contains(nh, nq) || strings.Contains(nq, nh))) {
					mu.Lock()
					out = append(out, match{
						Source:    sc.Name(),
						Title:     h.Title,
						URL:       h.URL,
						Cover:     h.Cover,
						LatencyMS: time.Since(st).Milliseconds(),
					})
					mu.Unlock()
					return
				}
			}
		}(src)
	}
	wg.Wait()
	if out == nil {
		out = []match{}
	}
	writeJSON(w, http.StatusOK, out)
}

func (s *Server) handleImgProxy(w http.ResponseWriter, r *http.Request) {
	rawURL := strings.TrimSpace(r.URL.Query().Get("url"))
	srcName := strings.TrimSpace(r.URL.Query().Get("source"))
	if rawURL == "" {
		http.Error(w, "missing url", http.StatusBadRequest)
		return
	}

	src := s.findSource(srcName)
	if src == nil && strings.EqualFold(srcName, "JMComic") {
		http.Error(w, "JM disabled", http.StatusServiceUnavailable)
		return
	}
	if src == nil {
		src = s.findSource(rawURL)
	}
	ctx, cancel := context.WithTimeout(r.Context(), 18*time.Second)
	defer cancel()
	reader := r.URL.Query().Get("reader") == "1"
	data, ct, err := s.image(ctx, src, rawURL, !reader, reader)
	if err != nil {
		http.Error(w, "failed to fetch image", http.StatusBadGateway)
		return
	}
	if ct == "" {
		ct = "image/jpeg"
	}
	w.Header().Set("Content-Type", ct)
	w.Header().Set("Cache-Control", "private, no-store")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(data)
}

func (s *Server) handleImgPrefetch(w http.ResponseWriter, r *http.Request) {
	var body struct {
		URLs   []string `json:"urls"`
		Source string   `json:"source"`
	}
	if err := decodeJSON(r, &body); err != nil || len(body.URLs) == 0 {
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "queued": 0})
		return
	}
	src := s.findSource(body.Source)
	if src == nil && strings.EqualFold(body.Source, "JMComic") {
		ownerError(w, http.StatusServiceUnavailable, "JM 未启用")
		return
	}
	// 仅限制预读提示，不限制章节实际页数。新版等候模式随翻章或离开页面取消。
	urls := body.URLs[:min(16, len(body.URLs))]
	warm := func(parent context.Context) {
		ctx, cancel := context.WithTimeout(parent, 18*time.Second)
		defer cancel()
		var group sync.WaitGroup
		for _, raw := range urls {
			if strings.TrimSpace(raw) != "" {
				group.Go(func() { s.warmImage(ctx, src, raw, false) })
			}
		}
		group.Wait()
	}
	if r.URL.Query().Get("wait") == "1" {
		warm(r.Context())
	} else {
		go warm(context.Background())
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "queued": len(urls)})
}
