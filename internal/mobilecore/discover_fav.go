package mobilecore

import (
	"bytes"
	"cmp"
	"encoding/json"
	"errors"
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
	readLaterSchemaVersion       = 1
	searchShortcutsSchemaVersion = 1
	keywordBlocksSchemaVersion   = 1

	maxSearchShortcuts = 50
	maxKeywordBlocks   = 200
)

var (
	validSearchShortcutKinds   = []string{"search", "tag", "category", "ranking", "weekly", "id"}
	validSearchShortcutPeriods = []string{"", "day", "week", "month", "all"}
	validBlockMatchTypes       = []string{"contains", "word", "tag_exact"}
	validBlockScopes           = []string{"all", "title", "author", "tag"}
)

type readLaterFile struct {
	SchemaVersion int              `json:"schemaVersion"`
	Items         []ReadLaterEntry `json:"items"`
}

type searchShortcutsFile struct {
	SchemaVersion int              `json:"schemaVersion"`
	Items         []SearchShortcut `json:"items"`
}

type keywordBlocksFile struct {
	SchemaVersion int                `json:"schemaVersion"`
	Items         []KeywordBlockRule `json:"items"`
}

type readLaterActionRequest struct {
	Action   string           `json:"action"`
	Items    []ReadLaterEntry `json:"items"`
	BookKeys []string         `json:"bookKeys"`
	Category string           `json:"category"`
}

type saveKeywordBlockRequest struct {
	ID          string `json:"id"`
	Pattern     string `json:"pattern"`
	MatchType   string `json:"matchType"`
	Scope       string `json:"scope"`
	Enabled     *bool  `json:"enabled"`
	CreatedAtMs int64  `json:"createdAtMs"`
}

func (s *LocalStore) readLaterPath() string {
	return filepath.Join(s.root, "read-later.json")
}

func (s *LocalStore) searchShortcutsPath() string {
	return filepath.Join(s.root, "search-shortcuts.json")
}

func (s *LocalStore) keywordBlocksPath() string {
	return filepath.Join(s.root, "keyword-blocks.json")
}

func cloneReadLaterEntryClean(entry ReadLaterEntry) ReadLaterEntry {
	entry.Title = strings.TrimSpace(entry.Title)
	entry.CoverURL = strings.TrimSpace(entry.CoverURL)
	entry.AltCoverURL = strings.TrimSpace(entry.AltCoverURL)
	if isCustomCoverURL(entry.CoverURL) {
		entry.CoverURL = ""
	}
	entry.Authors = slices.Clone(entry.Authors)
	entry.Tags = slices.Clone(entry.Tags)
	entry.DefaultMode = cmp.Or(strings.TrimSpace(entry.DefaultMode), DefaultReadingModeForSource(entry.SourceID))
	return entry
}

func cloneReadLaterMap(src map[string]ReadLaterEntry) map[string]ReadLaterEntry {
	out := make(map[string]ReadLaterEntry, len(src))
	for k, v := range src {
		out[k] = cloneReadLaterEntryClean(v)
	}
	return out
}

func readLaterEntryEqual(a, b ReadLaterEntry) bool {
	ca, cb := cloneReadLaterEntryClean(a), cloneReadLaterEntryClean(b)
	return ca.BookKey == cb.BookKey &&
		ca.SourceID == cb.SourceID &&
		ca.BookID == cb.BookID &&
		ca.Title == cb.Title &&
		ca.CoverURL == cb.CoverURL &&
		ca.AltCoverURL == cb.AltCoverURL &&
		slices.Equal(ca.Authors, cb.Authors) &&
		slices.Equal(ca.Tags, cb.Tags) &&
		ca.DefaultMode == cb.DefaultMode &&
		ca.AddedAtMs == cb.AddedAtMs
}

func validReadLaterEntry(entry ReadLaterEntry) bool {
	if !validCatalogBook(entry.SourceID, entry.BookID) || entry.BookKey != BookKey(entry.SourceID, entry.BookID) {
		return false
	}
	title := strings.TrimSpace(entry.Title)
	if title == "" || strings.ContainsRune(title, '\x00') {
		return false
	}
	if strings.ContainsAny(entry.CoverURL+entry.AltCoverURL, "\x00\r\n") || entry.AddedAtMs < 0 {
		return false
	}
	mode := cmp.Or(strings.TrimSpace(entry.DefaultMode), DefaultReadingModeForSource(entry.SourceID))
	if mode != "webtoon" && mode != "paged" {
		return false
	}
	for _, a := range entry.Authors {
		if strings.ContainsRune(a, '\x00') {
			return false
		}
	}
	for _, tag := range entry.Tags {
		if strings.ContainsRune(tag, '\x00') {
			return false
		}
	}
	return true
}

