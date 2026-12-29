package mobilecore

import (
	"cmp"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"math"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

const (
	maxDiskCacheBytes     = 120 << 20 // 120 MiB 有界磁盘图片缓存
	maxHistoryItems       = 500       // 阅读历史时间线上限 500 条事件
	maxLegacyHistoryBooks = 200       // 兼容 history.json 按书去重上限 200 本
)

// LocalStore 管理私有目录内的书架、历史、精确锚点、设置、离线元数据与图片缓存。
type LocalStore struct {
	root string
	mu   sync.RWMutex

	shelf         map[string]ShelfEntry
	shelfReadOnly bool
	shelfView     *librarySnapshot
	checks        *libraryCheckIndex
	checking      map[*libraryTarget]struct{}

	history          map[string]HistoryEntry
	timeline         []HistoryEntry
	timelineReadOnly bool
	anchors          map[string]ReadingAnchor
	readerBooks      map[string]bool // 已由阅读会话接管，旧写入口不能再绕过确认或序号校验。

	searchHistory         []SearchHistoryItem
	searchHistoryReadOnly bool

	bookPrefs         map[string]BookReaderPrefs
	bookPrefsReadOnly bool

	imageFavorites         []ImageFavorite
	imageFavoritesReadOnly bool

	readLater         map[string]ReadLaterEntry
	readLaterReadOnly bool

	searchShortcuts         []SearchShortcut
	searchShortcutsReadOnly bool

	keywordBlocks         []KeywordBlockRule
	keywordBlocksReadOnly bool

	// 设置按自身的修订串行提交，不阻塞书架、历史和进度读写。
	settingsMu       sync.RWMutex
	settings         AppSettings
	settingsReadOnly bool
	downloadWifiOnly atomic.Bool
	applyProxy       func(mode, host string, port int)
	onSourceDisabled func(string)
	onWifiOnlyChange func(bool)
}

func NewLocalStore(root string) (*LocalStore, error) {
	if root == "" {
		return nil, fmt.Errorf("empty data directory")
	}
	for _, sub := range []string{"", "progress", "meta", "cache", "downloads", "covers", "image_favorites"} {
		if err := os.MkdirAll(filepath.Join(root, sub), 0o755); err != nil {
			return nil, err
		}
	}
	s := &LocalStore{
		root:            root,
		settings:        AppSettings{}.withDefaults(),
		shelf:           map[string]ShelfEntry{},
		history:         map[string]HistoryEntry{},
		timeline:        []HistoryEntry{},
		anchors:         map[string]ReadingAnchor{},
		readerBooks:     make(map[string]bool),
		searchHistory:   []SearchHistoryItem{},
		bookPrefs:       map[string]BookReaderPrefs{},
		imageFavorites:  []ImageFavorite{},
		readLater:       map[string]ReadLaterEntry{},
		searchShortcuts: []SearchShortcut{},
		keywordBlocks:   []KeywordBlockRule{},
	}
	s.loadAll()
	return s, nil
}

func (s *LocalStore) Root() string { return s.root }

func (s *LocalStore) loadAll() {
	s.loadSettings()

	// 保留旧版数组格式；损坏、重复或身份矛盾的书架不能被后续操作覆盖。
	var shelfList []ShelfEntry
	err := readJSONFile(filepath.Join(s.root, "shelf.json"), &shelfList)
	if !errors.Is(err, os.ErrNotExist) {
		s.shelfReadOnly = err != nil || shelfList == nil
		for _, item := range shelfList {
			if _, duplicate := s.shelf[item.BookKey]; duplicate || !validShelfIdentity(item) {
				s.shelfReadOnly = true
				continue
			}
			item.Categories = normalizeShelfCategories(item.Categories, item.Category)
			item.Category = item.Categories[0]
			item.UnviewedAddedCount = 0
			item.NewlyAddedCount = 0
			item.DownloadedChapters = 0
			item.UnreadCount = nil
			item.Anchor = nil
			s.shelf[item.BookKey] = item
		}
	}

	var histList []HistoryEntry
	legacyHistPath := filepath.Join(s.root, "history.json")
	_, legacyStatErr := os.Stat(legacyHistPath)
	hasLegacyHist := legacyStatErr == nil
	if readJSONFile(legacyHistPath, &histList) == nil {
		for _, item := range histList {
			if item.BookKey != "" {
				s.history[item.BookKey] = item
			}
		}
	}

	entries, err := os.ReadDir(filepath.Join(s.root, "progress"))
	if err == nil {
		for _, e := range entries {
			if e.IsDir() || filepath.Ext(e.Name()) != ".json" {
				continue
			}
			var record progressRecord
			if readJSONFile(filepath.Join(s.root, "progress", e.Name()), &record) == nil && record.BookKey != "" {
				s.applyProgressLocked(record)
			}
		}
	}
	s.loadTimelineLocked(hasLegacyHist)
	s.loadSearchHistoryLocked()
	s.loadBookPrefsLocked()
	s.loadImageFavoritesLocked()
	s.loadReadLaterLocked()
	s.loadSearchShortcutsLocked()
	s.loadKeywordBlocksLocked()
}

// 与 Dart AppSettings 保持一致。仅缺失分类时补默认值，显式空列表表示清空。
func (cfg AppSettings) withDefaults() AppSettings {
	cfg.SchemaVersion = 1
	// 旧整包接口沿用未知主题和代理模式的回退行为，补丁及磁盘原件则严格校验。
	if !slices.Contains(settingsThemeModes, cfg.ThemeMode) {
		cfg.ThemeMode = "system"
	}
	if !slices.Contains(settingsProxyModes, cfg.ProxyMode) {
		cfg.ProxyMode = "none"
	}
	if cfg.DisabledSources == nil {
		cfg.DisabledSources = map[string]bool{}
	}
	cfg.ReaderBg = cmp.Or(cfg.ReaderBg, "auto")
	if cfg.ShowPageIndicator == nil {
		cfg.ShowPageIndicator = new(bool)
	}
	cfg.TapZoneMode = cmp.Or(cfg.TapZoneMode, "edge")
	cfg.OrientationLock = cmp.Or(cfg.OrientationLock, "auto")
	cfg.ColorFilter = cmp.Or(cfg.ColorFilter, "none")
	if cfg.KeepScreenOn == nil {
		keep := true
		cfg.KeepScreenOn = &keep
	}
	if cfg.AutoDetectLayout == nil {
		autoLayout := true
		cfg.AutoDetectLayout = &autoLayout
	}
	if cfg.TranslateTags == nil {
		translate := true
		cfg.TranslateTags = &translate
	}
	if cfg.ShowShelfQuickBar == nil {
		quickBar := true
		cfg.ShowShelfQuickBar = &quickBar
	}
	cfg.ShelfColumns = cmp.Or(cfg.ShelfColumns, 3)
	cfg.ShelfViewMode = cmp.Or(cfg.ShelfViewMode, "compact")
	cfg.ShelfSortBy = cmp.Or(cfg.ShelfSortBy, "recent")
	if cfg.ShelfCategories == nil {
		cfg.ShelfCategories = []string{"默认", "追更中", "已完结"}
	}
	return cfg
}

func (cfg AppSettings) clone() AppSettings {
	cfg.DisabledSources = maps.Clone(cfg.DisabledSources)
	cfg.ShelfCategories = slices.Clone(cfg.ShelfCategories)
	if cfg.ShowPageIndicator != nil {
		show := *cfg.ShowPageIndicator
		cfg.ShowPageIndicator = &show
	}
	if cfg.KeepScreenOn != nil {
		keep := *cfg.KeepScreenOn
		cfg.KeepScreenOn = &keep
	}
	if cfg.AutoDetectLayout != nil {
		autoLayout := *cfg.AutoDetectLayout
		cfg.AutoDetectLayout = &autoLayout
	}
	if cfg.TranslateTags != nil {
		translate := *cfg.TranslateTags
		cfg.TranslateTags = &translate
	}
	if cfg.ShowShelfQuickBar != nil {
		quickBar := *cfg.ShowShelfQuickBar
		cfg.ShowShelfQuickBar = &quickBar
	}
	return cfg
}

func (s *LocalStore) loadSettings() {
	raw, err := os.ReadFile(filepath.Join(s.root, "settings.json"))
	if errors.Is(err, os.ErrNotExist) {
		return
	}
	cfg := s.settings.clone()
	cfg.SchemaVersion = 0 // 版本必须来自原件，不能从默认值推断。
	if err != nil || cfg.decodeSettings(raw, false) != nil {
		s.settingsReadOnly = true
		return
	}
	// 旧设置页曾允许保留未填完的代理。仅在内存中停用，不能因此丢失禁源和分类。
	if cfg.Revision == 0 && (cfg.ProxyMode == "http" || cfg.ProxyMode == "socks5") &&
		(strings.TrimSpace(cfg.ProxyHost) == "" || cfg.ProxyPort < 1 || cfg.ProxyPort > 65535) {
		cfg.ProxyMode, cfg.ProxyPort = "none", 0
	}
	if !cfg.valid() {
		s.settingsReadOnly = true
		return
	}
	s.settings = cfg
	s.downloadWifiOnly.Store(cfg.DownloadWifiOnly)
}

func (s *LocalStore) Settings() AppSettings {
	s.settingsMu.RLock()
	defer s.settingsMu.RUnlock()
	return s.settings.clone()
}

func (s *LocalStore) SaveSettings(next AppSettings) error {
	_, err := s.replaceSettings(next)
	return err
}

func (s *LocalStore) replaceSettings(next AppSettings) (AppSettings, error) {
	return s.updateSettings(func(cfg *AppSettings) error {
		*cfg = next.withDefaults().clone()
		return nil
	})
}

func (s *LocalStore) IsSourceDisabled(sourceID string) bool {
	s.settingsMu.RLock()
	defer s.settingsMu.RUnlock()
	return s.settings.DisabledSources[sourceID]
}

func (s *LocalStore) SetSourceEnabled(sourceID string, enabled bool) (AppSettings, error) {
	return s.updateSettings(func(cfg *AppSettings) error {
		if enabled {
			delete(cfg.DisabledSources, sourceID)
		} else {
			cfg.DisabledSources[sourceID] = true
		}
		return nil
	})
}

// 整包写、偏好补丁、来源开关共用一条提交路径。代理也在锁内发布，避免迟到的旧值生效。
func (s *LocalStore) updateSettings(change func(*AppSettings) error) (AppSettings, error) {
	s.settingsMu.Lock()
	defer s.settingsMu.Unlock()
	prev := s.settings
	if s.settingsReadOnly || prev.Revision == math.MaxInt {
		return AppSettings{}, errors.New("设置文件异常或版本不兼容，已保留原件")
	}
	next := prev.clone()
	if err := change(&next); err != nil {
		return prev.clone(), err
	}
	next.Revision = prev.Revision + 1
	if !next.valid() {
		return AppSettings{}, errInvalidSettings
	}
	if err := s.persistSettings(next); err != nil {
		return AppSettings{}, errors.New("设置保存失败，请重试")
	}
	if s.applyProxy != nil && (prev.ProxyMode != next.ProxyMode || prev.ProxyHost != next.ProxyHost || prev.ProxyPort != next.ProxyPort) {
		s.applyProxy(next.ProxyMode, next.ProxyHost, next.ProxyPort)
	}
	s.settings = next
	s.downloadWifiOnly.Store(next.DownloadWifiOnly)
	if prev.DownloadWifiOnly != next.DownloadWifiOnly && s.onWifiOnlyChange != nil {
		s.onWifiOnlyChange(next.DownloadWifiOnly)
	}
	if !maps.Equal(prev.DisabledSources, next.DisabledSources) {
		// 整包和逐项设置都在落盘成功后中断对应请求，锁序为 settingsMu → 请求锁或下载任务锁。
		if s.onSourceDisabled != nil {
			for id, disabled := range next.DisabledSources {
				if disabled && !prev.DisabledSources[id] {
					s.onSourceDisabled(id)
				}
			}
		}
		// 只在开关落盘成功后取消在途检查；两把锁始终先 settingsMu 再 mu。
		s.mu.Lock()
		for target := range s.checking {
			if next.DisabledSources[target.sourceID] {
				target.cancel()
			}
		}
		s.mu.Unlock()
	}
	return next.clone(), nil
}

// 不沿用缓存写入的删旧重试：替换失败时只能清理本次的临时文件。
func (s *LocalStore) persistSettings(next AppSettings) error {
	tmp, err := os.CreateTemp(s.root, ".settings-*.tmp")
	if err != nil {
		return err
	}
	enc := json.NewEncoder(tmp)
	enc.SetIndent("", "  ")
	if err = enc.Encode(next); err == nil {
		err = tmp.Sync()
	}
	if closeErr := tmp.Close(); err == nil {
		err = closeErr
	}
	if err == nil {
		err = os.Rename(tmp.Name(), filepath.Join(s.root, "settings.json"))
	}
	if err != nil {
		_ = os.Remove(tmp.Name())
	}
	return err
}

func (s *LocalStore) ListShelf() []ShelfEntry {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.listShelfLocked()
}

func (s *LocalStore) listShelfLocked() []ShelfEntry {
	out := make([]ShelfEntry, 0, len(s.shelf))
	for _, entry := range s.shelf {
		entry.Authors = slices.Clone(entry.Authors)
		entry.Tags = slices.Clone(entry.Tags)
		entry.Categories = normalizeShelfCategories(entry.Categories, entry.Category)
		entry.Category = entry.Categories[0]
		if a, ok := s.anchors[entry.BookKey]; ok {
			cp := a
			entry.Anchor = &cp
		}
		if coverURL := s.activeCustomCoverURLLocked(entry.BookKey); coverURL != "" {
			entry.CoverURL = coverURL
		}
		out = append(out, entry)
	}
	sort.Slice(out, func(i, j int) bool {
		ti := out[i].AddedAtMs
		if out[i].Anchor != nil && out[i].Anchor.UpdatedAtMs > ti {
			ti = out[i].Anchor.UpdatedAtMs
		}
		tj := out[j].AddedAtMs
		if out[j].Anchor != nil && out[j].Anchor.UpdatedAtMs > tj {
			tj = out[j].Anchor.UpdatedAtMs
		}
		if ti != tj {
			return ti > tj
		}
		if out[i].Title != out[j].Title {
			return out[i].Title < out[j].Title
		}
		return out[i].BookKey < out[j].BookKey
	})
	return out
}

func (s *LocalStore) GetShelfEntry(bookKey string) (ShelfEntry, bool) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	item, ok := s.shelf[bookKey]
	if ok {
		item.Authors = slices.Clone(item.Authors)
		item.Tags = slices.Clone(item.Tags)
		item.Categories = normalizeShelfCategories(item.Categories, item.Category)
		item.Category = item.Categories[0]
	}
	return item, ok
}

