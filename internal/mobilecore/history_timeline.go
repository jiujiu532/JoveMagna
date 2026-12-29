package mobilecore

import (
	"cmp"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"
)

const (
	historyTimelineSchemaVersion = 1
	searchHistorySchemaVersion   = 1
	maxSearchHistoryItems        = 20
	historyMergeWindow           = 30 * time.Minute
)

var validSearchHistoryKinds = []string{"search", "tag", "id", "popular", "latest"}

type historyTimelineFile struct {
	SchemaVersion int            `json:"schemaVersion"`
	Items         []HistoryEntry `json:"items"`
}

type searchHistoryFile struct {
	SchemaVersion int                 `json:"schemaVersion"`
	Items         []SearchHistoryItem `json:"items"`
}

func (s *Server) handleHistoryClear(w http.ResponseWriter, r *http.Request) {
	var req struct {
		EventID string `json:"eventId"`
		BookKey string `json:"bookKey"`
		All     bool   `json:"all"`
	}
	if err := json.NewDecoder(io.LimitReader(r.Body, 1<<20)).Decode(&req); err != nil {
		writeJSONError(w, http.StatusBadRequest, "invalid history clear payload")
		return
	}
	if !req.All && strings.TrimSpace(req.EventID) == "" && strings.TrimSpace(req.BookKey) == "" {
		writeLibraryError(w, errLibraryInvalid)
		return
	}
	if err := s.svc.Store().ClearHistory(req.EventID, req.BookKey, req.All); err != nil {
		writeLibraryError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "items": s.svc.Store().ListHistory()})
}

func (s *Server) handleSearchHistory(w http.ResponseWriter, r *http.Request) {
	switch r.Method {
	case http.MethodGet:
		writeJSON(w, http.StatusOK, map[string]any{"items": s.svc.Store().ListSearchHistory()})
	case http.MethodPost:
		var req struct {
			Action   string  `json:"action"` // record | delete | clear
			Query    string  `json:"query"`
			Kind     string  `json:"kind"`
			SourceID *string `json:"sourceId"`
		}
		if err := json.NewDecoder(io.LimitReader(r.Body, 1<<20)).Decode(&req); err != nil {
			writeJSONError(w, http.StatusBadRequest, "invalid search history payload")
			return
		}
		items, err := s.svc.Store().MutateSearchHistoryWithSource(req.Action, req.Query, req.Kind, req.SourceID)
		if err != nil {
			writeLibraryError(w, err)
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "items": items})
	default:
		writeJSONError(w, http.StatusMethodNotAllowed, "method not allowed")
	}
}

func (s *LocalStore) timelinePath() string {
	return filepath.Join(s.root, "history-timeline.json")
}

func (s *LocalStore) legacyHistoryPath() string {
	return filepath.Join(s.root, "history.json")
}

func (s *LocalStore) searchHistoryPath() string {
	return filepath.Join(s.root, "search-history.json")
}

func entryReadAtMs(e HistoryEntry) int64 {
	if e.ReadAtMs != 0 {
		return e.ReadAtMs
	}
	return e.Anchor.UpdatedAtMs
}

func makeHistoryEventID(anchor ReadingAnchor, readAtMs int64) string {
	chap := cmp.Or(anchor.ChapterKey, anchor.ChapterID)
	return StableHash(fmt.Sprintf("%s\x00%s\x00%d", anchor.BookKey, chap, readAtMs))
}

func sameLocalDay(ms1, ms2 int64) bool {
	t1 := time.UnixMilli(ms1).In(time.Local)
	t2 := time.UnixMilli(ms2).In(time.Local)
	y1, m1, d1 := t1.Date()
	y2, m2, d2 := t2.Date()
	return y1 == y2 && m1 == m2 && d1 == d2
}

func withinHistoryMergeWindow(ms1, ms2 int64) bool {
	if !sameLocalDay(ms1, ms2) {
		return false
	}
	diff := ms1 - ms2
	if diff < 0 {
		diff = -diff
	}
	return diff <= int64(historyMergeWindow/time.Millisecond)
}