func sortReadLaterEntries(items []ReadLaterEntry) {
	slices.SortFunc(items, func(a, b ReadLaterEntry) int {
		return cmp.Or(
			cmp.Compare(b.AddedAtMs, a.AddedAtMs),
			cmp.Compare(a.Title, b.Title),
			cmp.Compare(a.BookKey, b.BookKey),
		)
	})
}

func decodeReadLaterFile(raw []byte) (map[string]ReadLaterEntry, error) {
	fields, err := settingsObject(raw)
	if err != nil || fields["schemaVersion"] == nil {
		return nil, errLibraryStorage
	}
	var file readLaterFile
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&file); err != nil || dec.Decode(new(any)) != io.EOF || file.SchemaVersion != readLaterSchemaVersion {
		return nil, errLibraryStorage
	}
	out := make(map[string]ReadLaterEntry, len(file.Items))
	for _, item := range file.Items {
		if item.BookKey == "" {
			item.BookKey = BookKey(item.SourceID, item.BookID)
		}
		if !validReadLaterEntry(item) {
			return nil, errLibraryStorage
		}
		if _, dup := out[item.BookKey]; dup {
			return nil, errLibraryStorage
		}
		out[item.BookKey] = cloneReadLaterEntryClean(item)
	}
	return out, nil
}

func (s *LocalStore) loadReadLaterLocked() {
	raw, err := os.ReadFile(s.readLaterPath())
	if errors.Is(err, os.ErrNotExist) {
		s.readLater = map[string]ReadLaterEntry{}
		return
	}
	if err != nil {
		s.readLaterReadOnly = true
		s.readLater = map[string]ReadLaterEntry{}
		return
	}
	items, decErr := decodeReadLaterFile(raw)
	if decErr != nil {
		s.readLaterReadOnly = true
		s.readLater = map[string]ReadLaterEntry{}
		return
	}
	s.readLater = items
}

func (s *LocalStore) persistReadLaterLocked(next map[string]ReadLaterEntry) error {
	if s.readLaterReadOnly {
		return errLibraryStorage
	}
	list := make([]ReadLaterEntry, 0, len(next))
	for _, entry := range next {
		list = append(list, cloneReadLaterEntryClean(entry))
	}
	sortReadLaterEntries(list)
	return writeJSONAtomic(s.readLaterPath(), readLaterFile{
		SchemaVersion: readLaterSchemaVersion,
		Items:         list,
	})
}

func (s *LocalStore) ListReadLater() []ReadLaterEntry {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.listReadLaterLocked()
}

func (s *LocalStore) listReadLaterLocked() []ReadLaterEntry {
	out := make([]ReadLaterEntry, 0, len(s.readLater))
	for _, entry := range s.readLater {
		entry.Authors = slices.Clone(entry.Authors)
		entry.Tags = slices.Clone(entry.Tags)
		if coverURL := s.activeCustomCoverURLLocked(entry.BookKey); coverURL != "" {
			entry.CoverURL = coverURL
		}
		out = append(out, entry)
	}
	sortReadLaterEntries(out)
	return out
}

func (s *LocalStore) resolveOriginalCoverLocked(bookKey, incoming string) string {
	incoming = strings.TrimSpace(incoming)
	if !isCustomCoverURL(incoming) {
		return incoming
	}
	if existing, ok := s.readLater[bookKey]; ok && !isCustomCoverURL(existing.CoverURL) && existing.CoverURL != "" {
		return existing.CoverURL
	}
	if shelfItem, ok := s.shelf[bookKey]; ok && !isCustomCoverURL(shelfItem.CoverURL) && shelfItem.CoverURL != "" {
		return shelfItem.CoverURL
	}
	if meta, err := s.readBookMeta(bookKey); err == nil && !isCustomCoverURL(meta.CoverURL) && meta.CoverURL != "" {
		return meta.CoverURL
	}
	return ""
}