func validShelfIdentity(entry ShelfEntry) bool {
	return validCatalogBook(entry.SourceID, entry.BookID) && entry.BookKey == BookKey(entry.SourceID, entry.BookID)
}

func (s *LocalStore) UpsertShelf(entry ShelfEntry) error {
	if entry.BookKey == "" {
		entry.BookKey = BookKey(entry.SourceID, entry.BookID)
	}
	if !validShelfIdentity(entry) {
		return errLibraryInvalid
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if isCustomCoverURL(entry.CoverURL) {
		if existing, ok := s.shelf[entry.BookKey]; ok && !isCustomCoverURL(existing.CoverURL) && existing.CoverURL != "" {
			entry.CoverURL = existing.CoverURL
		} else if meta, mErr := s.readBookMeta(entry.BookKey); mErr == nil && !isCustomCoverURL(meta.CoverURL) && meta.CoverURL != "" {
			entry.CoverURL = meta.CoverURL
		} else {
			entry.CoverURL = ""
		}
	}
	if existing, ok := s.shelf[entry.BookKey]; ok {
		// 旧接口只提交书目信息和分类，不能重置单独设置的追更开关、多分类与自动下载。
		entry.Following = existing.Following
		entry.AddedAtMs = existing.AddedAtMs
		if !entry.AutoDownload {
			entry.AutoDownload = existing.AutoDownload
		}
		if len(entry.Categories) > 0 {
			entry.Categories = normalizeShelfCategories(entry.Categories, entry.Category)
		} else {
			existingCats := normalizeShelfCategories(existing.Categories, existing.Category)
			cleanCat := strings.TrimSpace(entry.Category)
			if cleanCat == "" || cleanCat == existingCats[0] {
				entry.Categories = existingCats
			} else {
				entry.Categories = []string{cleanCat}
			}
		}
		entry.Category = entry.Categories[0]
	} else {
		entry.Categories = normalizeShelfCategories(entry.Categories, entry.Category)
		entry.Category = entry.Categories[0]
	}
	entry.AddedAtMs = cmp.Or(entry.AddedAtMs, time.Now().UnixMilli())
	entry.DefaultMode = cmp.Or(entry.DefaultMode, DefaultReadingModeForSource(entry.SourceID))
	entry.Authors, entry.Tags = slices.Clone(entry.Authors), slices.Clone(entry.Tags)
	entry.Anchor, entry.UnreadCount = nil, nil
	entry.DownloadedChapters, entry.NewlyAddedCount, entry.UnviewedAddedCount = 0, 0, 0
	next := maps.Clone(s.shelf)
	next[entry.BookKey] = entry
	return s.commitShelfLocked(next)
}

func (s *LocalStore) RemoveShelf(bookKey string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	next := maps.Clone(s.shelf)
	delete(next, bookKey)
	return s.commitShelfLocked(next)
}

func (s *LocalStore) commitShelfLocked(next map[string]ShelfEntry) error {
	if s.shelfReadOnly {
		return errLibraryStorage
	}
	list := make([]ShelfEntry, 0, len(next))
	for _, key := range slices.Sorted(maps.Keys(next)) {
		item := next[key]
		item.Categories = normalizeShelfCategories(item.Categories, item.Category)
		item.Category = item.Categories[0]
		item.Authors = slices.Clone(item.Authors)
		item.Tags = slices.Clone(item.Tags)
		item.Anchor = nil
		item.UnreadCount = nil
		item.DownloadedChapters = 0
		item.NewlyAddedCount = 0
		item.UnviewedAddedCount = 0
		next[key] = item
		list = append(list, item)
	}
	if err := writeJSONAtomic(filepath.Join(s.root, "shelf.json"), list); err != nil {
		return errLibraryStorage
	}
	s.shelf, s.shelfView = next, nil
	for target := range s.checking {
		if !next[target.key].Following {
			target.cancel()
		}
	}
	return nil
}

func (s *LocalStore) GetAnchor(bookKey string) (*ReadingAnchor, bool) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	a, ok := s.anchors[bookKey]
	if !ok {
		return nil, false
	}
	cp := a
	return &cp, true
}