func sameHistoryChapter(a, b ReadingAnchor) bool {
	if a.BookKey != b.BookKey {
		return false
	}
	if a.ChapterKey != "" || b.ChapterKey != "" {
		return a.ChapterKey != "" && b.ChapterKey != "" &&
			a.EditionKey == b.EditionKey && a.ChapterKey == b.ChapterKey
	}
	return a.ChapterID == b.ChapterID
}

func normalizeTimelineItems(items []HistoryEntry) []HistoryEntry {
	if len(items) == 0 {
		return []HistoryEntry{}
	}
	out := make([]HistoryEntry, 0, len(items))
	for _, item := range items {
		item.Title = strings.TrimSpace(item.Title)
		if item.Title == "" {
			continue
		}
		if item.ReadAtMs == 0 {
			item.ReadAtMs = item.Anchor.UpdatedAtMs
		}
		if item.DefaultMode == "" {
			item.DefaultMode = cmp.Or(item.Anchor.ReadingMode, DefaultReadingModeForSource(item.SourceID))
		}
		if item.EventID == "" {
			item.EventID = makeHistoryEventID(item.Anchor, item.ReadAtMs)
		}
		out = append(out, item)
	}
	slices.SortFunc(out, func(a, b HistoryEntry) int {
		return cmp.Or(
			cmp.Compare(entryReadAtMs(b), entryReadAtMs(a)),
			cmp.Compare(a.BookKey, b.BookKey),
			cmp.Compare(a.EventID, b.EventID),
		)
	})
	seenIDs := make(map[string]int, len(out))
	for i := range out {
		id := out[i].EventID
		if count := seenIDs[id]; count > 0 {
			out[i].EventID = StableHash(fmt.Sprintf("%s\x00%d", id, count))
		}
		seenIDs[id]++
	}
	if len(out) > maxHistoryItems {
		out = out[:maxHistoryItems]
	}
	return out
}

func deriveLegacyHistory(timeline []HistoryEntry) []HistoryEntry {
	if len(timeline) == 0 {
		return []HistoryEntry{}
	}
	out := make([]HistoryEntry, 0, min(len(timeline), maxLegacyHistoryBooks))
	seen := make(map[string]bool, len(out))
	for _, item := range timeline {
		if item.BookKey == "" || seen[item.BookKey] {
			continue
		}
		seen[item.BookKey] = true
		out = append(out, item)
		if len(out) >= maxLegacyHistoryBooks {
			break
		}
	}
	return out
}

func (s *LocalStore) rebuildHistoryMapFromTimelineLocked() {
	next := make(map[string]HistoryEntry, min(len(s.timeline), maxLegacyHistoryBooks))
	for _, item := range deriveLegacyHistory(s.timeline) {
		next[item.BookKey] = item
	}
	s.history = next
}

func (s *LocalStore) cloneTimelineLocked() []HistoryEntry {
	if len(s.timeline) == 0 {
		return []HistoryEntry{}
	}
	out := slices.Clone(s.timeline)
	for i := range out {
		if out[i].ReadAtMs == 0 {
			out[i].ReadAtMs = out[i].Anchor.UpdatedAtMs
		}
	}
	return out
}

func decodeTimelineFile(raw []byte) (historyTimelineFile, error) {
	fields, err := settingsObject(raw)
	if err != nil || fields["schemaVersion"] == nil {
		return historyTimelineFile{}, errLibraryStorage
	}
	var file historyTimelineFile
	if err := json.Unmarshal(raw, &file); err != nil || file.SchemaVersion != historyTimelineSchemaVersion {
		return historyTimelineFile{}, errLibraryStorage
	}
	for _, item := range file.Items {
		if !validCatalogBook(item.SourceID, item.BookID) || item.BookKey != BookKey(item.SourceID, item.BookID) ||
			strings.TrimSpace(item.Title) == "" {
			return historyTimelineFile{}, errLibraryStorage
		}
	}
	if file.Items == nil {
		file.Items = []HistoryEntry{}
	}
	return file, nil
}