func sanitizeTargetBookKeys(rawKeys []string) ([]string, bool) {
	if len(rawKeys) == 0 {
		return nil, false
	}
	out := make([]string, 0, len(rawKeys))
	seen := make(map[string]bool, len(rawKeys))
	for _, raw := range rawKeys {
		k := strings.TrimSpace(raw)
		if k == "" || strings.ContainsAny(k, "\x00\r\n") {
			return nil, false
		}
		if !seen[k] {
			seen[k] = true
			out = append(out, k)
		}
	}
	return out, true
}

func (s *LocalStore) MutateReadLater(req readLaterActionRequest) ([]ReadLaterEntry, error) {
	action := strings.TrimSpace(req.Action)
	nowMs := time.Now().UnixMilli()

	switch action {
	case "upsert":
		if len(req.Items) == 0 || len(req.BookKeys) > 0 || strings.TrimSpace(req.Category) != "" {
			return nil, errLibraryInvalid
		}
		normalized := make([]ReadLaterEntry, 0, len(req.Items))
		for _, item := range req.Items {
			if item.BookKey == "" {
				item.BookKey = BookKey(item.SourceID, item.BookID)
			}
			if !validReadLaterEntry(item) {
				return nil, errLibraryInvalid
			}
			normalized = append(normalized, item)
		}

		s.mu.Lock()
		defer s.mu.Unlock()
		if s.readLaterReadOnly {
			return nil, errLibraryStorage
		}
		next := cloneReadLaterMap(s.readLater)
		for _, item := range normalized {
			origCover := s.resolveOriginalCoverLocked(item.BookKey, item.CoverURL)
			clean := cloneReadLaterEntryClean(item)
			clean.CoverURL = origCover
			if existing, ok := next[clean.BookKey]; ok {
				clean.CoverURL = cmp.Or(clean.CoverURL, existing.CoverURL)
				clean.AltCoverURL = cmp.Or(clean.AltCoverURL, existing.AltCoverURL)
				if len(clean.Authors) == 0 && len(existing.Authors) > 0 {
					clean.Authors = slices.Clone(existing.Authors)
				}
				if len(clean.Tags) == 0 && len(existing.Tags) > 0 {
					clean.Tags = slices.Clone(existing.Tags)
				}
				if clean.AddedAtMs == 0 {
					clean.AddedAtMs = cmp.Or(existing.AddedAtMs, nowMs)
				}
			} else if clean.AddedAtMs == 0 {
				clean.AddedAtMs = nowMs
			}
			next[clean.BookKey] = clean
		}
		if err := s.persistReadLaterLocked(next); err != nil {
			return nil, errLibraryStorage
		}
		s.readLater = next
		return s.listReadLaterLocked(), nil

	case "remove":
		keys, ok := sanitizeTargetBookKeys(req.BookKeys)
		if !ok || len(req.Items) > 0 {
			return nil, errLibraryInvalid
		}
		s.mu.Lock()
		defer s.mu.Unlock()
		if s.readLaterReadOnly {
			return nil, errLibraryStorage
		}
		next := cloneReadLaterMap(s.readLater)
		for _, k := range keys {
			delete(next, k)
		}
		if err := s.persistReadLaterLocked(next); err != nil {
			return nil, errLibraryStorage
		}
		s.readLater = next
		return s.listReadLaterLocked(), nil

	case "clear":
		if len(req.Items) > 0 || len(req.BookKeys) > 0 {
			return nil, errLibraryInvalid
		}
		s.mu.Lock()
		defer s.mu.Unlock()
		if s.readLaterReadOnly {
			return nil, errLibraryStorage
		}
		next := map[string]ReadLaterEntry{}
		if err := s.persistReadLaterLocked(next); err != nil {
			return nil, errLibraryStorage
		}
		s.readLater = next
		return []ReadLaterEntry{}, nil

	case "move_to_shelf":
		keys, ok := sanitizeTargetBookKeys(req.BookKeys)
		if !ok || len(req.Items) > 0 {
			return nil, errLibraryInvalid
		}
		category := cmp.Or(strings.TrimSpace(req.Category), "默认")
		if strings.ContainsAny(category, "\x00\r\n") {
			return nil, errLibraryInvalid
		}

		s.mu.Lock()
		defer s.mu.Unlock()
		if s.readLaterReadOnly || s.shelfReadOnly {
			return nil, errLibraryStorage
		}
		nextShelf := maps.Clone(s.shelf)
		nextReadLater := cloneReadLaterMap(s.readLater)
		shelfDirty := false
		rlDirty := false

		for _, k := range keys {
			rl, exists := nextReadLater[k]
			if !exists {
				continue
			}
			if _, inShelf := nextShelf[k]; !inShelf {
				nextShelf[k] = ShelfEntry{
					BookKey:     rl.BookKey,
					SourceID:    rl.SourceID,
					BookID:      rl.BookID,
					Title:       rl.Title,
					CoverURL:    s.resolveOriginalCoverLocked(rl.BookKey, rl.CoverURL),
					AltCoverURL: rl.AltCoverURL,
					Authors:     slices.Clone(rl.Authors),
					Tags:        slices.Clone(rl.Tags),
					DefaultMode: cmp.Or(rl.DefaultMode, DefaultReadingModeForSource(rl.SourceID)),
					Category:    category,
					AddedAtMs:   nowMs,
				}
				shelfDirty = true
			}
			delete(nextReadLater, k)
			rlDirty = true
		}

		if shelfDirty {
			if err := s.commitShelfLocked(nextShelf); err != nil {
				return nil, errLibraryStorage
			}
		}
		if rlDirty {
			if err := s.persistReadLaterLocked(nextReadLater); err != nil {
				return nil, errLibraryStorage
			}
			s.readLater = nextReadLater
			s.shelfView = nil
		}
		return s.listReadLaterLocked(), nil

	default:
		return nil, errLibraryInvalid
	}
}