// 锚点保持原有顶层结构。书目信息与位置一次提交，历史列表只是兼容旧端的有界索引。
type progressRecord struct {
	ReadingAnchor
	Title       string `json:"title,omitempty"`
	CoverURL    string `json:"coverUrl,omitempty"`
	AltCoverURL string `json:"altCoverUrl,omitempty"`
}

func (s *LocalStore) applyProgressLocked(record progressRecord) {
	a := record.ReadingAnchor
	s.anchors[a.BookKey] = a
	if record.Title == "" {
		if old, ok := s.history[a.BookKey]; ok && old.SourceID == a.SourceID && old.BookID == a.BookID && old.Title != "" {
			record.Title, record.CoverURL, record.AltCoverURL = old.Title, old.CoverURL, old.AltCoverURL
		} else if shelfItem, ok := s.shelf[a.BookKey]; ok && shelfItem.SourceID == a.SourceID && shelfItem.BookID == a.BookID && shelfItem.Title != "" && validStoredAnchor(a.BookKey, a) {
			record.Title, record.CoverURL, record.AltCoverURL = shelfItem.Title, shelfItem.CoverURL, shelfItem.AltCoverURL
		} else {
			return
		}
	}
	mode := cmp.Or(a.ReadingMode, DefaultReadingModeForSource(a.SourceID))
	s.history[a.BookKey] = HistoryEntry{
		EventID:     makeHistoryEventID(a, a.UpdatedAtMs),
		ReadAtMs:    a.UpdatedAtMs,
		BookKey:     a.BookKey,
		SourceID:    a.SourceID,
		BookID:      a.BookID,
		Anchor:      a,
		DefaultMode: mode,
		Title:       record.Title,
		CoverURL:    record.CoverURL,
		AltCoverURL: record.AltCoverURL,
	}
}

