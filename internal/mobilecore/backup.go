package mobilecore

import (
	"bytes"
	"cmp"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"math"
	"net/http"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"sync"
	"time"
	"unicode/utf8"
)

const (
	maxBackupPayloadBytes   = 16 << 20 // 16 MiB
	backupFormatName        = "jovecomic.backup"
	backupSchemaVersion     = 1
	backupExportCoreVersion = currentCoreVersion
	maxBackupPreviews       = 4
	backupPreviewTTL        = 30 * time.Minute
)

type backupChapterMarks struct {
	SchemaVersion int                       `json:"schemaVersion,omitempty"`
	BookKey       string                    `json:"bookKey"`
	Revision      uint64                    `json:"revision"`
	Entries       map[string]ChapterSummary `json:"entries"`
}

type backupDocument struct {
	Format                string                     `json:"format"`
	SchemaVersion         int                        `json:"schemaVersion"`
	ExportedAtMs          int64                      `json:"exportedAtMs"`
	CoreVersion           string                     `json:"coreVersion"`
	Settings              *AppSettings               `json:"settings,omitempty"`
	Shelf                 []ShelfEntry               `json:"shelf"`
	Progress              []progressRecord           `json:"progress"`
	ChapterMarks          []backupChapterMarks       `json:"chapterMarks"`
	HistoryTimeline       []HistoryEntry             `json:"historyTimeline"`
	SearchHistory         []SearchHistoryItem        `json:"searchHistory"`
	BookPrefs             map[string]BookReaderPrefs `json:"bookPrefs,omitempty"`
	ImageFavorites        []ImageFavorite            `json:"imageFavorites,omitempty"`
	ReadLater             []ReadLaterEntry           `json:"readLater,omitempty"`
	SearchShortcuts       []SearchShortcut           `json:"searchShortcuts,omitempty"`
	KeywordBlocks         []KeywordBlockRule         `json:"keywordBlocks,omitempty"`
	UpdatesLastViewedAtMs int64                      `json:"updatesLastViewedAtMs,omitempty"`
}

type parsedBackup struct {
	exportedAtMs          int64
	coreVersion           string
	settings              *AppSettings
	shelf                 []ShelfEntry
	progress              []progressRecord
	chapterMarks          []backupChapterMarks
	historyTimeline       []HistoryEntry
	searchHistory         []SearchHistoryItem
	bookPrefs             map[string]BookReaderPrefs
	imageFavorites        []ImageFavorite
	readLater             []ReadLaterEntry
	searchShortcuts       []SearchShortcut
	keywordBlocks         []KeywordBlockRule
	updatesLastViewedAtMs int64
	hasUpdatesLastViewed  bool
}

type cachedBackupPreview struct {
	preview   BackupPreview
	parsed    parsedBackup
	expiresAt time.Time
}

type backupManager struct {
	mu       sync.Mutex
	previews []cachedBackupPreview
}

func (m *backupManager) close() {
	m.mu.Lock()
	m.previews = nil
	m.mu.Unlock()
}

func (m *backupManager) put(preview BackupPreview, parsed parsedBackup, now time.Time) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.pruneLocked(now)
	m.previews = append(m.previews, cachedBackupPreview{
		preview:   preview,
		parsed:    parsed,
		expiresAt: now.Add(backupPreviewTTL),
	})
	if len(m.previews) > maxBackupPreviews {
		m.previews = slices.Clone(m.previews[len(m.previews)-maxBackupPreviews:])
	}
}

func (m *backupManager) lookup(previewID, digest string, now time.Time) (parsedBackup, bool) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.pruneLocked(now)
	for i := len(m.previews) - 1; i >= 0; i-- {
		item := m.previews[i]
		if item.preview.PreviewID == previewID &&
			subtle.ConstantTimeCompare([]byte(item.preview.Digest), []byte(digest)) == 1 {
			return item.parsed, true
		}
	}
	return parsedBackup{}, false
}

func (m *backupManager) pruneLocked(now time.Time) {
	m.previews = slices.DeleteFunc(m.previews, func(c cachedBackupPreview) bool {
		return now.After(c.expiresAt)
	})
}

func (s *Server) registerBackupRoutes(mux *http.ServeMux) {
	mux.HandleFunc("GET /v1/backup/export", func(w http.ResponseWriter, r *http.Request) {
		raw, err := s.svc.ExportBackup()
		if err != nil {
			writeLibraryError(w, err)
			return
		}
		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		w.Header().Set("Cache-Control", "no-store")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(raw)
	})
	mux.HandleFunc("POST /v1/backup/preview", func(w http.ResponseWriter, r *http.Request) {
		raw, err := io.ReadAll(io.LimitReader(r.Body, maxBackupPayloadBytes+1))
		if err != nil || len(raw) == 0 || len(raw) > maxBackupPayloadBytes {
			writeLibraryError(w, errLibraryInvalid)
			return
		}
		preview, err := s.svc.PreviewBackup(raw)
		if err != nil {
			writeLibraryError(w, err)
			return
		}
		writeJSON(w, http.StatusOK, preview)
	})
	mux.HandleFunc("POST /v1/backup/apply", func(w http.ResponseWriter, r *http.Request) {
		var req BackupApplyRequest
		dec := json.NewDecoder(io.LimitReader(r.Body, 64<<10))
		dec.DisallowUnknownFields()
		if err := dec.Decode(&req); err != nil || dec.Decode(new(any)) != io.EOF {
			writeLibraryError(w, errLibraryInvalid)
			return
		}
		res, err := s.svc.ApplyBackup(req)
		if err != nil {
			writeLibraryError(w, err)
			return
		}
		writeJSON(w, http.StatusOK, res)
	})
}

func splitValidBookKey(bookKey string) (sourceID, bookID string, ok bool) {
	src, id, found := strings.Cut(bookKey, "::")
	if !found || !validCatalogBook(src, id) || BookKey(src, id) != bookKey {
		return "", "", false
	}
	return src, id, true
}

func cloneShelfEntryClean(entry ShelfEntry) ShelfEntry {
	entry.Authors = slices.Clone(entry.Authors)
	entry.Tags = slices.Clone(entry.Tags)
	entry.Categories = normalizeShelfCategories(entry.Categories, entry.Category)
	entry.Category = entry.Categories[0]
	entry.DefaultMode = cmp.Or(entry.DefaultMode, DefaultReadingModeForSource(entry.SourceID))
	entry.DownloadedChapters = 0
	entry.UnreadCount = nil
	entry.NewlyAddedCount = 0
	entry.UnviewedAddedCount = 0
	entry.Anchor = nil
	return entry
}

func cleanChapterMarkEntry(ch ChapterSummary) ChapterSummary {
	ch.ReadState = cmp.Or(ch.ReadState, "unread")
	ch.Downloaded = false
	ch.OfflinePages = 0
	ch.Missing = false
	ch.Damaged = false
	return ch
}