// makeSearchShortcutID 生成搜索快捷方式幂等主键，严格保留 kind（纯数字 "search" 绝不改写为 "id"）。
func makeSearchShortcutID(kind, query, period, sourceID string) string {
	return StableHash(kind + "\x00" + strings.ToLower(strings.TrimSpace(query)) + "\x00" + period + "\x00" + sourceID)
}

func sortSearchShortcuts(items []SearchShortcut) {
	slices.SortFunc(items, func(a, b SearchShortcut) int {
		return cmp.Or(
			cmp.Compare(b.CreatedAtMs, a.CreatedAtMs),
			cmp.Compare(a.ID, b.ID),
		)
	})
}

func normalizeAndValidateShortcut(in SearchShortcut) (SearchShortcut, bool) {
	label := strings.TrimSpace(in.Label)
	if label == "" || len(label) > 256 || strings.ContainsAny(label, "\x00\r\n") {
		return SearchShortcut{}, false
	}
	kind := cmp.Or(strings.TrimSpace(in.Kind), "search")
	if !slices.Contains(validSearchShortcutKinds, kind) {
		return SearchShortcut{}, false
	}
	query := strings.TrimSpace(in.Query)
	if len(query) > 1024 || strings.ContainsAny(query, "\x00\r\n") {
		return SearchShortcut{}, false
	}
	if (kind == "search" || kind == "tag" || kind == "id") && query == "" {
		return SearchShortcut{}, false
	}
	period := strings.TrimSpace(in.Period)
	if !slices.Contains(validSearchShortcutPeriods, period) {
		return SearchShortcut{}, false
	}
	sourceID := cmp.Or(strings.TrimSpace(in.SourceID), "all")
	if len(sourceID) > 128 || strings.Contains(sourceID, "::") || strings.ContainsAny(sourceID, "\x00\r\n") {
		return SearchShortcut{}, false
	}
	if in.CreatedAtMs < 0 {
		return SearchShortcut{}, false
	}
	id := strings.TrimSpace(in.ID)
	if id != "" && (id != in.ID || len(id) > 128 || strings.ContainsAny(id, "\x00\r\n")) {
		return SearchShortcut{}, false
	}
	return SearchShortcut{
		ID:          id,
		Label:       label,
		Kind:        kind,
		Query:       query,
		Period:      period,
		SourceID:    sourceID,
		CreatedAtMs: in.CreatedAtMs,
	}, true
}