func (s *LocalStore) SaveProgress(anchor ReadingAnchor, title, coverURL, altCoverURL string) error {
	if anchor.BookKey == "" {
		anchor.BookKey = BookKey(anchor.SourceID, anchor.BookID)
	}
	if anchor.SchemaVersion > 1 || anchor.ManifestRevision != "" {
		return errLibraryConflict
	}
	anchor.SchemaVersion = 1
	if anchor.RelativeOffset < 0 {
		anchor.RelativeOffset = 0
	} else if anchor.RelativeOffset > 1 {
		anchor.RelativeOffset = 1
	}
	if anchor.ViewportAnchor <= 0 || anchor.ViewportAnchor > 1 {
		anchor.ViewportAnchor = 0.5
	}
	if anchor.UpdatedAtMs == 0 {
		anchor.UpdatedAtMs = time.Now().UnixMilli()
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	if s.readerBooks[anchor.BookKey] || s.anchors[anchor.BookKey].SchemaVersion > 1 {
		return errLibraryConflict
	}
	if err := s.checkProgressLocked(anchor.BookKey); err != nil {
		return err
	}
	return s.saveProgressLocked(anchor, title, coverURL, altCoverURL)
}

// 兼容写与会话写只共用原子发布，不共用版本或写入资格。
func (s *LocalStore) saveProgressLocked(anchor ReadingAnchor, title, coverURL, altCoverURL string) error {
	title = strings.TrimSpace(title)
	if title == "" {
		title, coverURL, altCoverURL = s.resolveBookDisplayLocked(anchor)
		title = strings.TrimSpace(title)
	}
	record := progressRecord{anchor, title, coverURL, altCoverURL}
	anchorPath := filepath.Join(s.root, "progress", StableHash(anchor.BookKey)+".json")
	if err := writeJSONAtomic(anchorPath, record); err != nil {
		return err
	}
	s.anchors[anchor.BookKey] = anchor
	if title != "" {
		// 主记录已提交。即使历史时间线或兼容索引写失败，重开仍能保持权威位置不丢失。
		s.recordTimelineEventLocked(anchor, title, coverURL, altCoverURL)
		_ = s.persistHistoryIndexesLocked()
	}
	return nil
}

func (s *LocalStore) ListHistory() []HistoryEntry {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.cloneTimelineLocked()
}

// SaveBookMeta 缓存作品详情快照，保证断网或来源暂时失效时书架作品仍可打开目录与离线章节。
func (s *LocalStore) SaveBookMeta(detail MangaDetail) error {
	cp := detail
	cp.Anchor = nil
	cp.ReaderPrefs = nil
	if isCustomCoverURL(cp.CoverURL) {
		if prev, err := s.readBookMeta(detail.BookKey); err == nil && !isCustomCoverURL(prev.CoverURL) {
			cp.CoverURL = prev.CoverURL
		} else {
			cp.CoverURL = ""
		}
	}
	return writeJSONAtomic(filepath.Join(s.root, "meta", StableHash(detail.BookKey)+".json"), cp)
}

func (s *LocalStore) readBookMeta(bookKey string) (MangaDetail, error) {
	var d MangaDetail
	err := readJSONFile(filepath.Join(s.root, "meta", StableHash(bookKey)+".json"), &d)
	return d, err
}

func (s *LocalStore) LoadBookMeta(bookKey string) (MangaDetail, bool) {
	d, err := s.readBookMeta(bookKey)
	if err != nil || d.BookKey == "" {
		return MangaDetail{}, false
	}
	return d, true
}

func (s *LocalStore) ReadDiskCache(key string) ([]byte, bool) {
	p := filepath.Join(s.root, "cache", StableHash(key)+".bin")
	data, err := os.ReadFile(p)
	if err != nil || len(data) == 0 {
		return nil, false
	}
	return data, true
}

func (s *LocalStore) WriteDiskCache(key string, data []byte) {
	if len(data) == 0 || len(data) > 20<<20 {
		return
	}
	p := filepath.Join(s.root, "cache", StableHash(key)+".bin")
	_ = writeBytesAtomic(p, data)
	go s.trimDiskCache()
}

func (s *LocalStore) CacheBytes() int64 {
	return dirSize(filepath.Join(s.root, "cache"))
}

func (s *LocalStore) ClearDiskCache() error {
	cacheDir := filepath.Join(s.root, "cache")
	entries, err := os.ReadDir(cacheDir)
	if err != nil {
		return err
	}
	for _, e := range entries {
		_ = os.RemoveAll(filepath.Join(cacheDir, e.Name()))
	}
	return nil
}

func (s *LocalStore) trimDiskCache() {
	cacheDir := filepath.Join(s.root, "cache")
	entries, err := os.ReadDir(cacheDir)
	if err != nil {
		return
	}
	type fileInfo struct {
		path string
		size int64
		mod  time.Time
	}
	var files []fileInfo
	var total int64
	for _, e := range entries {
		if e.IsDir() {
			continue
		}
		info, err := e.Info()
		if err != nil {
			continue
		}
		total += info.Size()
		files = append(files, fileInfo{
			path: filepath.Join(cacheDir, e.Name()),
			size: info.Size(),
			mod:  info.ModTime(),
		})
	}
	if total <= maxDiskCacheBytes {
		return
	}
	sort.Slice(files, func(i, j int) bool { return files[i].mod.Before(files[j].mod) })
	for _, f := range files {
		if total <= maxDiskCacheBytes*3/4 {
			break
		}
		if os.Remove(f.path) == nil {
			total -= f.size
		}
	}
}

func readJSONFile(path string, target any) error {
	raw, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	return json.Unmarshal(raw, target)
}

func writeJSONAtomic(path string, value any) error {
	data, err := json.MarshalIndent(value, "", "  ")
	if err != nil {
		return err
	}
	data = append(data, '\n')
	return writeBytesAtomic(path, data)
}

func writeBytesAtomic(path string, data []byte) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, ".tmp-*")
	if err != nil {
		return err
	}
	tmpPath := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpPath)
		}
	}()
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	// 替换失败时保留上次成功的原件，不能删旧再试。
	// Windows 下高频连续替换同一普通可写文件时，防病毒扫描可能短暂持有共享读句柄，仅对原位 Rename 微退避重试。
	err = os.Rename(tmpPath, path)
	if err != nil && errors.Is(err, os.ErrPermission) {
		if info, statErr := os.Stat(path); statErr == nil && info.Mode().IsRegular() && info.Mode().Perm()&0o200 != 0 {
			for attempt := range 4 {
				time.Sleep(time.Duration(attempt+1) * 5 * time.Millisecond)
				if err = os.Rename(tmpPath, path); err == nil || !errors.Is(err, os.ErrPermission) {
					break
				}
			}
		}
	}
	if err != nil {
		return err
	}
	cleanup = false
	return nil
}

func dirSize(root string) int64 {
	var total int64
	_ = filepath.WalkDir(root, func(_ string, d os.DirEntry, err error) error {
		if err != nil || d.IsDir() {
			return nil
		}
		if info, err := d.Info(); err == nil {
			total += info.Size()
		}
		return nil
	})
	return total
}
