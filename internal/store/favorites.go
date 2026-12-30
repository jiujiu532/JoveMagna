package store

import (
	"encoding/json"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"
)

var DefaultGroups = []string{"追更中", "待看", "已看完"}

type DownloadHistory struct {
	LastChapter string   `json:"last_chapter"`
	Chapters    []string `json:"chapters"`
	LastUpdated string   `json:"last_updated"`
	LastVersion string   `json:"last_version"`
}

type FavoriteItem struct {
	Title           string           `json:"title"`
	URL             string           `json:"url"`
	Cover           string           `json:"cover"`
	Source          string           `json:"source"`
	Group           string           `json:"group"`
	AddedAt         string           `json:"added_at"`
	DownloadHistory *DownloadHistory `json:"download_history,omitempty"`
}

type DownloadLogEntry struct {
	Time        string `json:"time"`
	MangaTitle  string `json:"manga_title"`
	Source      string `json:"source"`
	FromChapter string `json:"from_chapter"`
	ToChapter   string `json:"to_chapter"`
	Count       int    `json:"count"`
	Type        string `json:"type"`
}

type ReadingLogEntry struct {
	Time         string `json:"time"`
	MangaTitle   string `json:"manga_title"`
	MangaURL     string `json:"manga_url"`
	Cover        string `json:"cover"`
	Source       string `json:"source"`
	ChapterTitle string `json:"chapter_title"`
	ChapterURL   string `json:"chapter_url"`
	ChapterIndex int    `json:"chapter_index"`
	Version      string `json:"version,omitempty"`
	Page         int    `json:"page"`
	TotalPages   int    `json:"total_pages"`
}

type favoritesFile struct {
	Groups      []string           `json:"groups"`
	Items       []FavoriteItem     `json:"items"`
	UpdateLog   []map[string]any   `json:"update_log"`
	DownloadLog []DownloadLogEntry `json:"download_log"`
	ReadingLog  []ReadingLogEntry  `json:"reading_log"`
}

type FavoritesStore struct {
	// 启动装配时可注入只读身份查询。未启用个人目录时以来源与原始链接判重。
	WorkKey func(source, raw string) string
	mu      sync.RWMutex
	dir     string
	file    string
	data    favoritesFile
	loadErr error // 旧书架损坏时保留原件，禁止新进度或导入用空数据覆盖。
}

func NewFavoritesStore(dir string) *FavoritesStore {
	s := &FavoritesStore{
		dir:  dir,
		file: filepath.Join(dir, "favorites.json"),
		data: favoritesFile{
			Groups:      append([]string(nil), DefaultGroups...),
			Items:       []FavoriteItem{},
			UpdateLog:   []map[string]any{},
			DownloadLog: []DownloadLogEntry{},
			ReadingLog:  []ReadingLogEntry{},
		},
	}
	s.Load()
	return s
}

func (s *FavoritesStore) Load() {
	s.mu.Lock()
	defer s.mu.Unlock()
	raw, err := os.ReadFile(s.file)
	if err != nil {
		if !os.IsNotExist(err) {
			s.loadErr = err
		}
		return
	}
	var saved favoritesFile
	if err := json.Unmarshal(raw, &saved); err != nil {
		s.loadErr = err
		return
	}
	s.loadErr = nil
	if len(saved.Groups) == 0 {
		saved.Groups = append([]string(nil), DefaultGroups...)
	}
	if saved.Items == nil {
		saved.Items = []FavoriteItem{}
	}
	if saved.UpdateLog == nil {
		saved.UpdateLog = []map[string]any{}
	}
	if saved.DownloadLog == nil {
		saved.DownloadLog = []DownloadLogEntry{}
	}
	if saved.ReadingLog == nil {
		saved.ReadingLog = []ReadingLogEntry{}
	}
	s.data = saved
}

func (s *FavoritesStore) saveLocked() error {
	if s.loadErr != nil {
		return s.loadErr
	}
	if err := os.MkdirAll(s.dir, 0o700); err != nil {
		return err
	}
	raw, err := json.MarshalIndent(s.data, "", "  ")
	if err != nil {
		return err
	}
	tmp, err := os.CreateTemp(s.dir, ".favorites-*.tmp")
	if err != nil {
		return err
	}
	if _, err = tmp.Write(raw); err == nil {
		err = tmp.Close()
	} else {
		_ = tmp.Close()
	}
	if err == nil {
		err = os.Rename(tmp.Name(), s.file)
	}
	if err != nil {
		_ = os.Remove(tmp.Name())
	}
	return err
}