func decodeSearchShortcutsFile(raw []byte) ([]SearchShortcut, error) {
	fields, err := settingsObject(raw)
	if err != nil || fields["schemaVersion"] == nil {
		return nil, errLibraryStorage
	}
	var file searchShortcutsFile
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&file); err != nil || dec.Decode(new(any)) != io.EOF ||
		file.SchemaVersion != searchShortcutsSchemaVersion || len(file.Items) > maxSearchShortcuts {
		return nil, errLibraryStorage
	}
	seen := make(map[string]bool, len(file.Items))
	out := make([]SearchShortcut, 0, len(file.Items))
	for _, item := range file.Items {
		sc, ok := normalizeAndValidateShortcut(item)
		if !ok {
			return nil, errLibraryStorage
		}
		expectedID := makeSearchShortcutID(sc.Kind, sc.Query, sc.Period, sc.SourceID)
		if sc.ID == "" {
			sc.ID = expectedID
		} else if sc.ID != expectedID {
			return nil, errLibraryStorage
		}
		if seen[sc.ID] {
			return nil, errLibraryStorage
		}
		seen[sc.ID] = true
		out = append(out, sc)
	}
	sortSearchShortcuts(out)
	return out, nil
}

func (s *LocalStore) loadSearchShortcutsLocked() {
	raw, err := os.ReadFile(s.searchShortcutsPath())
	if errors.Is(err, os.ErrNotExist) {
		s.searchShortcuts = []SearchShortcut{}
		return
	}
	if err != nil {
		s.searchShortcutsReadOnly = true
		s.searchShortcuts = []SearchShortcut{}
		return
	}
	items, decErr := decodeSearchShortcutsFile(raw)
	if decErr != nil {
		s.searchShortcutsReadOnly = true
		s.searchShortcuts = []SearchShortcut{}
		return
	}
	s.searchShortcuts = items
}

func (s *LocalStore) persistSearchShortcutsLocked(next []SearchShortcut) error {
	if s.searchShortcutsReadOnly {
		return errLibraryStorage
	}
	if next == nil {
		next = []SearchShortcut{}
	}
	return writeJSONAtomic(s.searchShortcutsPath(), searchShortcutsFile{
		SchemaVersion: searchShortcutsSchemaVersion,
		Items:         next,
	})
}

func (s *LocalStore) ListSearchShortcuts() []SearchShortcut {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if len(s.searchShortcuts) == 0 {
		return []SearchShortcut{}
	}
	return slices.Clone(s.searchShortcuts)
}

func (s *LocalStore) SaveSearchShortcut(draft SearchShortcut) (SearchShortcut, []SearchShortcut, error) {
	sc, ok := normalizeAndValidateShortcut(draft)
	if !ok {
		return SearchShortcut{}, nil, errLibraryInvalid
	}
	targetID := makeSearchShortcutID(sc.Kind, sc.Query, sc.Period, sc.SourceID)
	oldID := sc.ID
	sc.ID = targetID
	nowMs := time.Now().UnixMilli()

	s.mu.Lock()
	defer s.mu.Unlock()
	if s.searchShortcutsReadOnly {
		return SearchShortcut{}, nil, errLibraryStorage
	}

	next := make([]SearchShortcut, 0, len(s.searchShortcuts)+1)
	var prevCreated int64
	matched := false
	for _, cur := range s.searchShortcuts {
		if cur.ID == targetID {
			prevCreated = cur.CreatedAtMs
			matched = true
			continue
		}
		if oldID != "" && oldID != targetID && cur.ID == oldID {
			prevCreated = cmp.Or(prevCreated, cur.CreatedAtMs)
			continue
		}
		next = append(next, cur)
	}
	if !matched && len(next) >= maxSearchShortcuts {
		return SearchShortcut{}, nil, errLibraryInvalid
	}
	if sc.CreatedAtMs == 0 {
		sc.CreatedAtMs = cmp.Or(prevCreated, nowMs)
	}
	next = append(next, sc)
	sortSearchShortcuts(next)

	if err := s.persistSearchShortcutsLocked(next); err != nil {
		return SearchShortcut{}, nil, errLibraryStorage
	}
	s.searchShortcuts = next
	return sc, slices.Clone(next), nil
}