func (s *Service) collectExportBookKeys() ([]string, error) {
	keySet := make(map[string]bool)
	catalogDir := filepath.Join(s.store.Root(), "catalog")
	if entries, err := os.ReadDir(catalogDir); err == nil {
		for _, e := range entries {
			if e.IsDir() || filepath.Ext(e.Name()) != ".json" || e.Name() == "unread.json" {
				continue
			}
			var header struct {
				BookKey string `json:"bookKey"`
			}
			if readJSONFile(filepath.Join(catalogDir, e.Name()), &header) != nil {
				return nil, errLibraryStorage
			}
			if _, _, ok := splitValidBookKey(header.BookKey); !ok || e.Name() != StableHash(header.BookKey)+".json" {
				return nil, errLibraryStorage
			}
			keySet[header.BookKey] = true
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, errLibraryStorage
	}

	s.store.mu.RLock()
	for k := range s.store.shelf {
		if _, _, ok := splitValidBookKey(k); ok {
			keySet[k] = true
		}
	}
	for k := range s.store.anchors {
		if _, _, ok := splitValidBookKey(k); ok {
			keySet[k] = true
		}
	}
	s.store.mu.RUnlock()

	return slices.Sorted(maps.Keys(keySet)), nil
}

func (s *Service) ExportBackup() ([]byte, error) {
	bookKeys, err := s.collectExportBookKeys()
	if err != nil {
		return nil, err
	}

	// 全局锁序：book.Mutex (字典序) -> store.settingsMu -> store.mu
	for _, key := range bookKeys {
		b := s.catalog.book(key)
		b.Lock()
		defer b.Unlock()
	}
	s.store.settingsMu.RLock()
	defer s.store.settingsMu.RUnlock()
	s.store.mu.RLock()
	defer s.store.mu.RUnlock()

	if s.store.shelfReadOnly || s.store.settingsReadOnly || s.store.timelineReadOnly || s.store.searchHistoryReadOnly ||
		s.store.bookPrefsReadOnly || s.store.imageFavoritesReadOnly ||
		s.store.readLaterReadOnly || s.store.searchShortcutsReadOnly || s.store.keywordBlocksReadOnly {
		return nil, errLibraryStorage
	}

	cfg := s.store.settings.clone()
	cfg.ProxyMode = "none"
	cfg.ProxyHost = ""
	cfg.ProxyPort = 0
	if cfg.DisabledSources == nil {
		cfg.DisabledSources = map[string]bool{}
	}
	if cfg.ShelfCategories == nil {
		cfg.ShelfCategories = []string{}
	}
	if cfg.ShowPageIndicator == nil {
		cfg.ShowPageIndicator = new(bool)
	}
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

	shelfList := make([]ShelfEntry, 0, len(s.store.shelf))
	for _, key := range slices.Sorted(maps.Keys(s.store.shelf)) {
		shelfList = append(shelfList, cloneShelfEntryClean(s.store.shelf[key]))
	}

	progressList := make([]progressRecord, 0, len(s.store.anchors))
	for _, key := range slices.Sorted(maps.Keys(s.store.anchors)) {
		a := s.store.anchors[key]
		if (a.SchemaVersion != 1 && a.SchemaVersion != 2) || !validStoredAnchor(key, a) {
			continue
		}
		var rec progressRecord
		anchorPath := filepath.Join(s.store.Root(), "progress", StableHash(key)+".json")
		if readJSONFile(anchorPath, &rec) != nil || rec.ReadingAnchor != a {
			rec = progressRecord{ReadingAnchor: a}
		}
		if rec.Title == "" {
			rec.Title, rec.CoverURL, rec.AltCoverURL = s.store.resolveBookDisplayLocked(a)
		}
		progressList = append(progressList, rec)
	}

	marksList := make([]backupChapterMarks, 0)
	for _, key := range bookKeys {
		marksPath := s.marksPath(key)
		if _, statErr := os.Stat(marksPath); errors.Is(statErr, os.ErrNotExist) {
			continue
		}
		m, mErr := s.readMarks(key)
		if mErr != nil {
			return nil, errLibraryStorage
		}
		if len(m.Entries) == 0 {
			continue
		}
		cleaned := make(map[string]ChapterSummary, len(m.Entries))
		for chKey, ch := range m.Entries {
			cleaned[chKey] = cleanChapterMarkEntry(ch)
		}
		marksList = append(marksList, backupChapterMarks{
			SchemaVersion: 1,
			BookKey:       m.BookKey,
			Revision:      m.Revision,
			Entries:       cleaned,
		})
	}

	timeline := s.store.cloneTimelineLocked()
	searchHist := []SearchHistoryItem{}
	if len(s.store.searchHistory) > 0 {
		searchHist = slices.Clone(s.store.searchHistory)
	}

	var exportedBookPrefs map[string]BookReaderPrefs
	if len(s.store.bookPrefs) > 0 {
		exportedBookPrefs = make(map[string]BookReaderPrefs, len(s.store.bookPrefs))
		for key, p := range s.store.bookPrefs {
			cp := p.clone()
			cp.BookKey = key
			if cp.CustomCoverURL != "" && !s.store.hasCustomCoverFile(key) {
				cp.CustomCoverURL = ""
			}
			if !cp.isEmpty() {
				exportedBookPrefs[key] = cp
			}
		}
		if len(exportedBookPrefs) == 0 {
			exportedBookPrefs = nil
		}
	}

	var exportedFavorites []ImageFavorite
	if len(s.store.imageFavorites) > 0 {
		exportedFavorites = make([]ImageFavorite, 0, len(s.store.imageFavorites))
		for _, item := range s.store.imageFavorites {
			hasImg, size := s.store.inspectFavoriteImageFile(item.ID)
			item.HasLocalImage = hasImg
			item.ByteSize = size
			exportedFavorites = append(exportedFavorites, item)
		}
		sortImageFavorites(exportedFavorites)
	}

	var exportedReadLater []ReadLaterEntry
	if len(s.store.readLater) > 0 {
		exportedReadLater = make([]ReadLaterEntry, 0, len(s.store.readLater))
		for _, entry := range s.store.readLater {
			exportedReadLater = append(exportedReadLater, cloneReadLaterEntryClean(entry))
		}
		sortReadLaterEntries(exportedReadLater)
	}

	var exportedShortcuts []SearchShortcut
	if len(s.store.searchShortcuts) > 0 {
		exportedShortcuts = slices.Clone(s.store.searchShortcuts)
		sortSearchShortcuts(exportedShortcuts)
	}

	var exportedBlocks []KeywordBlockRule
	if len(s.store.keywordBlocks) > 0 {
		exportedBlocks = slices.Clone(s.store.keywordBlocks)
		sortKeywordBlocks(exportedBlocks)
	}

	var exportedLastViewed int64
	if s.store.checks != nil {
		exportedLastViewed = s.store.checks.LastViewedAtMs
	} else {
		var diskChecks libraryCheckIndex
		cErr := readJSONFile(s.store.libraryChecksPath(), &diskChecks)
		if cErr == nil {
			if diskChecks.SchemaVersion != 1 || diskChecks.Books == nil || diskChecks.LastViewedAtMs < 0 {
				return nil, errLibraryStorage
			}
			exportedLastViewed = diskChecks.LastViewedAtMs
		} else if !errors.Is(cErr, os.ErrNotExist) {
			return nil, errLibraryStorage
		}
	}

	doc := backupDocument{
		Format:                backupFormatName,
		SchemaVersion:         backupSchemaVersion,
		ExportedAtMs:          time.Now().UnixMilli(),
		CoreVersion:           backupExportCoreVersion,
		Settings:              &cfg,
		Shelf:                 shelfList,
		Progress:              progressList,
		ChapterMarks:          marksList,
		HistoryTimeline:       timeline,
		SearchHistory:         searchHist,
		BookPrefs:             exportedBookPrefs,
		ImageFavorites:        exportedFavorites,
		ReadLater:             exportedReadLater,
		SearchShortcuts:       exportedShortcuts,
		KeywordBlocks:         exportedBlocks,
		UpdatesLastViewedAtMs: exportedLastViewed,
	}

	raw, err := json.MarshalIndent(doc, "", "  ")
	if err != nil {
		return nil, errLibraryStorage
	}
	raw = append(raw, '\n')
	return raw, nil
}

var allowedBackupTopKeys = map[string]bool{
	"format":                true,
	"schemaVersion":         true,
	"exportedAtMs":          true,
	"coreVersion":           true,
	"settings":              true,
	"shelf":                 true,
	"progress":              true,
	"chapterMarks":          true,
	"historyTimeline":       true,
	"searchHistory":         true,
	"bookPrefs":             true,
	"imageFavorites":        true,
	"readLater":             true,
	"searchShortcuts":       true,
	"keywordBlocks":         true,
	"updatesLastViewedAtMs": true,
}

func decodeBackupTopObject(raw []byte) (map[string]json.RawMessage, error) {
	if !utf8.Valid(raw) || !json.Valid(raw) {
		return nil, errLibraryInvalid
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	tok, err := dec.Token()
	if err != nil || tok != json.Delim('{') {
		return nil, errLibraryInvalid
	}
	fields := make(map[string]json.RawMessage)
	for dec.More() {
		kt, err := dec.Token()
		key, ok := kt.(string)
		var val json.RawMessage
		if err != nil || !ok || !allowedBackupTopKeys[key] || fields[key] != nil || dec.Decode(&val) != nil {
			return nil, errLibraryInvalid
		}
		fields[key] = val
	}
	endTok, err := dec.Token()
	if err != nil || endTok != json.Delim('}') {
		return nil, errLibraryInvalid
	}
	if _, trailingErr := dec.Token(); trailingErr != io.EOF {
		return nil, errLibraryInvalid
	}
	if len(fields) == 0 || fields["format"] == nil || fields["schemaVersion"] == nil {
		return nil, errLibraryInvalid
	}
	return fields, nil
}

func isJSONNull(raw json.RawMessage) bool {
	return len(raw) == 0 || bytes.Equal(bytes.TrimSpace(raw), []byte("null"))
}

func parseAndValidateBackup(raw []byte) (parsedBackup, error) {
	if len(raw) == 0 || len(raw) > maxBackupPayloadBytes {
		return parsedBackup{}, errLibraryInvalid
	}
	fields, err := decodeBackupTopObject(raw)
	if err != nil {
		return parsedBackup{}, errLibraryInvalid
	}

	var doc backupDocument
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&doc); err != nil || dec.Decode(new(any)) != io.EOF {
		return parsedBackup{}, errLibraryInvalid
	}
	if doc.Format != backupFormatName || doc.SchemaVersion != backupSchemaVersion || doc.ExportedAtMs < 0 || doc.UpdatesLastViewedAtMs < 0 {
		return parsedBackup{}, errLibraryInvalid
	}

	var out parsedBackup
	out.exportedAtMs = doc.ExportedAtMs
	out.coreVersion = strings.TrimSpace(doc.CoreVersion)
	out.updatesLastViewedAtMs = doc.UpdatesLastViewedAtMs
	out.hasUpdatesLastViewed = !isJSONNull(fields["updatesLastViewedAtMs"])

	if !isJSONNull(fields["settings"]) {
		rawSettings := fields["settings"]
		sFields, sErr := settingsObject(rawSettings)
		if sErr != nil || len(sFields) == 0 {
			return parsedBackup{}, errLibraryInvalid
		}
		cfg := AppSettings{}.withDefaults()
		if sFields["schemaVersion"] != nil {
			cfg.SchemaVersion = 0
		}
		if cfg.decodeSettings(rawSettings, false) != nil {
			return parsedBackup{}, errLibraryInvalid
		}
		if !slices.Contains(settingsProxyModes, cfg.ProxyMode) || cfg.ProxyPort < 0 || cfg.ProxyPort > 65535 {
			return parsedBackup{}, errLibraryInvalid
		}
		// 备份永不导入代理配置，强制脱敏为直连后校验其余全部设置约束。
		cfg.ProxyMode = "none"
		cfg.ProxyHost = ""
		cfg.ProxyPort = 0
		if !cfg.valid() {
			return parsedBackup{}, errLibraryInvalid
		}
		out.settings = &cfg
	}

	seenShelf := make(map[string]bool, len(doc.Shelf))
	out.shelf = make([]ShelfEntry, 0, len(doc.Shelf))
	for _, item := range doc.Shelf {
		if !validShelfIdentity(item) || seenShelf[item.BookKey] ||
			strings.TrimSpace(item.Title) == "" || strings.ContainsRune(item.Title, '\x00') {
			return parsedBackup{}, errLibraryInvalid
		}
		cat := cmp.Or(strings.TrimSpace(item.Category), "默认")
		if strings.ContainsAny(cat, "\x00\r\n") {
			return parsedBackup{}, errLibraryInvalid
		}
		for _, rawCat := range item.Categories {
			if strings.ContainsAny(rawCat, "\x00\r\n") {
				return parsedBackup{}, errLibraryInvalid
			}
		}
		mode := cmp.Or(item.DefaultMode, DefaultReadingModeForSource(item.SourceID))
		if mode != "webtoon" && mode != "paged" {
			return parsedBackup{}, errLibraryInvalid
		}
		item.Categories = normalizeShelfCategories(item.Categories, cat)
		item.Category = item.Categories[0]
		item.DefaultMode = mode
		seenShelf[item.BookKey] = true
		out.shelf = append(out.shelf, cloneShelfEntryClean(item))
	}

	seenProgress := make(map[string]bool, len(doc.Progress))
	out.progress = make([]progressRecord, 0, len(doc.Progress))
	for _, rec := range doc.Progress {
		a := rec.ReadingAnchor
		if seenProgress[a.BookKey] || (a.SchemaVersion != 1 && a.SchemaVersion != 2) ||
			!validStoredAnchor(a.BookKey, a) || strings.ContainsRune(rec.Title, '\x00') {
			return parsedBackup{}, errLibraryInvalid
		}
		seenProgress[a.BookKey] = true
		out.progress = append(out.progress, rec)
	}

	seenMarks := make(map[string]bool, len(doc.ChapterMarks))
	out.chapterMarks = make([]backupChapterMarks, 0, len(doc.ChapterMarks))
	for _, cm := range doc.ChapterMarks {
		if _, _, ok := splitValidBookKey(cm.BookKey); !ok || seenMarks[cm.BookKey] ||
			(cm.SchemaVersion != 0 && cm.SchemaVersion != 1) || cm.Revision == math.MaxUint64 {
			return parsedBackup{}, errLibraryInvalid
		}
		seenMarks[cm.BookKey] = true
		cleanedEntries := make(map[string]ChapterSummary, len(cm.Entries))
		maxEntryRev := uint64(0)
		for chKey, ch := range cm.Entries {
			if chKey != ch.ChapterKey || !validChapterIdentity(cm.BookKey, ch) ||
				ch.MarkRevision >= math.MaxUint64-1 || (cm.Revision > 0 && ch.MarkRevision >= cm.Revision) {
				return parsedBackup{}, errLibraryInvalid
			}
			if ch.MarkRevision > maxEntryRev {
				maxEntryRev = ch.MarkRevision
			}
			state := ch.ReadState
			if state == "" && ch.Bookmarked {
				state = "unread"
			}
			if state != "read" && state != "inProgress" && state != "unread" {
				return parsedBackup{}, errLibraryInvalid
			}
			ch.ReadState = state
			cleanedEntries[chKey] = cleanChapterMarkEntry(ch)
		}
		if len(cleanedEntries) == 0 {
			continue
		}
		out.chapterMarks = append(out.chapterMarks, backupChapterMarks{
			SchemaVersion: 1,
			BookKey:       cm.BookKey,
			Revision:      max(cm.Revision, maxEntryRev+1),
			Entries:       cleanedEntries,
		})
	}

	out.historyTimeline = make([]HistoryEntry, 0, len(doc.HistoryTimeline))
	for _, h := range doc.HistoryTimeline {
		if !validCatalogBook(h.SourceID, h.BookID) || h.BookKey != BookKey(h.SourceID, h.BookID) ||
			strings.TrimSpace(h.Title) == "" || strings.ContainsRune(h.Title, '\x00') {
			return parsedBackup{}, errLibraryInvalid
		}
		if h.Anchor.BookKey == "" {
			h.Anchor.BookKey = h.BookKey
		}
		if h.Anchor.SourceID == "" {
			h.Anchor.SourceID = h.SourceID
		}
		if h.Anchor.BookID == "" {
			h.Anchor.BookID = h.BookID
		}
		if h.Anchor.SchemaVersion == 0 && h.Anchor.ManifestRevision == "" {
			h.Anchor.SchemaVersion = 1
		}
		if (h.Anchor.SchemaVersion != 1 && h.Anchor.SchemaVersion != 2) || !validStoredAnchor(h.BookKey, h.Anchor) {
			return parsedBackup{}, errLibraryInvalid
		}
		h.ReadAtMs = cmp.Or(h.ReadAtMs, h.Anchor.UpdatedAtMs)
		h.DefaultMode = cmp.Or(h.DefaultMode, h.Anchor.ReadingMode, DefaultReadingModeForSource(h.SourceID))
		if h.DefaultMode != "webtoon" && h.DefaultMode != "paged" {
			return parsedBackup{}, errLibraryInvalid
		}
		h.EventID = cmp.Or(strings.TrimSpace(h.EventID), makeHistoryEventID(h.Anchor, h.ReadAtMs))
		out.historyTimeline = append(out.historyTimeline, h)
	}
	out.historyTimeline = normalizeTimelineItems(out.historyTimeline)

	out.searchHistory = make([]SearchHistoryItem, 0, len(doc.SearchHistory))
	for _, sh := range doc.SearchHistory {
		q := strings.TrimSpace(sh.Query)
		k := cmp.Or(strings.TrimSpace(sh.Kind), "search")
		src := strings.TrimSpace(sh.SourceID)
		if q == "" || strings.ContainsAny(q+src, "\x00\r\n") || !slices.Contains(validSearchHistoryKinds, k) {
			return parsedBackup{}, errLibraryInvalid
		}
		out.searchHistory = append(out.searchHistory, SearchHistoryItem{
			Query:       q,
			Kind:        k,
			SourceID:    src,
			UpdatedAtMs: sh.UpdatedAtMs,
		})
	}
	out.searchHistory = normalizeSearchHistoryItems(out.searchHistory)

	if len(doc.BookPrefs) > 0 {
		out.bookPrefs = make(map[string]BookReaderPrefs, len(doc.BookPrefs))
		for key, p := range doc.BookPrefs {
			if _, _, ok := splitValidBookKey(key); !ok || !validBookReaderPrefs(key, p) {
				return parsedBackup{}, errLibraryInvalid
			}
			p.BookKey = key
			if !p.isEmpty() {
				out.bookPrefs[key] = p.clone()
			}
		}
	}

	if len(doc.ImageFavorites) > 0 {
		seenFavs := make(map[string]bool, len(doc.ImageFavorites))
		out.imageFavorites = make([]ImageFavorite, 0, len(doc.ImageFavorites))
		for _, fav := range doc.ImageFavorites {
			if fav.BookKey == "" {
				fav.BookKey = BookKey(fav.SourceID, fav.BookID)
			}
			if !validImageFavoriteItem(fav) {
				return parsedBackup{}, errLibraryInvalid
			}
			expectedID := makeImageFavoriteID(fav.BookKey, fav.EditionKey, fav.ChapterKey, fav.ImageID, fav.RelativeOffset)
			if fav.ID == "" {
				fav.ID = expectedID
			} else if fav.ID != expectedID {
				return parsedBackup{}, errLibraryInvalid
			}
			if seenFavs[fav.ID] {
				return parsedBackup{}, errLibraryInvalid
			}
			seenFavs[fav.ID] = true
			out.imageFavorites = append(out.imageFavorites, fav)
		}
		sortImageFavorites(out.imageFavorites)
	}

	if len(doc.ReadLater) > 0 {
		seenRL := make(map[string]bool, len(doc.ReadLater))
		out.readLater = make([]ReadLaterEntry, 0, len(doc.ReadLater))
		for _, rl := range doc.ReadLater {
			if rl.BookKey == "" {
				rl.BookKey = BookKey(rl.SourceID, rl.BookID)
			}
			if !validReadLaterEntry(rl) || seenRL[rl.BookKey] {
				return parsedBackup{}, errLibraryInvalid
			}
			seenRL[rl.BookKey] = true
			out.readLater = append(out.readLater, cloneReadLaterEntryClean(rl))
		}
		sortReadLaterEntries(out.readLater)
	}

	if len(doc.SearchShortcuts) > 0 {
		if len(doc.SearchShortcuts) > maxSearchShortcuts {
			return parsedBackup{}, errLibraryInvalid
		}
		seenSC := make(map[string]bool, len(doc.SearchShortcuts))
		out.searchShortcuts = make([]SearchShortcut, 0, len(doc.SearchShortcuts))
		for _, item := range doc.SearchShortcuts {
			sc, ok := normalizeAndValidateShortcut(item)
			if !ok {
				return parsedBackup{}, errLibraryInvalid
			}
			expectedID := makeSearchShortcutID(sc.Kind, sc.Query, sc.Period, sc.SourceID)
			if sc.ID == "" {
				sc.ID = expectedID
			} else if sc.ID != expectedID {
				return parsedBackup{}, errLibraryInvalid
			}
			if seenSC[sc.ID] {
				return parsedBackup{}, errLibraryInvalid
			}
			seenSC[sc.ID] = true
			out.searchShortcuts = append(out.searchShortcuts, sc)
		}
		sortSearchShortcuts(out.searchShortcuts)
	}

	if len(doc.KeywordBlocks) > 0 {
		if len(doc.KeywordBlocks) > maxKeywordBlocks {
			return parsedBackup{}, errLibraryInvalid
		}
		seenKB := make(map[string]bool, len(doc.KeywordBlocks))
		out.keywordBlocks = make([]KeywordBlockRule, 0, len(doc.KeywordBlocks))
		for _, item := range doc.KeywordBlocks {
			kb, ok := normalizeAndValidateBlockRule(item)
			if !ok {
				return parsedBackup{}, errLibraryInvalid
			}
			if kb.ID == "" {
				kb.ID = makeKeywordBlockID(kb.MatchType, kb.Scope, kb.Pattern)
			}
			if seenKB[kb.ID] {
				return parsedBackup{}, errLibraryInvalid
			}
			seenKB[kb.ID] = true
			out.keywordBlocks = append(out.keywordBlocks, kb)
		}
		sortKeywordBlocks(out.keywordBlocks)
	}

	return out, nil
}

func (s *Service) PreviewBackup(raw []byte) (BackupPreview, error) {
	parsed, err := parseAndValidateBackup(raw)
	if err != nil {
		return BackupPreview{}, errLibraryInvalid
	}

	sum := sha256.Sum256(raw)
	digest := hex.EncodeToString(sum[:])

	knownSources := map[string]bool{"local": true}
	for _, src := range s.ListSources() {
		knownSources[src.ID] = true
	}

	s.store.mu.RLock()
	localShelf := maps.Clone(s.store.shelf)
	localAnchors := maps.Clone(s.store.anchors)
	s.store.mu.RUnlock()

	unknownSet := make(map[string]bool)
	recordSource := func(sourceID string) {
		sourceID = strings.TrimSpace(sourceID)
		if sourceID != "" && sourceID != "all" && !knownSources[sourceID] {
			unknownSet[sourceID] = true
		}
	}

	var shelfNew, shelfConflicts int
	for _, item := range parsed.shelf {
		recordSource(item.SourceID)
		local, exists := localShelf[item.BookKey]
		if !exists {
			shelfNew++
			continue
		}
		if !slices.Equal(normalizeShelfCategories(local.Categories, local.Category), normalizeShelfCategories(item.Categories, item.Category)) ||
			local.Following != item.Following || local.AutoDownload != item.AutoDownload {
			shelfConflicts++
		}
	}

	var anchorsNewer, anchorsConflicts int
	var hasV1Anchor, hasV2Downgrade bool
	for _, rec := range parsed.progress {
		recordSource(rec.SourceID)
		if rec.SchemaVersion == 1 {
			hasV1Anchor = true
		}
		local, exists := localAnchors[rec.BookKey]
		if !exists {
			anchorsNewer++
			continue
		}
		if local == rec.ReadingAnchor {
			continue
		}
		if local.SchemaVersion == 2 && rec.SchemaVersion < 2 {
			hasV2Downgrade = true
			anchorsConflicts++
			continue
		}
		if local.SchemaVersion <= 2 && rec.UpdatedAtMs > local.UpdatedAtMs {
			anchorsNewer++
		} else {
			anchorsConflicts++
		}
	}

	var bookmarksTotal int
	for _, cm := range parsed.chapterMarks {
		if src, _, ok := splitValidBookKey(cm.BookKey); ok {
			recordSource(src)
		}
		for _, ch := range cm.Entries {
			if ch.Bookmarked {
				bookmarksTotal++
			}
		}
	}
	for _, h := range parsed.historyTimeline {
		recordSource(h.SourceID)
	}
	for _, sh := range parsed.searchHistory {
		recordSource(sh.SourceID)
	}
	for key := range parsed.bookPrefs {
		if src, _, ok := splitValidBookKey(key); ok {
			recordSource(src)
		}
	}
	for _, fav := range parsed.imageFavorites {
		recordSource(fav.SourceID)
	}
	for _, rl := range parsed.readLater {
		recordSource(rl.SourceID)
	}
	for _, sc := range parsed.searchShortcuts {
		recordSource(sc.SourceID)
	}

	unknownSources := slices.Sorted(maps.Keys(unknownSet))
	var warnings []string
	if len(unknownSources) > 0 {
		warnings = append(warnings, fmt.Sprintf("备份包含 %d 个当前未注册的来源（%s），其书架与历史元数据会保留，但无法在线刷新",
			len(unknownSources), strings.Join(unknownSources, "、")))
	}
	if hasV2Downgrade {
		warnings = append(warnings, "备份含旧版（v1）进度锚点且本机同书已有新版（v2）精确锚点，智能合并将保留本机 v2 锚点")
	} else if hasV1Anchor {
		warnings = append(warnings, "备份包含旧版（v1）阅读进度锚点，首次打开对应章节时将进入位置试读确认")
	}
	if shelfConflicts > 0 || anchorsConflicts > 0 {
		warnings = append(warnings, "检测到与本机不一致的书架或进度记录，默认按智能合并无损保留，也可开启冲突以备份覆盖")
	}

	preview := BackupPreview{
		PreviewID:          rand.Text(),
		Digest:             digest,
		SchemaVersion:      backupSchemaVersion,
		ExportedAtMs:       parsed.exportedAtMs,
		CoreVersion:        parsed.coreVersion,
		ShelfTotal:         len(parsed.shelf),
		ShelfNew:           shelfNew,
		ShelfConflicts:     shelfConflicts,
		AnchorsTotal:       len(parsed.progress),
		AnchorsNewer:       anchorsNewer,
		AnchorsConflicts:   anchorsConflicts,
		MarksBooks:         len(parsed.chapterMarks),
		BookmarksTotal:     bookmarksTotal,
		HistoryCount:       len(parsed.historyTimeline),
		SearchHistoryCount: len(parsed.searchHistory),
		HasSettings:        parsed.settings != nil,
		UnknownSources:     unknownSources,
		Warnings:           warnings,
	}

	s.backups.put(preview, parsed, time.Now())
	return preview, nil
}

func readStateRank(state string) int {
	switch state {
	case "read":
		return 2
	case "inProgress":
		return 1
	default:
		return 0
	}
}

func shelfEntryEqualPersisted(a, b ShelfEntry) bool {
	ca, cb := cloneShelfEntryClean(a), cloneShelfEntryClean(b)
	return ca.BookKey == cb.BookKey &&
		ca.SourceID == cb.SourceID &&
		ca.BookID == cb.BookID &&
		ca.Title == cb.Title &&
		ca.CoverURL == cb.CoverURL &&
		ca.AltCoverURL == cb.AltCoverURL &&
		slices.Equal(ca.Authors, cb.Authors) &&
		slices.Equal(ca.Tags, cb.Tags) &&
		ca.DefaultMode == cb.DefaultMode &&
		ca.Category == cb.Category &&
		slices.Equal(ca.Categories, cb.Categories) &&
		ca.AddedAtMs == cb.AddedAtMs &&
		ca.Following == cb.Following &&
		ca.AutoDownload == cb.AutoDownload
}

func appSettingsEqualIgnoringRevision(a, b AppSettings) bool {
	showA := a.ShowPageIndicator != nil && *a.ShowPageIndicator
	showB := b.ShowPageIndicator != nil && *b.ShowPageIndicator
	keepA := a.KeepScreenOn == nil || *a.KeepScreenOn
	keepB := b.KeepScreenOn == nil || *b.KeepScreenOn
	autoLayoutA := a.AutoDetectLayout == nil || *a.AutoDetectLayout
	autoLayoutB := b.AutoDetectLayout == nil || *b.AutoDetectLayout
	translateA := a.TranslateTags == nil || *a.TranslateTags
	translateB := b.TranslateTags == nil || *b.TranslateTags
	quickBarA := a.ShowShelfQuickBar == nil || *a.ShowShelfQuickBar
	quickBarB := b.ShowShelfQuickBar == nil || *b.ShowShelfQuickBar
	return a.SchemaVersion == b.SchemaVersion &&
		a.ThemeMode == b.ThemeMode &&
		maps.Equal(a.DisabledSources, b.DisabledSources) &&
		a.ProxyMode == b.ProxyMode &&
		a.ProxyHost == b.ProxyHost &&
		a.ProxyPort == b.ProxyPort &&
		a.ReaderBg == b.ReaderBg &&
		showA == showB &&
		a.WebtoonPadding == b.WebtoonPadding &&
		a.WebtoonGap == b.WebtoonGap &&
		a.TapZoneMode == b.TapZoneMode &&
		a.OrientationLock == b.OrientationLock &&
		a.DimOverlay == b.DimOverlay &&
		a.ColorFilter == b.ColorFilter &&
		keepA == keepB &&
		a.VolumeKeyPaging == b.VolumeKeyPaging &&
		autoLayoutA == autoLayoutB &&
		a.AutoReadSkipBadSec == b.AutoReadSkipBadSec &&
		translateA == translateB &&
		quickBarA == quickBarB &&
		a.DownloadWifiOnly == b.DownloadWifiOnly &&
		a.AutoDownloadFollowing == b.AutoDownloadFollowing &&
		a.SmartUpdateSkipUnread == b.SmartUpdateSkipUnread &&
		a.SmartUpdateCooldownHours == b.SmartUpdateCooldownHours &&
		a.ShelfColumns == b.ShelfColumns &&
		a.ShelfViewMode == b.ShelfViewMode &&
		a.ShelfSortBy == b.ShelfSortBy &&
		slices.Equal(a.ShelfCategories, b.ShelfCategories)
}

func mergeSettingsForBackup(local, backup AppSettings, mode string, shelf map[string]ShelfEntry) AppSettings {
	next := local.clone()
	defaults := AppSettings{}.withDefaults()
	localShow := local.ShowPageIndicator != nil && *local.ShowPageIndicator
	backupShow := backup.ShowPageIndicator != nil && *backup.ShowPageIndicator
	localKeep := local.KeepScreenOn == nil || *local.KeepScreenOn
	backupKeep := backup.KeepScreenOn == nil || *backup.KeepScreenOn
	localAutoLayout := local.AutoDetectLayout == nil || *local.AutoDetectLayout
	backupAutoLayout := backup.AutoDetectLayout == nil || *backup.AutoDetectLayout
	localTranslate := local.TranslateTags == nil || *local.TranslateTags
	backupTranslate := backup.TranslateTags == nil || *backup.TranslateTags
	localQuickBar := local.ShowShelfQuickBar == nil || *local.ShowShelfQuickBar
	backupQuickBar := backup.ShowShelfQuickBar == nil || *backup.ShowShelfQuickBar

	if mode == "prefer_backup" {
		next.ThemeMode = backup.ThemeMode
		next.ReaderBg = backup.ReaderBg
		show := backupShow
		next.ShowPageIndicator = &show
		next.WebtoonPadding = backup.WebtoonPadding
		next.WebtoonGap = backup.WebtoonGap
		next.TapZoneMode = backup.TapZoneMode
		next.OrientationLock = backup.OrientationLock
		next.DimOverlay = backup.DimOverlay
		next.ColorFilter = backup.ColorFilter
		keep := backupKeep
		next.KeepScreenOn = &keep
		next.VolumeKeyPaging = backup.VolumeKeyPaging
		autoLayout := backupAutoLayout
		next.AutoDetectLayout = &autoLayout
		next.AutoReadSkipBadSec = backup.AutoReadSkipBadSec
		translate := backupTranslate
		next.TranslateTags = &translate
		quickBar := backupQuickBar
		next.ShowShelfQuickBar = &quickBar
		next.DownloadWifiOnly = backup.DownloadWifiOnly
		next.AutoDownloadFollowing = backup.AutoDownloadFollowing
		next.SmartUpdateSkipUnread = backup.SmartUpdateSkipUnread
		next.SmartUpdateCooldownHours = backup.SmartUpdateCooldownHours
		next.ShelfColumns = backup.ShelfColumns
		next.ShelfViewMode = backup.ShelfViewMode
		next.ShelfSortBy = backup.ShelfSortBy
	} else {
		if next.ThemeMode == defaults.ThemeMode && backup.ThemeMode != defaults.ThemeMode {
			next.ThemeMode = backup.ThemeMode
		}
		if next.ReaderBg == defaults.ReaderBg && backup.ReaderBg != defaults.ReaderBg {
			next.ReaderBg = backup.ReaderBg
		}
		if !localShow && backupShow {
			show := true
			next.ShowPageIndicator = &show
		}
		if next.WebtoonPadding == defaults.WebtoonPadding && backup.WebtoonPadding != defaults.WebtoonPadding {
			next.WebtoonPadding = backup.WebtoonPadding
		}
		if !next.WebtoonGap && backup.WebtoonGap {
			next.WebtoonGap = true
		}
		if next.TapZoneMode == defaults.TapZoneMode && backup.TapZoneMode != defaults.TapZoneMode {
			next.TapZoneMode = backup.TapZoneMode
		}
		if next.OrientationLock == defaults.OrientationLock && backup.OrientationLock != defaults.OrientationLock {
			next.OrientationLock = backup.OrientationLock
		}
		if next.DimOverlay == defaults.DimOverlay && backup.DimOverlay != defaults.DimOverlay {
			next.DimOverlay = backup.DimOverlay
		}
		if next.ColorFilter == defaults.ColorFilter && backup.ColorFilter != defaults.ColorFilter {
			next.ColorFilter = backup.ColorFilter
		}
		if localKeep && !backupKeep {
			keep := false
			next.KeepScreenOn = &keep
		} else if next.KeepScreenOn == nil {
			keep := localKeep
			next.KeepScreenOn = &keep
		}
		if !next.VolumeKeyPaging && backup.VolumeKeyPaging {
			next.VolumeKeyPaging = true
		}
		if localAutoLayout && !backupAutoLayout {
			autoLayout := false
			next.AutoDetectLayout = &autoLayout
		} else if next.AutoDetectLayout == nil {
			autoLayout := localAutoLayout
			next.AutoDetectLayout = &autoLayout
		}
		if next.AutoReadSkipBadSec == defaults.AutoReadSkipBadSec && backup.AutoReadSkipBadSec != defaults.AutoReadSkipBadSec {
			next.AutoReadSkipBadSec = backup.AutoReadSkipBadSec
		}
		if localTranslate && !backupTranslate {
			translate := false
			next.TranslateTags = &translate
		} else if next.TranslateTags == nil {
			translate := localTranslate
			next.TranslateTags = &translate
		}
		if localQuickBar && !backupQuickBar {
			quickBar := false
			next.ShowShelfQuickBar = &quickBar
		} else if next.ShowShelfQuickBar == nil {
			quickBar := localQuickBar
			next.ShowShelfQuickBar = &quickBar
		}
		if next.ShelfColumns == defaults.ShelfColumns && backup.ShelfColumns != defaults.ShelfColumns {
			next.ShelfColumns = backup.ShelfColumns
		}
		if next.ShelfViewMode == defaults.ShelfViewMode && backup.ShelfViewMode != defaults.ShelfViewMode {
			next.ShelfViewMode = backup.ShelfViewMode
		}
		if next.ShelfSortBy == defaults.ShelfSortBy && backup.ShelfSortBy != defaults.ShelfSortBy {
			next.ShelfSortBy = backup.ShelfSortBy
		}
		if !next.DownloadWifiOnly && backup.DownloadWifiOnly {
			next.DownloadWifiOnly = true
		}
		if !next.AutoDownloadFollowing && backup.AutoDownloadFollowing {
			next.AutoDownloadFollowing = true
		}
		if !next.SmartUpdateSkipUnread && backup.SmartUpdateSkipUnread {
			next.SmartUpdateSkipUnread = true
		}
		if next.SmartUpdateCooldownHours == defaults.SmartUpdateCooldownHours && backup.SmartUpdateCooldownHours != defaults.SmartUpdateCooldownHours {
			next.SmartUpdateCooldownHours = backup.SmartUpdateCooldownHours
		}
	}

	// 代理与来源开关始终保留本机设置，不被备份清空或意外启用已停用源。
	next.ProxyMode = local.ProxyMode
	next.ProxyHost = local.ProxyHost
	next.ProxyPort = local.ProxyPort
	next.DisabledSources = maps.Clone(local.DisabledSources)
	if next.DisabledSources == nil {
		next.DisabledSources = map[string]bool{}
	}

	// 书架分类取保序并集，并纳入合并后所有在架作品使用的分类，确保本机独有分类绝不丢失。
	var orderedCats []string
	seenCat := make(map[string]bool)
	addCat := func(c string) {
		c = strings.TrimSpace(c)
		if c != "" && !seenCat[c] {
			seenCat[c] = true
			orderedCats = append(orderedCats, c)
		}
	}
	if mode == "prefer_backup" {
		for _, c := range backup.ShelfCategories {
			addCat(c)
		}
		for _, c := range local.ShelfCategories {
			addCat(c)
		}
	} else {
		for _, c := range local.ShelfCategories {
			addCat(c)
		}
		for _, c := range backup.ShelfCategories {
			addCat(c)
		}
	}
	for _, key := range slices.Sorted(maps.Keys(shelf)) {
		entry := shelf[key]
		for _, c := range normalizeShelfCategories(entry.Categories, entry.Category) {
			addCat(c)
		}
	}
	if orderedCats == nil {
		orderedCats = []string{}
	}
	next.ShelfCategories = orderedCats
	return next
}

func mergeTimelinesForBackup(local, incoming []HistoryEntry, mode string) ([]HistoryEntry, int) {
	combined := slices.Clone(local)
	applied := 0
	for _, b := range incoming {
		b.ReadAtMs = entryReadAtMs(b)
		b.EventID = cmp.Or(b.EventID, makeHistoryEventID(b.Anchor, b.ReadAtMs))
		matchIdx := -1
		for i := range combined {
			cur := combined[i]
			if cur.EventID == b.EventID ||
				(cur.BookKey == b.BookKey && sameHistoryChapter(cur.Anchor, b.Anchor) &&
					withinHistoryMergeWindow(entryReadAtMs(cur), b.ReadAtMs)) {
				matchIdx = i
				break
			}
		}
		if matchIdx < 0 {
			combined = append(combined, b)
			applied++
			continue
		}
		cur := combined[matchIdx]
		updated := cur
		if mode == "prefer_backup" {
			updated = b
			updated.CoverURL = cmp.Or(b.CoverURL, cur.CoverURL)
			updated.AltCoverURL = cmp.Or(b.AltCoverURL, cur.AltCoverURL)
		} else if b.ReadAtMs > entryReadAtMs(cur) {
			updated = b
			updated.CoverURL = cmp.Or(b.CoverURL, cur.CoverURL)
			updated.AltCoverURL = cmp.Or(b.AltCoverURL, cur.AltCoverURL)
		} else {
			updated.CoverURL = cmp.Or(cur.CoverURL, b.CoverURL)
			updated.AltCoverURL = cmp.Or(cur.AltCoverURL, b.AltCoverURL)
		}
		if updated != cur {
			combined[matchIdx] = updated
			applied++
		}
	}
	normalized := normalizeTimelineItems(combined)
	if reflect.DeepEqual(local, normalized) {
		return local, 0
	}
	return normalized, applied
}

func mergeSearchHistoryForBackup(local, incoming []SearchHistoryItem, mode string) ([]SearchHistoryItem, bool) {
	type entrySlot struct {
		item  SearchHistoryItem
		order int
	}
	slots := make(map[string]entrySlot, len(local)+len(incoming))
	seq := 0
	for _, item := range local {
		k := searchHistoryKey(cmp.Or(item.Kind, "search"), item.SourceID, item.Query)
		if _, exists := slots[k]; !exists {
			slots[k] = entrySlot{item: item, order: seq}
			seq++
		}
	}
	for _, b := range incoming {
		k := searchHistoryKey(cmp.Or(b.Kind, "search"), b.SourceID, b.Query)
		existing, exists := slots[k]
		if !exists {
			slots[k] = entrySlot{item: b, order: seq}
			seq++
			continue
		}
		if mode == "prefer_backup" {
			slots[k] = entrySlot{item: b, order: existing.order}
		} else if b.UpdatedAtMs > existing.item.UpdatedAtMs {
			merged := existing.item
			merged.UpdatedAtMs = b.UpdatedAtMs
			slots[k] = entrySlot{item: merged, order: existing.order}
		}
	}
	list := make([]entrySlot, 0, len(slots))
	for _, slot := range slots {
		list = append(list, slot)
	}
	slices.SortFunc(list, func(a, b entrySlot) int {
		return cmp.Or(
			cmp.Compare(b.item.UpdatedAtMs, a.item.UpdatedAtMs),
			cmp.Compare(a.order, b.order),
		)
	})
	out := make([]SearchHistoryItem, 0, min(len(list), maxSearchHistoryItems))
	for _, slot := range list {
		out = append(out, slot.item)
		if len(out) >= maxSearchHistoryItems {
			break
		}
	}
	if slices.Equal(local, out) {
		return local, false
	}
	return out, true
}

func mergeBookPrefsForBackup(store *LocalStore, local, incoming map[string]BookReaderPrefs, mode string) (map[string]BookReaderPrefs, bool, bool) {
	if len(incoming) == 0 {
		return local, false, false
	}
	next := cloneBookPrefsMap(local)
	changed := false
	coverChanged := false

	for _, key := range slices.Sorted(maps.Keys(incoming)) {
		b := incoming[key].clone()
		b.BookKey = key
		hasCover := store.hasCustomCoverFile(key)
		if !hasCover {
			b.CustomCoverURL = ""
		}

		cur, exists := next[key]
		if !exists {
			if b.isEmpty() {
				continue
			}
			next[key] = b
			changed = true
			if b.CustomCoverURL != "" {
				coverChanged = true
			}
			continue
		}

		curClean := cur.clone()
		if !hasCover {
			curClean.CustomCoverURL = ""
		}

		if mode == "prefer_backup" {
			merged := b.clone()
			if merged.CustomCoverURL == "" && hasCover && curClean.CustomCoverURL != "" {
				merged.CustomCoverURL = curClean.CustomCoverURL
			}
			if merged.isEmpty() {
				delete(next, key)
				changed = true
				if cur.CustomCoverURL != "" {
					coverChanged = true
				}
				continue
			}
			if !bookReaderPrefsEqual(cur, merged) {
				next[key] = merged
				changed = true
				if cur.CustomCoverURL != merged.CustomCoverURL {
					coverChanged = true
				}
			}
			continue
		}

		if b.isEmpty() {
			if curClean.isEmpty() {
				delete(next, key)
				changed = true
				if cur.CustomCoverURL != "" {
					coverChanged = true
				}
			} else if !bookReaderPrefsEqual(cur, curClean) {
				next[key] = curClean
				changed = true
				if cur.CustomCoverURL != curClean.CustomCoverURL {
					coverChanged = true
				}
			}
			continue
		}

		primary, secondary := curClean, b
		if b.UpdatedAtMs > curClean.UpdatedAtMs {
			primary, secondary = b, curClean
		}
		// 同一本的裁边与双页必须一起取，不能拼出用户从未保存过的版式。
		layout := primary.BookLayoutPrefs
		if layout == (BookLayoutPrefs{}) {
			layout = secondary.BookLayoutPrefs
		}
		merged := BookReaderPrefs{
			BookLayoutPrefs: layout,
			BookKey:         key,
			ReadingMode:     cmp.Or(primary.ReadingMode, secondary.ReadingMode),
			PagedDirection:  cmp.Or(primary.PagedDirection, secondary.PagedDirection),
			ReaderBg:        cmp.Or(primary.ReaderBg, secondary.ReaderBg),
			TapZoneMode:     cmp.Or(primary.TapZoneMode, secondary.TapZoneMode),
			DetectedMode:    cmp.Or(primary.DetectedMode, secondary.DetectedMode),
			CustomCoverURL:  cmp.Or(primary.CustomCoverURL, secondary.CustomCoverURL),
			UpdatedAtMs:     max(curClean.UpdatedAtMs, b.UpdatedAtMs),
		}
		if primary.WebtoonPadding != nil {
			v := *primary.WebtoonPadding
			merged.WebtoonPadding = &v
		} else if secondary.WebtoonPadding != nil {
			v := *secondary.WebtoonPadding
			merged.WebtoonPadding = &v
		}
		if primary.WebtoonGap != nil {
			v := *primary.WebtoonGap
			merged.WebtoonGap = &v
		} else if secondary.WebtoonGap != nil {
			v := *secondary.WebtoonGap
			merged.WebtoonGap = &v
		}
		if primary.StopAtChapterEnd != nil {
			v := *primary.StopAtChapterEnd
			merged.StopAtChapterEnd = &v
		} else if secondary.StopAtChapterEnd != nil {
			v := *secondary.StopAtChapterEnd
			merged.StopAtChapterEnd = &v
		}

		if merged.isEmpty() {
			delete(next, key)
			changed = true
			if cur.CustomCoverURL != "" {
				coverChanged = true
			}
			continue
		}
		if !bookReaderPrefsEqual(cur, merged) {
			next[key] = merged
			changed = true
			if cur.CustomCoverURL != merged.CustomCoverURL {
				coverChanged = true
			}
		}
	}

	return next, changed, coverChanged
}

func mergeImageFavoritesForBackup(store *LocalStore, local, incoming []ImageFavorite, mode string) ([]ImageFavorite, bool) {
	if len(incoming) == 0 {
		return local, false
	}
	byID := make(map[string]ImageFavorite, len(local)+len(incoming))
	for _, cur := range local {
		hasImg, size := store.inspectFavoriteImageFile(cur.ID)
		cur.HasLocalImage = hasImg
		cur.ByteSize = size
		byID[cur.ID] = cur
	}
	for _, b := range incoming {
		hasImg, size := store.inspectFavoriteImageFile(b.ID)
		b.HasLocalImage = hasImg
		b.ByteSize = size
		cur, exists := byID[b.ID]
		if !exists {
			byID[b.ID] = b
			continue
		}
		if mode == "prefer_backup" {
			merged := b
			merged.BookTitle = cmp.Or(b.BookTitle, cur.BookTitle)
			merged.CoverURL = cmp.Or(b.CoverURL, cur.CoverURL)
			merged.ChapterTitle = cmp.Or(b.ChapterTitle, cur.ChapterTitle)
			merged.ManifestRevision = cmp.Or(b.ManifestRevision, cur.ManifestRevision)
			byID[b.ID] = merged
		} else {
			merged := cur
			merged.BookTitle = cmp.Or(cur.BookTitle, b.BookTitle)
			merged.CoverURL = cmp.Or(cur.CoverURL, b.CoverURL)
			merged.ChapterTitle = cmp.Or(cur.ChapterTitle, b.ChapterTitle)
			merged.ManifestRevision = cmp.Or(cur.ManifestRevision, b.ManifestRevision)
			merged.CreatedAtMs = cmp.Or(cur.CreatedAtMs, b.CreatedAtMs)
			byID[b.ID] = merged
		}
	}

	out := make([]ImageFavorite, 0, len(byID))
	for _, item := range byID {
		out = append(out, item)
	}
	sortImageFavorites(out)
	if slices.Equal(local, out) {
		return local, false
	}
	return out, true
}

func mergeReadLaterForBackup(local map[string]ReadLaterEntry, incoming []ReadLaterEntry, exportedAtMs int64, mode string) (map[string]ReadLaterEntry, bool) {
	if len(incoming) == 0 {
		return local, false
	}
	next := cloneReadLaterMap(local)
	changed := false
	for _, b := range incoming {
		b = cloneReadLaterEntryClean(b)
		cur, exists := next[b.BookKey]
		if !exists {
			b.AddedAtMs = cmp.Or(b.AddedAtMs, exportedAtMs)
			next[b.BookKey] = b
			changed = true
			continue
		}
		merged := cloneReadLaterEntryClean(cur)
		if mode == "prefer_backup" {
			merged.Title = cmp.Or(b.Title, cur.Title)
			merged.CoverURL = cmp.Or(b.CoverURL, cur.CoverURL)
			merged.AltCoverURL = cmp.Or(b.AltCoverURL, cur.AltCoverURL)
			merged.DefaultMode = cmp.Or(b.DefaultMode, cur.DefaultMode)
			if len(b.Authors) > 0 {
				merged.Authors = slices.Clone(b.Authors)
			}
			if len(b.Tags) > 0 {
				merged.Tags = slices.Clone(b.Tags)
			}
			if b.AddedAtMs > 0 {
				merged.AddedAtMs = b.AddedAtMs
			}
		} else {
			merged.Title = cmp.Or(cur.Title, b.Title)
			merged.CoverURL = cmp.Or(cur.CoverURL, b.CoverURL)
			merged.AltCoverURL = cmp.Or(cur.AltCoverURL, b.AltCoverURL)
			merged.DefaultMode = cmp.Or(cur.DefaultMode, b.DefaultMode)
			if len(merged.Authors) == 0 && len(b.Authors) > 0 {
				merged.Authors = slices.Clone(b.Authors)
			}
			if len(merged.Tags) == 0 && len(b.Tags) > 0 {
				merged.Tags = slices.Clone(b.Tags)
			}
			if b.AddedAtMs > merged.AddedAtMs {
				merged.AddedAtMs = b.AddedAtMs
			}
		}
		if !readLaterEntryEqual(cur, merged) {
			next[b.BookKey] = merged
			changed = true
		}
	}
	if !changed {
		return local, false
	}
	return next, true
}

func mergeSearchShortcutsForBackup(local, incoming []SearchShortcut, mode string) ([]SearchShortcut, bool) {
	if len(incoming) == 0 {
		return local, false
	}
	byID := make(map[string]SearchShortcut, len(local)+len(incoming))
	incomingIDs := make(map[string]bool, len(incoming))
	for _, cur := range local {
		byID[cur.ID] = cur
	}
	for _, b := range incoming {
		incomingIDs[b.ID] = true
		cur, exists := byID[b.ID]
		if !exists {
			byID[b.ID] = b
			continue
		}
		if mode == "prefer_backup" {
			merged := b
			merged.Label = cmp.Or(b.Label, cur.Label)
			if b.CreatedAtMs == 0 {
				merged.CreatedAtMs = cur.CreatedAtMs
			}
			byID[b.ID] = merged
		} else {
			merged := cur
			merged.Label = cmp.Or(cur.Label, b.Label)
			merged.CreatedAtMs = cmp.Or(cur.CreatedAtMs, b.CreatedAtMs)
			byID[b.ID] = merged
		}
	}

	var out []SearchShortcut
	if mode == "prefer_backup" && len(byID) > maxSearchShortcuts {
		out = make([]SearchShortcut, 0, maxSearchShortcuts)
		var localOnly []SearchShortcut
		for _, item := range byID {
			if incomingIDs[item.ID] {
				out = append(out, item)
			} else {
				localOnly = append(localOnly, item)
			}
		}
		sortSearchShortcuts(localOnly)
		for _, item := range localOnly {
			if len(out) >= maxSearchShortcuts {
				break
			}
			out = append(out, item)
		}
		sortSearchShortcuts(out)
	} else {
		out = make([]SearchShortcut, 0, len(byID))
		for _, item := range byID {
			out = append(out, item)
		}
		sortSearchShortcuts(out)
		if len(out) > maxSearchShortcuts {
			out = out[:maxSearchShortcuts]
		}
	}
	if slices.Equal(local, out) {
		return local, false
	}
	return out, true
}

func mergeKeywordBlocksForBackup(local, incoming []KeywordBlockRule, mode string) ([]KeywordBlockRule, bool) {
	if len(incoming) == 0 {
		return local, false
	}
	combined := slices.Clone(local)
	preferredIDs := make(map[string]bool, len(incoming))
	for _, b := range incoming {
		bSem := keywordBlockSemanticKey(b)
		matchIdx := slices.IndexFunc(combined, func(cur KeywordBlockRule) bool {
			return cur.ID == b.ID || keywordBlockSemanticKey(cur) == bSem
		})
		if matchIdx < 0 {
			combined = append(combined, b)
			preferredIDs[b.ID] = true
			continue
		}
		cur := combined[matchIdx]
		if mode == "prefer_backup" {
			merged := b
			if b.CreatedAtMs == 0 {
				merged.CreatedAtMs = cur.CreatedAtMs
			}
			combined[matchIdx] = merged
			preferredIDs[merged.ID] = true
		} else {
			merged := cur
			merged.CreatedAtMs = cmp.Or(cur.CreatedAtMs, b.CreatedAtMs)
			combined[matchIdx] = merged
			preferredIDs[merged.ID] = true
		}
	}

	var out []KeywordBlockRule
	if mode == "prefer_backup" && len(combined) > maxKeywordBlocks {
		out = make([]KeywordBlockRule, 0, maxKeywordBlocks)
		var localOnly []KeywordBlockRule
		for _, item := range combined {
			if preferredIDs[item.ID] {
				out = append(out, item)
			} else {
				localOnly = append(localOnly, item)
			}
		}
		sortKeywordBlocks(localOnly)
		for _, item := range localOnly {
			if len(out) >= maxKeywordBlocks {
				break
			}
			out = append(out, item)
		}
		sortKeywordBlocks(out)
	} else {
		out = combined
		sortKeywordBlocks(out)
		if len(out) > maxKeywordBlocks {
			out = out[:maxKeywordBlocks]
		}
	}
	if slices.Equal(local, out) {
		return local, false
	}
	return out, true
}

func (s *Service) ApplyBackup(req BackupApplyRequest) (BackupApplyResult, error) {
	previewID := strings.TrimSpace(req.PreviewID)
	digest := strings.TrimSpace(req.Digest)
	mode := strings.TrimSpace(req.Mode)
	if previewID == "" || digest == "" || (mode != "merge" && mode != "prefer_backup") {
		return BackupApplyResult{}, errLibraryInvalid
	}

	parsed, ok := s.backups.lookup(previewID, digest, time.Now())
	if !ok {
		return BackupApplyResult{}, errLibraryInvalid
	}

	keySet := make(map[string]bool)
	for _, item := range parsed.shelf {
		keySet[item.BookKey] = true
	}
	for _, rec := range parsed.progress {
		keySet[rec.BookKey] = true
	}
	for _, cm := range parsed.chapterMarks {
		keySet[cm.BookKey] = true
	}
	for _, h := range parsed.historyTimeline {
		keySet[h.BookKey] = true
	}
	for key := range parsed.bookPrefs {
		keySet[key] = true
	}
	for _, item := range parsed.readLater {
		keySet[item.BookKey] = true
	}
	bookKeys := slices.Sorted(maps.Keys(keySet))

	res, err := s.applyBackupLocked(bookKeys, parsed, mode, req.IncludeSettings)
	if err != nil {
		return BackupApplyResult{}, err
	}

	// 锁外重验本机真实离线清单，确保无完好本地文件时离线计数与角标严格归零，并同步 Wi-Fi 下载门控。
	s.downloader.ReverifyOfflineIndex()
	if res.AppliedSettings {
		s.downloader.Wake()
	}
	return res, nil
}

func (s *Service) applyBackupLocked(bookKeys []string, parsed parsedBackup, mode string, includeSettings bool) (BackupApplyResult, error) {
	// 严格遵守全局锁序：library.batchMu -> book.Mutex (排序) -> downloader.indexMu -> store.settingsMu -> store.mu
	s.library.batchMu.Lock()
	defer s.library.batchMu.Unlock()

	for _, key := range bookKeys {
		b := s.catalog.book(key)
		b.Lock()
		defer b.Unlock()
	}

	// 检查是否有任何目标书正被活跃阅读器会话占用。
	for _, key := range bookKeys {
		b := s.catalog.book(key)
		if b.readerID != "" {
			if r := s.readers.get(b.readerID); r != nil && r.ctx.Err() == nil {
				return BackupApplyResult{}, errLibraryConflict
			}
		}
	}

	s.downloader.indexMu.Lock()
	defer s.downloader.indexMu.Unlock()
	s.store.settingsMu.Lock()
	defer s.store.settingsMu.Unlock()
	s.store.mu.Lock()
	defer s.store.mu.Unlock()

	// 1. 损坏原件保护预检（0 半截写入）
	if s.store.shelfReadOnly {
		return BackupApplyResult{}, errLibraryStorage
	}
	if includeSettings && parsed.settings != nil && (s.store.settingsReadOnly || s.store.settings.Revision == math.MaxInt) {
		return BackupApplyResult{}, errLibraryStorage
	}
	if len(parsed.historyTimeline) > 0 && s.store.timelineReadOnly {
		return BackupApplyResult{}, errLibraryStorage
	}
	if len(parsed.searchHistory) > 0 && s.store.searchHistoryReadOnly {
		return BackupApplyResult{}, errLibraryStorage
	}
	if len(parsed.bookPrefs) > 0 && s.store.bookPrefsReadOnly {
		return BackupApplyResult{}, errLibraryStorage
	}
	if len(parsed.imageFavorites) > 0 && s.store.imageFavoritesReadOnly {
		return BackupApplyResult{}, errLibraryStorage
	}
	if len(parsed.readLater) > 0 && s.store.readLaterReadOnly {
		return BackupApplyResult{}, errLibraryStorage
	}
	if len(parsed.searchShortcuts) > 0 && s.store.searchShortcutsReadOnly {
		return BackupApplyResult{}, errLibraryStorage
	}
	if len(parsed.keywordBlocks) > 0 && s.store.keywordBlocksReadOnly {
		return BackupApplyResult{}, errLibraryStorage
	}

	// 2. 内存计算 Shelf 合并结果
	nextShelf := make(map[string]ShelfEntry, len(s.store.shelf)+len(parsed.shelf))
	for k, v := range s.store.shelf {
		nextShelf[k] = cloneShelfEntryClean(v)
	}
	shelfDirty := false
	appliedShelf := 0
	for _, b := range parsed.shelf {
		b = cloneShelfEntryClean(b)
		local, exists := nextShelf[b.BookKey]
		if !exists {
			b.AddedAtMs = cmp.Or(b.AddedAtMs, time.Now().UnixMilli())
			nextShelf[b.BookKey] = b
			shelfDirty = true
			appliedShelf++
			continue
		}
		merged := cloneShelfEntryClean(local)
		if mode == "prefer_backup" {
			merged.Categories = normalizeShelfCategories(b.Categories, b.Category)
			merged.Category = merged.Categories[0]
			merged.Following = b.Following
			merged.AutoDownload = b.AutoDownload
			merged.Title = cmp.Or(b.Title, local.Title)
			merged.CoverURL = cmp.Or(b.CoverURL, local.CoverURL)
			merged.AltCoverURL = cmp.Or(b.AltCoverURL, local.AltCoverURL)
			merged.DefaultMode = cmp.Or(b.DefaultMode, local.DefaultMode)
			if len(b.Authors) > 0 {
				merged.Authors = slices.Clone(b.Authors)
			}
			if len(b.Tags) > 0 {
				merged.Tags = slices.Clone(b.Tags)
			}
			if b.AddedAtMs > 0 {
				merged.AddedAtMs = b.AddedAtMs
			}
		} else {
			localCats := normalizeShelfCategories(local.Categories, local.Category)
			backupCats := normalizeShelfCategories(b.Categories, b.Category)
			switch {
			case slices.Equal(localCats, []string{"默认"}) && !slices.Equal(backupCats, []string{"默认"}):
				merged.Categories = backupCats
			case !slices.Equal(localCats, []string{"默认"}) && slices.Equal(backupCats, []string{"默认"}):
				merged.Categories = localCats
			default:
				union := slices.Clone(localCats)
				for _, cat := range backupCats {
					if !slices.Contains(union, cat) {
						union = append(union, cat)
					}
				}
				merged.Categories = normalizeShelfCategories(union, "默认")
			}
			merged.Category = merged.Categories[0]
			merged.Following = local.Following || b.Following
			merged.AutoDownload = local.AutoDownload || b.AutoDownload
			merged.Title = cmp.Or(local.Title, b.Title)
			merged.CoverURL = cmp.Or(local.CoverURL, b.CoverURL)
			merged.AltCoverURL = cmp.Or(local.AltCoverURL, b.AltCoverURL)
			if len(merged.Authors) == 0 && len(b.Authors) > 0 {
				merged.Authors = slices.Clone(b.Authors)
			}
			if len(merged.Tags) == 0 && len(b.Tags) > 0 {
				merged.Tags = slices.Clone(b.Tags)
			}
		}
		if !shelfEntryEqualPersisted(local, merged) {
			nextShelf[b.BookKey] = merged
			shelfDirty = true
			appliedShelf++
		}
	}

	// 3. 内存计算 Progress 合并结果并校验本机磁盘原件健康度
	type progressWrite struct {
		bookKey string
		path    string
		record  progressRecord
	}
	var progressWrites []progressWrite
	for _, b := range parsed.progress {
		key := b.BookKey
		anchorPath := filepath.Join(s.store.Root(), "progress", StableHash(key)+".json")
		rawDisk, readErr := os.ReadFile(anchorPath)
		localMem, hasMem := s.store.anchors[key]

		if readErr != nil && !errors.Is(readErr, os.ErrNotExist) {
			return BackupApplyResult{}, errLibraryStorage
		}
		if readErr == nil {
			var diskRec progressRecord
			fields, fErr := settingsObject(rawDisk)
			if fErr != nil || json.Unmarshal(rawDisk, &diskRec) != nil || diskRec.BookKey != key ||
				fields["imageIndex"] == nil || fields["relativeOffset"] == nil {
				return BackupApplyResult{}, errLibraryStorage
			}
			// 未知高版本 (>2) 为受保护记录，任何模式均不降级覆盖。
			if diskRec.SchemaVersion > 2 || (hasMem && localMem.SchemaVersion > 2) {
				continue
			}
			if (diskRec.SchemaVersion != 1 && diskRec.SchemaVersion != 2) || !validStoredAnchor(key, diskRec.ReadingAnchor) ||
				!hasMem || diskRec.ReadingAnchor != localMem {
				return BackupApplyResult{}, errLibraryStorage
			}

			target := b
			if target.Title == "" {
				if entry, ok := nextShelf[key]; ok && entry.Title != "" {
					target.Title, target.CoverURL, target.AltCoverURL = entry.Title, entry.CoverURL, entry.AltCoverURL
				} else if diskRec.Title != "" {
					target.Title, target.CoverURL, target.AltCoverURL = diskRec.Title, diskRec.CoverURL, diskRec.AltCoverURL
				}
			} else {
				target.CoverURL = cmp.Or(target.CoverURL, diskRec.CoverURL)
				target.AltCoverURL = cmp.Or(target.AltCoverURL, diskRec.AltCoverURL)
			}

			takeBackup := false
			if mode == "prefer_backup" {
				takeBackup = true
			} else {
				// merge 模式：仅当备份更新时间更新，且不会把本机 v2 降级为备份 v1 时才更新。
				if b.UpdatedAtMs > localMem.UpdatedAtMs && !(localMem.SchemaVersion == 2 && b.SchemaVersion < 2) {
					takeBackup = true
				}
			}
			if !takeBackup {
				continue
			}
			if diskRec == target {
				continue
			}
			progressWrites = append(progressWrites, progressWrite{bookKey: key, path: anchorPath, record: target})
			continue
		}

		// 本机无磁盘记录但内存却有异常记录，按存储不一致保护处理。
		if hasMem {
			return BackupApplyResult{}, errLibraryStorage
		}
		target := b
		if target.Title == "" {
			if entry, ok := nextShelf[key]; ok && entry.Title != "" {
				target.Title, target.CoverURL, target.AltCoverURL = entry.Title, entry.CoverURL, entry.AltCoverURL
			}
		}
		progressWrites = append(progressWrites, progressWrite{bookKey: key, path: anchorPath, record: target})
	}

	// 4. 内存计算 ChapterMarks 合并结果并校验本机 catalog/<hash>.json 原件健康度
	type marksWrite struct {
		bookKey string
		marks   chapterMarks
	}
	var marksWrites []marksWrite
	for _, bcm := range parsed.chapterMarks {
		localMarks, mErr := s.readMarks(bcm.BookKey)
		if mErr != nil {
			return BackupApplyResult{}, errLibraryStorage
		}
		nextEntries := maps.Clone(localMarks.Entries)
		changed := false
		for _, chKey := range slices.Sorted(maps.Keys(bcm.Entries)) {
			bch := cleanChapterMarkEntry(bcm.Entries[chKey])
			lch, exists := nextEntries[chKey]
			if !exists {
				if bch.ReadState == "unread" && !bch.Bookmarked {
					continue
				}
				nextEntries[chKey] = bch
				changed = true
				continue
			}
			var wantState string
			var wantBookmark bool
			if mode == "prefer_backup" {
				wantState = cmp.Or(bch.ReadState, "unread")
				wantBookmark = bch.Bookmarked
			} else {
				wantBookmark = lch.Bookmarked || bch.Bookmarked
				wantState = lch.ReadState
				if readStateRank(bch.ReadState) > readStateRank(wantState) {
					wantState = bch.ReadState
				}
			}
			wantTitle := lch.Title
			if mode == "prefer_backup" && bch.Title != "" {
				wantTitle = bch.Title
			} else if wantTitle == "" && bch.Title != "" {
				wantTitle = bch.Title
			}
			if wantState == lch.ReadState && wantBookmark == lch.Bookmarked && wantTitle == lch.Title {
				continue
			}
			updated := cleanChapterMarkEntry(lch)
			if wantState != lch.ReadState {
				if lch.MarkRevision >= math.MaxUint64-1 {
					return BackupApplyResult{}, errLibraryStorage
				}
				updated.MarkRevision = lch.MarkRevision + 1
			}
			updated.ReadState = wantState
			updated.Bookmarked = wantBookmark
			updated.Title = wantTitle
			nextEntries[chKey] = updated
			changed = true
		}
		if !changed {
			continue
		}
		if localMarks.Revision == math.MaxUint64 {
			return BackupApplyResult{}, errLibraryStorage
		}
		nextRev := localMarks.Revision + 1
		for _, entry := range nextEntries {
			if entry.MarkRevision >= math.MaxUint64 {
				return BackupApplyResult{}, errLibraryStorage
			}
			if entry.MarkRevision >= nextRev {
				nextRev = entry.MarkRevision + 1
			}
		}
		marksWrites = append(marksWrites, marksWrite{
			bookKey: bcm.BookKey,
			marks: chapterMarks{
				SchemaVersion: 1,
				BookKey:       bcm.BookKey,
				Revision:      nextRev,
				Entries:       nextEntries,
			},
		})
	}

	// 5. 内存计算 Settings、HistoryTimeline 与 SearchHistory 合并结果
	settingsChanged := false
	var nextSettings AppSettings
	if includeSettings && parsed.settings != nil {
		candidate := mergeSettingsForBackup(s.store.settings, *parsed.settings, mode, nextShelf)
		if !appSettingsEqualIgnoringRevision(s.store.settings, candidate) {
			candidate.Revision = s.store.settings.Revision + 1
			if !candidate.valid() {
				return BackupApplyResult{}, errLibraryInvalid
			}
			nextSettings = candidate
			settingsChanged = true
		}
	}

	nextTimeline, appliedHistory := mergeTimelinesForBackup(s.store.timeline, parsed.historyTimeline, mode)
	timelineChanged := appliedHistory > 0 && !reflect.DeepEqual(s.store.timeline, nextTimeline)

	nextSearch, searchChanged := mergeSearchHistoryForBackup(s.store.searchHistory, parsed.searchHistory, mode)
	nextBookPrefs, bookPrefsChanged, bookCoverChanged := mergeBookPrefsForBackup(s.store, s.store.bookPrefs, parsed.bookPrefs, mode)
	nextFavorites, favoritesChanged := mergeImageFavoritesForBackup(s.store, s.store.imageFavorites, parsed.imageFavorites, mode)
	nextReadLater, readLaterChanged := mergeReadLaterForBackup(s.store.readLater, parsed.readLater, parsed.exportedAtMs, mode)
	nextShortcuts, shortcutsChanged := mergeSearchShortcutsForBackup(s.store.searchShortcuts, parsed.searchShortcuts, mode)
	nextBlocks, blocksChanged := mergeKeywordBlocksForBackup(s.store.keywordBlocks, parsed.keywordBlocks, mode)

	checksChanged := false
	var nextChecks libraryCheckIndex
	if parsed.updatesLastViewedAtMs > 0 || (mode == "prefer_backup" && parsed.hasUpdatesLastViewed) {
		if err := s.store.loadLibraryChecksLocked(); err != nil {
			return BackupApplyResult{}, err
		}
		wantViewed := max(s.store.checks.LastViewedAtMs, parsed.updatesLastViewedAtMs)
		if mode == "prefer_backup" && parsed.hasUpdatesLastViewed {
			wantViewed = parsed.updatesLastViewedAtMs
		}
		if wantViewed != s.store.checks.LastViewedAtMs {
			nextChecks = *s.store.checks
			nextChecks.Books = maps.Clone(s.store.checks.Books)
			if len(s.store.checks.LastCheckedAtMs) > 0 {
				nextChecks.LastCheckedAtMs = maps.Clone(s.store.checks.LastCheckedAtMs)
			}
			nextChecks.LastViewedAtMs = wantViewed
			checksChanged = true
		}
	}

	// 6. 全部预检通过，按顺序原子分段写盘
	for _, pw := range progressWrites {
		if err := writeJSONAtomic(pw.path, pw.record); err != nil {
			return BackupApplyResult{}, errLibraryStorage
		}
		s.store.anchors[pw.bookKey] = pw.record.ReadingAnchor
	}

	for _, mw := range marksWrites {
		if err := writeJSONAtomic(s.marksPath(mw.bookKey), mw.marks); err != nil {
			return BackupApplyResult{}, errLibraryStorage
		}
		s.refreshUnreadAfterBackup(mw.bookKey)
	}

	if shelfDirty {
		if err := s.store.commitShelfLocked(nextShelf); err != nil {
			return BackupApplyResult{}, err
		}
	}

	if settingsChanged {
		if err := s.store.persistSettings(nextSettings); err != nil {
			return BackupApplyResult{}, errLibraryStorage
		}
		s.store.settings = nextSettings
		s.store.downloadWifiOnly.Store(nextSettings.DownloadWifiOnly)
	}

	if checksChanged {
		if err := writeJSONAtomic(s.store.libraryChecksPath(), &nextChecks); err != nil {
			return BackupApplyResult{}, errLibraryStorage
		}
		s.store.checks = &nextChecks
		s.store.shelfView = nil
	}

	if timelineChanged {
		if err := writeJSONAtomic(s.store.timelinePath(), historyTimelineFile{
			SchemaVersion: historyTimelineSchemaVersion,
			Items:         nextTimeline,
		}); err != nil {
			return BackupApplyResult{}, errLibraryStorage
		}
		_ = writeJSONAtomic(s.store.legacyHistoryPath(), deriveLegacyHistory(nextTimeline))
		s.store.timeline = nextTimeline
		s.store.rebuildHistoryMapFromTimelineLocked()
	}

	if searchChanged {
		if err := writeJSONAtomic(s.store.searchHistoryPath(), searchHistoryFile{
			SchemaVersion: searchHistorySchemaVersion,
			Items:         nextSearch,
		}); err != nil {
			return BackupApplyResult{}, errLibraryStorage
		}
		s.store.searchHistory = nextSearch
	}

	if bookPrefsChanged {
		if err := s.store.persistBookPrefsLocked(nextBookPrefs); err != nil {
			return BackupApplyResult{}, errLibraryStorage
		}
		s.store.bookPrefs = nextBookPrefs
		if bookCoverChanged {
			s.store.shelfView = nil
		}
	}

	if favoritesChanged {
		if err := s.store.persistImageFavoritesLocked(nextFavorites); err != nil {
			return BackupApplyResult{}, errLibraryStorage
		}
		s.store.imageFavorites = nextFavorites
	}

	if readLaterChanged {
		if err := s.store.persistReadLaterLocked(nextReadLater); err != nil {
			return BackupApplyResult{}, errLibraryStorage
		}
		s.store.readLater = nextReadLater
	}

	if shortcutsChanged {
		if err := s.store.persistSearchShortcutsLocked(nextShortcuts); err != nil {
			return BackupApplyResult{}, errLibraryStorage
		}
		s.store.searchShortcuts = nextShortcuts
	}

	if blocksChanged {
		if err := s.store.persistKeywordBlocksLocked(nextBlocks); err != nil {
			return BackupApplyResult{}, errLibraryStorage
		}
		s.store.keywordBlocks = nextBlocks
	}

	return BackupApplyResult{
		AppliedShelf:     appliedShelf,
		AppliedAnchors:   len(progressWrites),
		AppliedMarkBooks: len(marksWrites),
		AppliedHistory:   appliedHistory,
		AppliedSettings:  settingsChanged,
	}, nil
}

// 调用方持有该书 book.Lock() 与 downloader.indexMu，刷新轻量未读计数索引（严禁反取 store.mu）。
func (s *Service) refreshUnreadAfterBackup(bookKey string) {
	srcID, bookID, ok := splitValidBookKey(bookKey)
	if !ok {
		return
	}
	d, complete, err := s.loadDirectory(srcID, bookID)
	marks, marksErr := s.readMarks(bookKey)
	if err != nil || !complete || marksErr != nil {
		s.catalog.mu.Lock()
		if s.catalog.unread != nil {
			if _, exists := s.catalog.unread[bookKey]; exists {
				delete(s.catalog.unread, bookKey)
				_ = writeJSONAtomic(s.unreadIndexPath(), s.catalog.unread)
			}
		}
		s.catalog.mu.Unlock()
		return
	}
	for i := range d.Chapters {
		ch := &d.Chapters[i]
		mark := marks.Entries[ch.ChapterKey]
		ch.ReadState = cmp.Or(mark.ReadState, "unread")
	}
	s.indexUnread(d, true)
}
