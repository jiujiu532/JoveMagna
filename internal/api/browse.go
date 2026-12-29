package api

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"time"

	"jovecomic/internal/sources"
)

type browseQuery struct {
	kind    string
	source  string
	keyword string
	page    int
}

type browseSnapshot struct {
	Items      []sources.MangaCard `json:"items"`
	Completed  int                 `json:"completed"`
	Total      int                 `json:"total"`
	Failed     int                 `json:"failed"`
	Done       bool                `json:"done"`
	LocalCount int                 `json:"local_count,omitempty"`
}

func (s *Server) serveBrowse(w http.ResponseWriter, r *http.Request, q browseQuery) {
	var send func(browseSnapshot) error
	if r.URL.Query().Get("stream") == "1" {
		w.Header().Set("Content-Type", "application/x-ndjson")
		w.Header().Set("Cache-Control", "private, no-store")
		w.Header().Set("X-Accel-Buffering", "no")
		enc := json.NewEncoder(w)
		controller := http.NewResponseController(w)
		send = func(snapshot browseSnapshot) error {
			if err := r.Context().Err(); err != nil {
				return err
			}
			if err := enc.Encode(snapshot); err != nil {
				return err
			}
			err := controller.Flush()
			if errors.Is(err, http.ErrNotSupported) {
				return nil
			}
			return err
		}
	}

	// 旧数组仍按原来源聚合；流式搜索先返回已有记录，再按来源与完整地址去重合入。
	epoch := s.sourceEpoch.Load()
	var local []sources.MangaCard
	progress := send
	if send != nil && q.kind == "search" && q.keyword != "" && s.catalog != nil {
		for _, entry := range s.catalog.Cards(q.keyword, q.source, 100) {
			local = append(local, entry.MangaCard)
		}
		if len(local) > 0 {
			total := len(s.sources)
			if q.source != "" {
				total = 1
			}
			if total > 0 && send(browseSnapshot{Items: local, Total: total, LocalCount: len(local)}) != nil {
				return
			}
			progress = func(frame browseSnapshot) error { return send(s.mergeLocal(local, frame)) }
		}
	}
	final := s.fetchBrowse(r.Context(), q, progress)
	if !final.Done || r.Context().Err() != nil {
		return
	}
	if send != nil {
		_ = send(s.mergeLocal(local, final))
	} else {
		writeJSON(w, http.StatusOK, final.Items)
	}
	if s.sourceEpoch.Load() == epoch {
		s.rememberCards(final.Items)
	}
}

func (s *Server) fetchBrowse(parent context.Context, q browseQuery, progress func(browseSnapshot) error) browseSnapshot {
	if parent.Err() != nil {
		return browseSnapshot{}
	}
	if q.kind == "search" {
		if q.keyword == "" {
			return browseSnapshot{Items: []sources.MangaCard{}, Done: true}
		}
		s.cfg.AddSearchHistory(q.keyword)
	}

	targets := s.sources
	timeout := 8 * time.Second
	if src := s.findSource(q.source); src != nil {
		targets = []sources.Source{src}
	} else if q.source != "" {
		// 已收录的来源可能暂时停用；不能把限定来源的查询悄悄发给所有站点。
		return browseSnapshot{Items: []sources.MangaCard{}, Total: 1, Completed: 1, Failed: 1, Done: true}
	} else if q.kind == "search" {
		timeout = 5 * time.Second
	}

	var cacheKey string
	var dedupe bool
	if q.kind != "search" {
		dedupe = q.source == "" && s.cfg.Get().ListingDedupe
		cacheKey = fmt.Sprintf("%d:%s:%s:%d:%t", s.sourceEpoch.Load(), q.kind, q.source, q.page, dedupe)
		s.listMu.RLock()
		ent, ok := s.listCache[cacheKey]
		s.listMu.RUnlock()
		if ok && time.Since(ent.createdAt) < 5*time.Minute {
			return browseSnapshot{Items: ent.items, Completed: len(targets), Total: len(targets), Done: true}
		}
	}

	ctx, cancel := context.WithTimeout(parent, timeout)
	defer cancel()
	final := q.collect(ctx, targets, dedupe, progress)
	// 先发布完整缓存，再发送终帧；部分结果仅供本次请求展示。
	if cacheKey != "" && final.Done && final.Failed == 0 && len(final.Items) > 0 && ctx.Err() == nil {
		s.listMu.Lock()
		if s.listCache == nil {
			s.listCache = make(map[string]listingCacheEntry)
		}
		if len(s.listCache) >= 128 {
			var oldest string
			for k, entry := range s.listCache {
				if oldest == "" || entry.createdAt.Before(s.listCache[oldest].createdAt) {
					oldest = k
				}
			}
			delete(s.listCache, oldest)
		}
		s.listCache[cacheKey] = listingCacheEntry{items: final.Items, createdAt: time.Now()}
		s.listMu.Unlock()
	}
	return final
}

func (q browseQuery) collect(ctx context.Context, targets []sources.Source, dedupe bool, progress func(browseSnapshot) error) browseSnapshot {
	type result struct {
		index int
		items []sources.MangaCard
		err   error
	}
	// 每个来源只发送一次。客户端中止后，即使来源迟返也不会阻塞在发送上。
	results := make(chan result, len(targets))
	for i, src := range targets {
		go func() {
			r := result{index: i}
			switch q.kind {
			case "search":
				r.items, r.err = src.Search(ctx, q.keyword)
			case "popular":
				r.items, r.err = src.GetPopular(ctx, q.page)
			default:
				r.items, r.err = src.GetLatest(ctx, q.page)
			}
			results <- r
		}()
	}

	var hits []sources.MangaCard
	batches := make([][]sources.MangaCard, len(targets))
	items := func() []sources.MangaCard {
		if q.kind == "search" {
			return rankSearch(q.keyword, hits)
		}
		return mergeListing(batches, dedupe)
	}
	snapshot := browseSnapshot{Total: len(targets)}
	for snapshot.Completed < snapshot.Total {
		var r result
		select {
		case r = <-results:
		case <-ctx.Done():
			if ctx.Err() == context.Canceled {
				return browseSnapshot{}
			}
			// 超时时仍接纳已经排队的结果，未返回的来源计作失败。
			select {
			case r = <-results:
			default:
				snapshot.Failed += snapshot.Total - snapshot.Completed
				snapshot.Completed = snapshot.Total
				continue
			}
		}
		snapshot.Completed++
		if r.err != nil {
			// 有些适配器已拿到部分卡片，补充请求才失败：保留可见结果，禁止缓存。
			snapshot.Failed++
			if !errors.Is(r.err, sources.ErrPartialListing) {
				r.items = nil
			}
		}
		if q.kind == "search" {
			hits = append(hits, r.items...)
		} else {
			batches[r.index] = r.items
		}
		if progress != nil && snapshot.Completed < snapshot.Total {
			snapshot.Items = items()
			if progress(snapshot) != nil {
				return browseSnapshot{}
			}
		}
	}
	snapshot.Items = items()
	snapshot.Done = true
	return snapshot
}