func (s *LocalStore) DeleteSearchShortcut(id string, clearAll bool) ([]SearchShortcut, error) {
	id = strings.TrimSpace(id)
	if !clearAll && (id == "" || strings.ContainsAny(id, "\x00\r\n")) {
		return nil, errLibraryInvalid
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	if s.searchShortcutsReadOnly {
		return nil, errLibraryStorage
	}

	var next []SearchShortcut
	if clearAll {
		next = []SearchShortcut{}
	} else {
		next = make([]SearchShortcut, 0, len(s.searchShortcuts))
		for _, cur := range s.searchShortcuts {
			if cur.ID == id {
				continue
			}
			next = append(next, cur)
		}
	}
	if err := s.persistSearchShortcutsLocked(next); err != nil {
		return nil, errLibraryStorage
	}
	s.searchShortcuts = next
	return slices.Clone(next), nil
}

func makeKeywordBlockID(matchType, scope, pattern string) string {
	return StableHash(matchType + "\x00" + scope + "\x00" + strings.ToLower(strings.TrimSpace(pattern)))
}

func keywordBlockSemanticKey(rule KeywordBlockRule) string {
	return rule.MatchType + "\x00" + rule.Scope + "\x00" + strings.ToLower(strings.TrimSpace(rule.Pattern))
}

func sortKeywordBlocks(items []KeywordBlockRule) {
	slices.SortFunc(items, func(a, b KeywordBlockRule) int {
		return cmp.Or(
			cmp.Compare(b.CreatedAtMs, a.CreatedAtMs),
			cmp.Compare(a.ID, b.ID),
		)
	})
}

func normalizeAndValidateBlockRule(in KeywordBlockRule) (KeywordBlockRule, bool) {
	pattern := strings.TrimSpace(in.Pattern)
	if pattern == "" || len(pattern) > 256 || strings.ContainsAny(pattern, "\x00\r\n") {
		return KeywordBlockRule{}, false
	}
	matchType := cmp.Or(strings.TrimSpace(in.MatchType), "contains")
	if !slices.Contains(validBlockMatchTypes, matchType) {
		return KeywordBlockRule{}, false
	}
	scope := cmp.Or(strings.TrimSpace(in.Scope), "all")
	if !slices.Contains(validBlockScopes, scope) {
		return KeywordBlockRule{}, false
	}
	if in.CreatedAtMs < 0 {
		return KeywordBlockRule{}, false
	}
	id := strings.TrimSpace(in.ID)
	if id != "" && (id != in.ID || len(id) > 128 || strings.ContainsAny(id, "\x00\r\n")) {
		return KeywordBlockRule{}, false
	}
	return KeywordBlockRule{
		ID:          id,
		Pattern:     pattern,
		MatchType:   matchType,
		Scope:       scope,
		Enabled:     in.Enabled,
		CreatedAtMs: in.CreatedAtMs,
	}, true
}

func decodeKeywordBlocksFile(raw []byte) ([]KeywordBlockRule, error) {
	fields, err := settingsObject(raw)
	if err != nil || fields["schemaVersion"] == nil {
		return nil, errLibraryStorage
	}
	var file keywordBlocksFile
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&file); err != nil || dec.Decode(new(any)) != io.EOF ||
		file.SchemaVersion != keywordBlocksSchemaVersion || len(file.Items) > maxKeywordBlocks {
		return nil, errLibraryStorage
	}
	seenID := make(map[string]bool, len(file.Items))
	out := make([]KeywordBlockRule, 0, len(file.Items))
	for _, item := range file.Items {
		rule, ok := normalizeAndValidateBlockRule(item)
		if !ok {
			return nil, errLibraryStorage
		}
		if rule.ID == "" {
			rule.ID = makeKeywordBlockID(rule.MatchType, rule.Scope, rule.Pattern)
		}
		if seenID[rule.ID] {
			return nil, errLibraryStorage
		}
		seenID[rule.ID] = true
		out = append(out, rule)
	}
	sortKeywordBlocks(out)
	return out, nil
}

func (s *LocalStore) loadKeywordBlocksLocked() {
	raw, err := os.ReadFile(s.keywordBlocksPath())
	if errors.Is(err, os.ErrNotExist) {
		s.keywordBlocks = []KeywordBlockRule{}
		return
	}
	if err != nil {
		s.keywordBlocksReadOnly = true
		s.keywordBlocks = []KeywordBlockRule{}
		return
	}
	items, decErr := decodeKeywordBlocksFile(raw)
	if decErr != nil {
		s.keywordBlocksReadOnly = true
		s.keywordBlocks = []KeywordBlockRule{}
		return
	}
	s.keywordBlocks = items
}