func (s *FavoritesStore) GetGroups() []string {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return append([]string(nil), s.data.Groups...)
}

func (s *FavoritesStore) AddGroup(name string) {
	name = strings.TrimSpace(name)
	if name == "" {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, g := range s.data.Groups {
		if g == name {
			return
		}
	}
	s.data.Groups = append(s.data.Groups, name)
	_ = s.saveLocked()
}

func (s *FavoritesStore) RemoveGroup(name string) {
	for _, dg := range DefaultGroups {
		if dg == name {
			return
		}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	next := make([]string, 0, len(s.data.Groups))
	for _, g := range s.data.Groups {
		if g != name {
			next = append(next, g)
		}
	}
	s.data.Groups = next
	for i := range s.data.Items {
		if s.data.Items[i].Group == name {
			s.data.Items[i].Group = DefaultGroups[0]
		}
	}
	_ = s.saveLocked()
}

func (s *FavoritesStore) GetAll(group string) []FavoriteItem {
	s.mu.RLock()
	defer s.mu.RUnlock()
	out := make([]FavoriteItem, 0, len(s.data.Items))
	for _, item := range s.data.Items {
		if group == "" || group == "All" || item.Group == group {
			// 下载完成回调可能与追更检查和 JSON 编码并行，不能返回可变历史指针。
			if item.DownloadHistory != nil {
				h := *item.DownloadHistory
				h.Chapters = append([]string(nil), h.Chapters...)
				item.DownloadHistory = &h
			}
			out = append(out, item)
		}
	}
	return out
}

func (s *FavoritesStore) Count() int {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return len(s.data.Items)
}

func (s *FavoritesStore) IsFavorited(rawURL string) bool {
	s.mu.RLock()
	defer s.mu.RUnlock()
	for _, item := range s.data.Items {
		if item.URL == rawURL {
			return true
		}
	}
	return false
}

func (s *FavoritesStore) Add(title, rawURL, cover, sourceName, group string) {
	s.AddMany([]FavoriteItem{{Title: title, URL: rawURL, Cover: cover, Source: sourceName}}, group)
}

// Identity 同时用于导入预览和锁内复核，避免确认时和普通收藏采用两套规则。
func (s *FavoritesStore) Identity(source, raw string) string {
	if s != nil && s.WorkKey != nil {
		return s.WorkKey(source, raw)
	}
	return source + "\x00" + raw
}

type AddManyResult struct {
	Added   int `json:"added"`
	Skipped int `json:"skipped"`
	Failed  int `json:"failed"`
}

func (s *FavoritesStore) AddMany(items []FavoriteItem, group string) AddManyResult {
	if group == "" {
		group = DefaultGroups[0]
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	works := make(map[string]bool, len(s.data.Items))
	for _, it := range s.data.Items {
		works[s.Identity(it.Source, it.URL)] = true
	}
	res := AddManyResult{}
	changed := false
	now := time.Now().Format("2006-01-02 15:04")
	for _, it := range items {
		u := strings.TrimSpace(it.URL)
		if u == "" {
			res.Failed++
			continue
		}
		id := s.Identity(it.Source, u)
		if works[id] {
			res.Skipped++
			continue
		}
		t := strings.TrimSpace(it.Title)
		if t == "" {
			t = u
		}
		s.data.Items = append(s.data.Items, FavoriteItem{
			Title:   t,
			URL:     u,
			Cover:   it.Cover,
			Source:  it.Source,
			Group:   group,
			AddedAt: now,
		})
		works[id] = true
		res.Added++
		changed = true
	}
	if changed && s.saveLocked() != nil {
		s.data.Items = s.data.Items[:len(s.data.Items)-res.Added]
		res.Failed += res.Added
		res.Added = 0
	}
	return res
}

func (s *FavoritesStore) Remove(source, rawURL string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	next := make([]FavoriteItem, 0, len(s.data.Items))
	for _, it := range s.data.Items {
		if it.Source != source || it.URL != rawURL {
			next = append(next, it)
		}
	}
	previous := s.data.Items
	s.data.Items = next
	if err := s.saveLocked(); err != nil {
		s.data.Items = previous
		return err
	}
	return nil
}

func (s *FavoritesStore) UpdateGroup(source, rawURL, group string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	for i := range s.data.Items {
		if s.data.Items[i].Source == source && s.data.Items[i].URL == rawURL {
			previous := s.data.Items[i].Group
			s.data.Items[i].Group = group
			if err := s.saveLocked(); err != nil {
				s.data.Items[i].Group = previous
				return err
			}
			break
		}
	}
	return nil
}

var numRe = regexp.MustCompile(`^[\d.]+$`)

func (s *FavoritesStore) UpdateDownloadHistory(rawURL, chapterNum string, isRaw bool) {
	s.UpdateDownloadHistoryFor("", rawURL, chapterNum, isRaw)
}

func (s *FavoritesStore) UpdateDownloadHistoryFor(source, rawURL, chapterNum string, isRaw bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	for i := range s.data.Items {
		if s.data.Items[i].URL != rawURL || (source != "" && s.data.Items[i].Source != source) {
			continue
		}
		if s.data.Items[i].DownloadHistory == nil {
			s.data.Items[i].DownloadHistory = &DownloadHistory{Chapters: []string{}}
		}
		h := s.data.Items[i].DownloadHistory
		found := false
		for _, c := range h.Chapters {
			if c == chapterNum {
				found = true
				break
			}
		}
		if !found {
			h.Chapters = append(h.Chapters, chapterNum)
		}
		maxVal := -1.0
		best := chapterNum
		for _, c := range h.Chapters {
			if numRe.MatchString(c) {
				if f, err := strconv.ParseFloat(c, 64); err == nil && f > maxVal {
					maxVal = f
					best = c
				}
			}
		}
		h.LastChapter = best
		if isRaw {
			h.LastVersion = "raw"
		} else {
			h.LastVersion = "translated"
		}
		h.LastUpdated = time.Now().Format("2006-01-02 15:04")
		_ = s.saveLocked()
		return
	}
}

func (s *FavoritesStore) AddDownloadLog(entry DownloadLogEntry) {
	if entry.Time == "" {
		entry.Time = time.Now().Format("2006-01-02 15:04:05")
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	s.data.DownloadLog = append([]DownloadLogEntry{entry}, s.data.DownloadLog...)
	if len(s.data.DownloadLog) > 300 {
		s.data.DownloadLog = s.data.DownloadLog[:300]
	}
	_ = s.saveLocked()
}

func (s *FavoritesStore) GetDownloadLog() []DownloadLogEntry {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return append([]DownloadLogEntry{}, s.data.DownloadLog...)
}

func (s *FavoritesStore) ClearDownloadLog() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.data.DownloadLog = []DownloadLogEntry{}
	_ = s.saveLocked()
}

func (s *FavoritesStore) AddReadingLog(entry ReadingLogEntry) {
	if entry.Time == "" {
		entry.Time = time.Now().Format("2006-01-02 15:04")
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	next := make([]ReadingLogEntry, 0, len(s.data.ReadingLog)+1)
	next = append(next, entry)
	for _, it := range s.data.ReadingLog {
		if it.MangaURL != entry.MangaURL || it.Source != entry.Source {
			next = append(next, it)
		}
		if len(next) >= 100 {
			break
		}
	}
	s.data.ReadingLog = next
	_ = s.saveLocked()
}

func (s *FavoritesStore) GetReadingLog() []ReadingLogEntry {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return append([]ReadingLogEntry{}, s.data.ReadingLog...)
}

func (s *FavoritesStore) ClearReadingLog() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.data.ReadingLog = []ReadingLogEntry{}
	_ = s.saveLocked()
}

type DiskStats struct {
	MangaCount int     `json:"manga_count"`
	TotalBytes int64   `json:"total_bytes"`
	SizeMB     float64 `json:"size_mb"`
	Favorites  int     `json:"favorites"`
}

func (s *FavoritesStore) BuildStats(downloadDir string) DiskStats {
	stats := DiskStats{
		Favorites: s.Count(),
	}
	entries, err := os.ReadDir(downloadDir)
	if err != nil {
		return stats
	}
	for _, e := range entries {
		if !e.IsDir() {
			continue
		}
		stats.MangaCount++
		_ = filepath.WalkDir(filepath.Join(downloadDir, e.Name()), func(p string, d os.DirEntry, err error) error {
			if err != nil || d.IsDir() {
				return nil
			}
			if info, err := d.Info(); err == nil {
				stats.TotalBytes += info.Size()
			}
			return nil
		})
	}
	stats.SizeMB = float64(stats.TotalBytes) / (1024 * 1024)
	return stats
}