func (s *LocalStore) loadTimelineLocked(hasLegacyHist bool) {
	derived := slices.AppendSeq(make([]HistoryEntry, 0, len(s.history)), maps.Values(s.history))
	raw, err := os.ReadFile(s.timelinePath())
	if errors.Is(err, os.ErrNotExist) {
		s.timeline = normalizeTimelineItems(derived)
		s.rebuildHistoryMapFromTimelineLocked()
		if len(s.timeline) > 0 || hasLegacyHist {
			_ = writeJSONAtomic(s.timelinePath(), historyTimelineFile{
				SchemaVersion: historyTimelineSchemaVersion,
				Items:         s.timeline,
			})
		}
		return
	}
	if err != nil {
		// 路径被非普通文件占用或无权限时标记只读保护，不覆写磁盘。
		s.timelineReadOnly = true
		s.timeline = normalizeTimelineItems(derived)
		s.rebuildHistoryMapFromTimelineLocked()
		return
	}
	file, decErr := decodeTimelineFile(raw)
	if decErr != nil {
		// 损坏或未知高版本：保留只读保护，不静默覆写损坏原件，也不从 progress 复活已删项。
		s.timelineReadOnly = true
		s.timeline = []HistoryEntry{}
		s.history = map[string]HistoryEntry{}
		return
	}
	// history-timeline.json 已存在（即使为空数组 []），严格以其为准，绝不从 progress/*.json 复活。
	s.timeline = normalizeTimelineItems(file.Items)
	s.rebuildHistoryMapFromTimelineLocked()
}

func (s *LocalStore) resolveBookDisplayLocked(anchor ReadingAnchor) (title, coverURL, altCoverURL string) {
	for _, item := range s.timeline {
		if item.BookKey == anchor.BookKey && item.SourceID == anchor.SourceID && item.BookID == anchor.BookID && item.Title != "" {
			return item.Title, item.CoverURL, item.AltCoverURL
		}
	}
	if entry, ok := s.shelf[anchor.BookKey]; ok && entry.SourceID == anchor.SourceID && entry.BookID == anchor.BookID && entry.Title != "" {
		return entry.Title, entry.CoverURL, entry.AltCoverURL
	}
	if old, ok := s.history[anchor.BookKey]; ok && old.SourceID == anchor.SourceID && old.BookID == anchor.BookID && old.Title != "" {
		return old.Title, old.CoverURL, old.AltCoverURL
	}
	var diskRec progressRecord
	if readJSONFile(filepath.Join(s.root, "progress", StableHash(anchor.BookKey)+".json"), &diskRec) == nil &&
		diskRec.BookKey == anchor.BookKey && diskRec.SourceID == anchor.SourceID && diskRec.BookID == anchor.BookID && diskRec.Title != "" {
		return diskRec.Title, diskRec.CoverURL, diskRec.AltCoverURL
	}
	return "", "", ""
}

func (s *LocalStore) recordTimelineEventLocked(anchor ReadingAnchor, title, coverURL, altCoverURL string) {
	readAt := anchor.UpdatedAtMs
	merged := false
	for i := range s.timeline {
		item := &s.timeline[i]
		if item.BookKey != anchor.BookKey || item.SourceID != anchor.SourceID || item.BookID != anchor.BookID {
			continue
		}
		if sameHistoryChapter(item.Anchor, anchor) && withinHistoryMergeWindow(entryReadAtMs(*item), readAt) {
			item.Anchor = anchor
			item.ReadAtMs = readAt
			item.Title = title
			item.CoverURL = cmp.Or(coverURL, item.CoverURL)
			item.AltCoverURL = cmp.Or(altCoverURL, item.AltCoverURL)
			item.DefaultMode = cmp.Or(anchor.ReadingMode, item.DefaultMode, DefaultReadingModeForSource(anchor.SourceID))
			merged = true
			break
		}
	}
	if !merged {
		s.timeline = append(s.timeline, HistoryEntry{
			EventID:     makeHistoryEventID(anchor, readAt),
			ReadAtMs:    readAt,
			BookKey:     anchor.BookKey,
			SourceID:    anchor.SourceID,
			BookID:      anchor.BookID,
			Title:       title,
			CoverURL:    coverURL,
			AltCoverURL: altCoverURL,
			DefaultMode: cmp.Or(anchor.ReadingMode, DefaultReadingModeForSource(anchor.SourceID)),
			Anchor:      anchor,
		})
	}
	s.timeline = normalizeTimelineItems(s.timeline)
	s.rebuildHistoryMapFromTimelineLocked()
}