func (s *LocalStore) persistKeywordBlocksLocked(next []KeywordBlockRule) error {
	if s.keywordBlocksReadOnly {
		return errLibraryStorage
	}
	if next == nil {
		next = []KeywordBlockRule{}
	}
	return writeJSONAtomic(s.keywordBlocksPath(), keywordBlocksFile{
		SchemaVersion: keywordBlocksSchemaVersion,
		Items:         next,
	})
}

func (s *LocalStore) ListKeywordBlocks() []KeywordBlockRule {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if len(s.keywordBlocks) == 0 {
		return []KeywordBlockRule{}
	}
	return slices.Clone(s.keywordBlocks)
}

func (s *LocalStore) SaveKeywordBlock(req saveKeywordBlockRequest) (KeywordBlockRule, []KeywordBlockRule, error) {
	defaultEnabled := true
	if req.Enabled != nil {
		defaultEnabled = *req.Enabled
	}
	base, ok := normalizeAndValidateBlockRule(KeywordBlockRule{
		ID:          req.ID,
		Pattern:     req.Pattern,
		MatchType:   req.MatchType,
		Scope:       req.Scope,
		Enabled:     defaultEnabled,
		CreatedAtMs: req.CreatedAtMs,
	})
	if !ok {
		return KeywordBlockRule{}, nil, errLibraryInvalid
	}
	nowMs := time.Now().UnixMilli()

	s.mu.Lock()
	defer s.mu.Unlock()
	if s.keywordBlocksReadOnly {
		return KeywordBlockRule{}, nil, errLibraryStorage
	}

	editIdx := -1
	if base.ID != "" {
		editIdx = slices.IndexFunc(s.keywordBlocks, func(cur KeywordBlockRule) bool {
			return cur.ID == base.ID
		})
	}

	var saved KeywordBlockRule
	next := make([]KeywordBlockRule, 0, len(s.keywordBlocks)+1)

	if editIdx >= 0 {
		// 指定了已存在的 id：原地编辑 pattern / matchType / scope / enabled，保留原稳定 id。
		prev := s.keywordBlocks[editIdx]
		enabled := prev.Enabled
		if req.Enabled != nil {
			enabled = *req.Enabled
		}
		createdAt := base.CreatedAtMs
		if createdAt == 0 {
			createdAt = cmp.Or(prev.CreatedAtMs, nowMs)
		}
		saved = KeywordBlockRule{
			ID:          prev.ID,
			Pattern:     base.Pattern,
			MatchType:   base.MatchType,
			Scope:       base.Scope,
			Enabled:     enabled,
			CreatedAtMs: createdAt,
		}
		semKey := keywordBlockSemanticKey(saved)
		for i, cur := range s.keywordBlocks {
			if i == editIdx || keywordBlockSemanticKey(cur) == semKey {
				continue
			}
			next = append(next, cur)
		}
		next = append(next, saved)
	} else {
		computedID := makeKeywordBlockID(base.MatchType, base.Scope, base.Pattern)
		if base.ID != "" && !isValidStableHash(base.ID) {
			return KeywordBlockRule{}, nil, errLibraryInvalid
		}
		targetID := cmp.Or(base.ID, computedID)
		semKey := keywordBlockSemanticKey(base)

		matchIdx := slices.IndexFunc(s.keywordBlocks, func(cur KeywordBlockRule) bool {
			return cur.ID == targetID || cur.ID == computedID || keywordBlockSemanticKey(cur) == semKey
		})
		if matchIdx >= 0 {
			prev := s.keywordBlocks[matchIdx]
			enabled := prev.Enabled
			if req.Enabled != nil {
				enabled = *req.Enabled
			}
			createdAt := base.CreatedAtMs
			if createdAt == 0 {
				createdAt = cmp.Or(prev.CreatedAtMs, nowMs)
			}
			saved = KeywordBlockRule{
				ID:          prev.ID,
				Pattern:     base.Pattern,
				MatchType:   base.MatchType,
				Scope:       base.Scope,
				Enabled:     enabled,
				CreatedAtMs: createdAt,
			}
			for i, cur := range s.keywordBlocks {
				if i == matchIdx {
					continue
				}
				next = append(next, cur)
			}
			next = append(next, saved)
		} else {
			if len(s.keywordBlocks) >= maxKeywordBlocks {
				return KeywordBlockRule{}, nil, errLibraryInvalid
			}
			saved = KeywordBlockRule{
				ID:          targetID,
				Pattern:     base.Pattern,
				MatchType:   base.MatchType,
				Scope:       base.Scope,
				Enabled:     defaultEnabled,
				CreatedAtMs: cmp.Or(base.CreatedAtMs, nowMs),
			}
			next = append(slices.Clone(s.keywordBlocks), saved)
		}
	}

	sortKeywordBlocks(next)
	if err := s.persistKeywordBlocksLocked(next); err != nil {
		return KeywordBlockRule{}, nil, errLibraryStorage
	}
	s.keywordBlocks = next
	return saved, slices.Clone(next), nil
}

