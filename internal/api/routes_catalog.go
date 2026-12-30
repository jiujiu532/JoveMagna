package api

import (
	"context"
	"log"
	"net/http"
	"slices"
	"strconv"
	"strings"
	"time"

	"jovecomic/internal/catalog"
	"jovecomic/internal/jm"
	"jovecomic/internal/progress"
	"jovecomic/internal/sources"
	"jovecomic/internal/store"
	"jovecomic/internal/tags"
)

// openPlatform 只在已初始化的私人站点调用。新数据分开保存，损坏时保留原件，其他业务可继续用。
func (s *Server) openPlatform(opts Options) {
	dir := s.cfg.Dir()
	var err error
	if opts.JMNative == nil {
		s.jm, err = jm.NewWithKey(opts.JMProvider, opts.JMProviderKey)
	} else if opts.JMNative.IsNative() && opts.JMProvider == "" && opts.JMProviderKey == "" {
		s.jm = opts.JMNative
	} else {
		err = jm.ErrInvalid
	}
	if err != nil {
		log.Print("JM 配置无效，JM 已停用")
		s.jm, _ = jm.New("")
	}
	if s.engine != nil {
		s.engine.SetJMImageAuthorizer(s.jm.AuthorizeMedia)
		if s.jm.IsNative() {
			s.engine.SetJMImageReader(s.jm.ReadMedia)
		} else {
			s.engine.SetJMImageReader(nil)
		}
	}
	if s.jm.Enabled() {
		s.sources = append(s.sources, s.jm)
	}
	if s.progress, err = progress.Open(dir); err != nil {
		s.progress = nil
		log.Print("无法读取续读进度，已保留原文件，暂停跨端同步")
	}
	if opts.NoCatalog {
		return
	}
	if s.catalog, err = catalog.Open(dir); err != nil {
		s.catalog = nil
		log.Print("无法读取个人目录，已保留原文件，继续使用实时搜索")
		return
	}
	if s.tags, err = tags.Open(dir); err != nil {
		s.tags = nil
		log.Print("无法读取标签校对记录，已保留原文件")
	}
	if s.tags != nil {
		s.tags.AlternateIDs = s.catalog.AlternateIDs
		s.catalog.HasAnnotations = s.tags.HasAnnotations
	}
	s.favs.WorkKey = s.shelfKey
	s.seedCatalog()
}

func (s *Server) seedCatalog() {
	if s.catalog == nil || s.favs == nil {
		return
	}
	var cards []sources.MangaCard
	add := func(title, raw, cover, source string) {
		if source == "" {
			if src := s.findSource(raw); src != nil {
				source = src.Name()
			}
		}
		if id, _ := s.catalog.Resolve(source, raw); id == "" {
			cards = append(cards, sources.MangaCard{Title: title, URL: raw, Cover: cover, Source: source})
		}
	}
	for _, item := range s.favs.GetAll("") {
		add(item.Title, item.URL, item.Cover, item.Source)
	}
	for _, item := range s.favs.GetReadingLog() {
		add(item.MangaTitle, item.MangaURL, item.Cover, item.Source)
	}
	s.rememberCards(cards)
}

func (s *Server) rememberCards(cards []sources.MangaCard) {
	if s.catalog != nil && len(cards) != 0 {
		s.catalogErr.Store(s.catalog.Remember(cards) != nil)
	}
}

// 保持本地首帧位置不动，同一条目可以被远端的新封面或标题补全。同名的不同来源不能互相覆盖。
func (s *Server) mergeLocal(local []sources.MangaCard, frame browseSnapshot) browseSnapshot {
	if s.catalog == nil || len(local) == 0 {
		return frame
	}
	type identity struct{ source, url string }
	indices := make(map[identity]int, len(local))
	result := slices.Clone(local)
	for i, card := range result {
		indices[identity{card.Source, card.URL}] = i
	}
	for _, card := range frame.Items {
		_, card.URL = s.catalog.Resolve(card.Source, card.URL)
		key := identity{card.Source, card.URL}
		if i, ok := indices[key]; ok {
			if card.Title != "" {
				result[i].Title = card.Title
			}
			if card.Cover != "" {
				result[i].Cover = card.Cover
			}
			if card.Genres != "" {
				result[i].Genres = card.Genres
			}
			continue
		}
		indices[key] = len(result)
		result = append(result, card)
	}
	frame.Items, frame.LocalCount = result, len(local)
	return frame
}