func (s *LocalStore) persistHistoryIndexesLocked() error {
	if s.timelineReadOnly {
		return errLibraryStorage
	}
	err := writeJSONAtomic(s.timelinePath(), historyTimelineFile{
		SchemaVersion: historyTimelineSchemaVersion,
		Items:         s.timeline,
	})
	_ = writeJSONAtomic(s.legacyHistoryPath(), deriveLegacyHistory(s.timeline))
	return err
}

func (s *LocalStore) ClearHistory(eventID, bookKey string, all bool) error {
	eventID = strings.TrimSpace(eventID)
	bookKey = strings.TrimSpace(bookKey)
	if !all && eventID == "" && bookKey == "" {
		return errLibraryInvalid
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	if s.timelineReadOnly {
		return errLibraryStorage
	}

	var next []HistoryEntry
	if all {
		next = []HistoryEntry{}
	} else {
		next = make([]HistoryEntry, 0, len(s.timeline))
		for _, item := range s.timeline {
			if eventID != "" && item.EventID == eventID {
				continue
			}
			if bookKey != "" && item.BookKey == bookKey {
				continue
			}
			next = append(next, item)
		}
		next = normalizeTimelineItems(next)
	}

	if err := writeJSONAtomic(s.timelinePath(), historyTimelineFile{
		SchemaVersion: historyTimelineSchemaVersion,
		Items:         next,
	}); err != nil {
		return errLibraryStorage
	}
	_ = writeJSONAtomic(s.legacyHistoryPath(), deriveLegacyHistory(next))
	s.timeline = next
	s.rebuildHistoryMapFromTimelineLocked()
	return nil
}

func searchHistoryKey(kind, sourceID, query string) string {
	return kind + "\x00" + sourceID + "\x00" + strings.ToLower(strings.TrimSpace(query))
}

func normalizeSearchHistoryItems(items []SearchHistoryItem) []SearchHistoryItem {
	if len(items) == 0 {
		return []SearchHistoryItem{}
	}
	out := make([]SearchHistoryItem, 0, min(len(items), maxSearchHistoryItems))
	seen := make(map[string]bool, len(items))
	for _, item := range items {
		q := strings.TrimSpace(item.Query)
		k := cmp.Or(strings.TrimSpace(item.Kind), "search")
		src := strings.TrimSpace(item.SourceID)
		if q == "" || !slices.Contains(validSearchHistoryKinds, k) {
			continue
		}
		key := searchHistoryKey(k, src, q)
		if seen[key] {
			continue
		}
		seen[key] = true
		out = append(out, SearchHistoryItem{
			Query:       q,
			Kind:        k,
			SourceID:    src,
			UpdatedAtMs: item.UpdatedAtMs,
		})
		if len(out) >= maxSearchHistoryItems {
			break
		}
	}
	return out
}

func decodeSearchHistoryFile(raw []byte) (searchHistoryFile, error) {
	fields, err := settingsObject(raw)
	if err != nil || fields["schemaVersion"] == nil {
		return searchHistoryFile{}, errLibraryStorage
	}
	var file searchHistoryFile
	if err := json.Unmarshal(raw, &file); err != nil || file.SchemaVersion != searchHistorySchemaVersion {
		return searchHistoryFile{}, errLibraryStorage
	}
	for _, item := range file.Items {
		q := strings.TrimSpace(item.Query)
		k := cmp.Or(strings.TrimSpace(item.Kind), "search")
		if q == "" || strings.ContainsAny(q+item.SourceID, "\x00\r\n") || !slices.Contains(validSearchHistoryKinds, k) {
			return searchHistoryFile{}, errLibraryStorage
		}
	}
	if file.Items == nil {
		file.Items = []SearchHistoryItem{}
	}
	return file, nil
}

func (s *LocalStore) loadSearchHistoryLocked() {
	raw, err := os.ReadFile(s.searchHistoryPath())
	if errors.Is(err, os.ErrNotExist) {
		s.searchHistory = []SearchHistoryItem{}
		return
	}
	if err != nil {
		s.searchHistoryReadOnly = true
		s.searchHistory = []SearchHistoryItem{}
		return
	}
	file, decErr := decodeSearchHistoryFile(raw)
	if decErr != nil {
		s.searchHistoryReadOnly = true
		s.searchHistory = []SearchHistoryItem{}
		return
	}
	s.searchHistory = normalizeSearchHistoryItems(file.Items)
}

func (s *LocalStore) ListSearchHistory() []SearchHistoryItem {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if len(s.searchHistory) == 0 {
		return []SearchHistoryItem{}
	}
	return slices.Clone(s.searchHistory)
}

func (s *LocalStore) MutateSearchHistory(action, query, kind, sourceID string) ([]SearchHistoryItem, error) {
	var srcPtr *string
	if strings.TrimSpace(sourceID) != "" {
		trimmed := strings.TrimSpace(sourceID)
		srcPtr = &trimmed
	}
	return s.MutateSearchHistoryWithSource(action, query, kind, srcPtr)
}

func (s *LocalStore) MutateSearchHistoryWithSource(action, query, kind string, sourceFilter *string) ([]SearchHistoryItem, error) {
	action = strings.TrimSpace(action)
	sourceID := ""
	hasSourceFilter := sourceFilter != nil
	if sourceFilter != nil {
		sourceID = strings.TrimSpace(*sourceFilter)
	}
	switch action {
	case "record":
		q := strings.TrimSpace(query)
		if q == "" || strings.ContainsAny(q+sourceID, "\x00\r\n") {
			return nil, errLibraryInvalid
		}
		k := cmp.Or(strings.TrimSpace(kind), "search")
		if !slices.Contains(validSearchHistoryKinds, k) {
			return nil, errLibraryInvalid
		}

		s.mu.Lock()
		defer s.mu.Unlock()
		if s.searchHistoryReadOnly {
			return nil, errLibraryStorage
		}
		next := make([]SearchHistoryItem, 0, min(len(s.searchHistory)+1, maxSearchHistoryItems))
		next = append(next, SearchHistoryItem{
			Query:       q,
			Kind:        k,
			SourceID:    sourceID,
			UpdatedAtMs: time.Now().UnixMilli(),
		})
		targetKey := searchHistoryKey(k, sourceID, q)
		for _, item := range s.searchHistory {
			if searchHistoryKey(item.Kind, item.SourceID, item.Query) == targetKey {
				continue
			}
			next = append(next, item)
			if len(next) >= maxSearchHistoryItems {
				break
			}
		}
		if err := writeJSONAtomic(s.searchHistoryPath(), searchHistoryFile{
			SchemaVersion: searchHistorySchemaVersion,
			Items:         next,
		}); err != nil {
			return nil, errLibraryStorage
		}
		s.searchHistory = next
		return slices.Clone(s.searchHistory), nil

	case "delete":
		q := strings.TrimSpace(query)
		if q == "" {
			return nil, errLibraryInvalid
		}
		k := strings.TrimSpace(kind)
		if k != "" && !slices.Contains(validSearchHistoryKinds, k) {
			return nil, errLibraryInvalid
		}

		s.mu.Lock()
		defer s.mu.Unlock()
		if s.searchHistoryReadOnly {
			return nil, errLibraryStorage
		}
		next := make([]SearchHistoryItem, 0, len(s.searchHistory))
		for _, item := range s.searchHistory {
			if strings.EqualFold(strings.TrimSpace(item.Query), q) &&
				(k == "" || item.Kind == k) &&
				(!hasSourceFilter || item.SourceID == sourceID) {
				continue
			}
			next = append(next, item)
		}
		if err := writeJSONAtomic(s.searchHistoryPath(), searchHistoryFile{
			SchemaVersion: searchHistorySchemaVersion,
			Items:         next,
		}); err != nil {
			return nil, errLibraryStorage
		}
		s.searchHistory = next
		return slices.Clone(s.searchHistory), nil

	case "clear":
		s.mu.Lock()
		defer s.mu.Unlock()
		if s.searchHistoryReadOnly {
			return nil, errLibraryStorage
		}
		next := []SearchHistoryItem{}
		if err := writeJSONAtomic(s.searchHistoryPath(), searchHistoryFile{
			SchemaVersion: searchHistorySchemaVersion,
			Items:         next,
		}); err != nil {
			return nil, errLibraryStorage
		}
		s.searchHistory = next
		return []SearchHistoryItem{}, nil

	default:
		return nil, errLibraryInvalid
	}
}