func (s *LocalStore) DeleteKeywordBlock(id string) ([]KeywordBlockRule, error) {
	id = strings.TrimSpace(id)
	if id == "" || strings.ContainsAny(id, "\x00\r\n") {
		return nil, errLibraryInvalid
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	if s.keywordBlocksReadOnly {
		return nil, errLibraryStorage
	}

	next := make([]KeywordBlockRule, 0, len(s.keywordBlocks))
	for _, cur := range s.keywordBlocks {
		if cur.ID == id {
			continue
		}
		next = append(next, cur)
	}
	if err := s.persistKeywordBlocksLocked(next); err != nil {
		return nil, errLibraryStorage
	}
	s.keywordBlocks = next
	return slices.Clone(next), nil
}

func (s *Server) registerDiscoverFavRoutes(mux *http.ServeMux) {
	mux.HandleFunc("GET /v1/read-later", func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, http.StatusOK, map[string]any{"items": s.svc.Store().ListReadLater()})
	})

	mux.HandleFunc("POST /v1/read-later", func(w http.ResponseWriter, r *http.Request) {
		var req readLaterActionRequest
		dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4<<20))
		dec.DisallowUnknownFields()
		if err := dec.Decode(&req); err != nil || dec.Decode(new(any)) != io.EOF {
			writeLibraryError(w, errLibraryInvalid)
			return
		}
		items, err := s.svc.Store().MutateReadLater(req)
		if err != nil {
			writeLibraryError(w, err)
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"items": items})
	})

	mux.HandleFunc("GET /v1/search/shortcuts", func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, http.StatusOK, map[string]any{"items": s.svc.Store().ListSearchShortcuts()})
	})

	mux.HandleFunc("POST /v1/search/shortcuts", func(w http.ResponseWriter, r *http.Request) {
		var req SearchShortcut
		dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20))
		dec.DisallowUnknownFields()
		if err := dec.Decode(&req); err != nil || dec.Decode(new(any)) != io.EOF {
			writeLibraryError(w, errLibraryInvalid)
			return
		}
		item, items, err := s.svc.Store().SaveSearchShortcut(req)
		if err != nil {
			writeLibraryError(w, err)
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"item": item, "items": items})
	})

	mux.HandleFunc("DELETE /v1/search/shortcuts", func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		allParam := strings.TrimSpace(q.Get("all"))
		clearAll := allParam == "1" || strings.EqualFold(allParam, "true")
		if allParam != "" && !clearAll {
			writeLibraryError(w, errLibraryInvalid)
			return
		}
		items, err := s.svc.Store().DeleteSearchShortcut(q.Get("id"), clearAll)
		if err != nil {
			writeLibraryError(w, err)
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"items": items})
	})

	mux.HandleFunc("GET /v1/blocks", func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, http.StatusOK, map[string]any{"items": s.svc.Store().ListKeywordBlocks()})
	})

	mux.HandleFunc("POST /v1/blocks", func(w http.ResponseWriter, r *http.Request) {
		var req saveKeywordBlockRequest
		dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20))
		dec.DisallowUnknownFields()
		if err := dec.Decode(&req); err != nil || dec.Decode(new(any)) != io.EOF {
			writeLibraryError(w, errLibraryInvalid)
			return
		}
		item, items, err := s.svc.Store().SaveKeywordBlock(req)
		if err != nil {
			writeLibraryError(w, err)
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"item": item, "items": items})
	})

	mux.HandleFunc("DELETE /v1/blocks", func(w http.ResponseWriter, r *http.Request) {
		items, err := s.svc.Store().DeleteKeywordBlock(r.URL.Query().Get("id"))
		if err != nil {
			writeLibraryError(w, err)
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"items": items})
	})
}