// 失联时只展示已收录的元数据和最近一次有效目录；不把目录记录说成有本地正文。
func (s *Server) serveKnownDetail(w http.ResponseWriter, source, raw string) bool {
	if s.catalog == nil || source == "" {
		return false
	}
	item, ok := s.catalog.Find(source, raw)
	if !ok {
		return false
	}
	info := item.Info
	info.Title, info.Source, info.URL = item.Title, item.Source, item.URL
	info.Cover, info.Genres = item.Cover, item.Genres
	if info.Source == "JMComic" && !s.jm.MediaEnabled() {
		info.MediaDisabled = true
	}
	chapters := item.Chapters
	if chapters == nil {
		chapters = []sources.Chapter{}
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"work_id": item.WorkID, "info": info, "chapters": chapters, "stale": true, "tags_enabled": s.tags != nil,
		"favorited": s.shelfURL(source, raw, true) != "",
	})
	return true
}

type catalogCard struct {
	sources.MangaCard
	WorkID       string    `json:"work_id"`
	UpdatedAt    time.Time `json:"updated_at"`
	Tags         []string  `json:"tags"`
	ChapterCount int       `json:"chapter_count"`
	Favorited    bool      `json:"favorited"`
}

func (s *Server) handleCatalog(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query()
	limit, _ := strconv.Atoi(q.Get("limit"))
	if limit <= 0 || limit > 500 {
		limit = 100
	}
	offset, _ := strconv.Atoi(q.Get("offset"))
	offset = max(offset, 0)
	filter := tags.Normalize(strings.TrimSpace(q.Get("tag")))
	source := strings.TrimSpace(q.Get("source"))
	items := []catalogCard{}
	labels := []string{}
	total := 0
	if s.catalog != nil {
		favorites := s.shelfKeys()
		seen := make(map[string]bool)
		for _, item := range s.catalog.Cards(strings.TrimSpace(q.Get("q")), source, 0) {
			if r.Context().Err() != nil {
				return
			}
			fav := favorites[s.shelfKey(item.Source, item.URL)]
			if q.Get("favorited") == "1" && !fav {
				continue
			}
			var words []string
			if s.tags != nil {
				words = s.tags.Labels(item.WorkID, item.Genres)
			}
			if words == nil {
				words = []string{}
			}
			matched := filter == ""
			for _, label := range words {
				if !seen[label] {
					labels = append(labels, label)
					seen[label] = true
				}
				if strings.EqualFold(tags.Normalize(label), filter) {
					matched = true
				}
			}
			if !matched {
				continue
			}
			if total >= offset && len(items) < limit {
				items = append(items, catalogCard{item.MangaCard, item.WorkID, item.UpdatedAt, words, item.ChapterCount, fav})
			}
			total++
		}
		slices.Sort(labels)
	}
	var cached, saved int64
	if s.imgCache != nil {
		_, cached = s.imgCache.Stats()
	}
	if s.cfg != nil && s.favs != nil {
		// 快速筛选不要每个键击都扫描整棵下载目录。
		root := s.cfg.Get().DownloadDir
		stats, _ := s.diskStats.Load(r.Context(), root, time.Minute, 15*time.Second, func(context.Context) (store.DiskStats, error) {
			return s.favs.BuildStats(root), nil
		})
		saved = stats.TotalBytes
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"enabled": s.catalog != nil, "items": items, "tags": labels, "total": total,
		"cache_bytes": cached, "download_bytes": saved, "write_failed": s.catalogErr.Load(),
	})
}
