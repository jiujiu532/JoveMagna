package mobilecore

import (
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"io"
	"maps"
	"math"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"
	"unicode/utf8"
)

// MarshalJSON 保证当某书存在历史新增记录但已全部标记为已查看（NewlyAddedCount > 0 && UnviewedAddedCount == 0）时，
// 显式输出 `"unviewedAddedCount": 0` 以防客户端将缺省键回退为 NewlyAddedCount；落盘 shelf.json 或无更新时保持 omitempty 零膨胀。
func (e ShelfEntry) MarshalJSON() ([]byte, error) {
	type plain ShelfEntry
	if e.NewlyAddedCount > 0 && e.UnviewedAddedCount == 0 {
		return json.Marshal(struct {
			plain
			UnviewedAddedCount int `json:"unviewedAddedCount"`
		}{
			plain:              plain(e),
			UnviewedAddedCount: 0,
		})
	}
	return json.Marshal(plain(e))
}

// normalizeShelfCategories 对多分类列表去首尾空白、去重并保序；为空时回退 fallback 或 "默认"。
func normalizeShelfCategories(cats []string, fallback string) []string {
	out := make([]string, 0, max(len(cats), 1))
	seen := make(map[string]bool, len(cats))
	for _, item := range cats {
		clean := strings.TrimSpace(item)
		if clean != "" && !seen[clean] {
			seen[clean] = true
			out = append(out, clean)
		}
	}
	if len(out) == 0 {
		fb := strings.TrimSpace(fallback)
		if fb == "" {
			fb = "默认"
		}
		out = append(out, fb)
	}
	return out
}

func validShelfCategoryName(raw string) (string, bool) {
	clean := strings.TrimSpace(raw)
	if clean == "" || strings.ContainsAny(clean, "\x00\r\n") || utf8.RuneCountInString(clean) > 32 {
		return "", false
	}
	return clean, true
}

type libraryCategoryCommand struct {
	OperationID  string   `json:"operationId"`
	BaseRevision string   `json:"baseRevision,omitempty"`
	Mode         string   `json:"mode"` // "create" | "rename" | "reorder" | "delete"
	Name         string   `json:"name,omitempty"`
	NewName      string   `json:"newName,omitempty"`
	Order        []string `json:"order,omitempty"`
}

func (s *Server) handleLibraryCategories(w http.ResponseWriter, r *http.Request) {
	var cmd libraryCategoryCommand
	if !decodeLibraryRequest(w, r, &cmd) {
		return
	}
	categories, err := s.svc.manageLibraryCategories(cmd)
	if err != nil {
		writeLibraryError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":         true,
		"categories": categories,
	})
}

func (s *Service) manageLibraryCategories(cmd libraryCategoryCommand) ([]string, error) {
	if strings.TrimSpace(cmd.OperationID) == "" {
		return nil, errLibraryInvalid
	}
	data, _ := json.Marshal(cmd)
	receipt := libraryReceipt{cmd.OperationID, StableHash("categories:" + string(data))}

	l := &s.library
	l.batchMu.Lock()
	defer l.batchMu.Unlock()
	for _, prior := range l.applied {
		if prior.id == receipt.id {
			if prior != receipt {
				return nil, errLibraryConflict
			}
			cats := s.store.Settings().ShelfCategories
			if cats == nil {
				cats = []string{}
			}
			return cats, nil
		}
	}

	categories, err := s.store.applyCategoryCommand(cmd)
	if err != nil {
		return nil, err
	}
	l.applied = append(l.applied, receipt)
	if len(l.applied) > 256 {
		l.applied = l.applied[1:]
	}
	return categories, nil
}

func (s *LocalStore) applyCategoryCommand(cmd libraryCategoryCommand) ([]string, error) {
	// 严格遵循全局锁序：settingsMu -> mu
	s.settingsMu.Lock()
	defer s.settingsMu.Unlock()
	s.mu.Lock()
	defer s.mu.Unlock()

	if s.settingsReadOnly || s.settings.Revision == math.MaxInt {
		return nil, errLibraryStorage
	}
	if len(s.shelf) > 0 && strings.TrimSpace(cmd.BaseRevision) != "" &&
		(s.shelfView == nil || cmd.BaseRevision != s.shelfView.Revision) {
		return nil, errLibraryConflict
	}

	nextSettings := s.settings.clone()
	nextShelf := maps.Clone(s.shelf)
	settingsChanged := false
	shelfChanged := false

	switch cmd.Mode {
	case "create":
		name, ok := validShelfCategoryName(cmd.Name)
		if !ok || strings.TrimSpace(cmd.NewName) != "" || len(cmd.Order) > 0 {
			return nil, errLibraryInvalid
		}
		if !slices.Contains(nextSettings.ShelfCategories, name) {
			nextSettings.ShelfCategories = append(nextSettings.ShelfCategories, name)
			settingsChanged = true
		}

	case "rename":
		oldName := strings.TrimSpace(cmd.Name)
		newName, ok := validShelfCategoryName(cmd.NewName)
		if oldName == "" || oldName == "默认" || !ok || len(cmd.Order) > 0 {
			return nil, errLibraryInvalid
		}
		existsInSettings := slices.Contains(nextSettings.ShelfCategories, oldName)
		existsInShelf := false
		for _, entry := range nextShelf {
			if slices.Contains(normalizeShelfCategories(entry.Categories, entry.Category), oldName) {
				existsInShelf = true
				break
			}
		}
		if !existsInSettings && !existsInShelf {
			return nil, errLibraryInvalid
		}
		if oldName != newName {
			rebuilt := make([]string, 0, len(nextSettings.ShelfCategories)+1)
			seen := make(map[string]bool, len(nextSettings.ShelfCategories)+1)
			replacedInSettings := false
			for _, cat := range nextSettings.ShelfCategories {
				if cat == oldName {
					cat = newName
					replacedInSettings = true
				}
				if !seen[cat] {
					seen[cat] = true
					rebuilt = append(rebuilt, cat)
				}
			}
			if !replacedInSettings && !seen[newName] {
				rebuilt = append(rebuilt, newName)
			}
			if !slices.Equal(rebuilt, nextSettings.ShelfCategories) {
				nextSettings.ShelfCategories = rebuilt
				settingsChanged = true
			}
			for key, entry := range nextShelf {
				curr := normalizeShelfCategories(entry.Categories, entry.Category)
				if !slices.Contains(curr, oldName) {
					continue
				}
				updated := make([]string, 0, len(curr))
				for _, cat := range curr {
					if cat == oldName {
						updated = append(updated, newName)
					} else {
						updated = append(updated, cat)
					}
				}
				entry.Categories = normalizeShelfCategories(updated, "默认")
				entry.Category = entry.Categories[0]
				nextShelf[key] = entry
				shelfChanged = true
			}
		}

	case "reorder":
		if len(cmd.Order) == 0 || strings.TrimSpace(cmd.Name) != "" || strings.TrimSpace(cmd.NewName) != "" {
			return nil, errLibraryInvalid
		}
		existingSet := make(map[string]bool, len(nextSettings.ShelfCategories))
		for _, cat := range nextSettings.ShelfCategories {
			existingSet[cat] = true
		}
		rebuilt := make([]string, 0, len(nextSettings.ShelfCategories))
		seen := make(map[string]bool, len(nextSettings.ShelfCategories))
		for _, raw := range cmd.Order {
			clean := strings.TrimSpace(raw)
			if strings.ContainsAny(clean, "\x00\r\n") {
				return nil, errLibraryInvalid
			}
			if clean != "" && existingSet[clean] && !seen[clean] {
				seen[clean] = true
				rebuilt = append(rebuilt, clean)
			}
		}
		// 未出现在 order 中的既有分类（含 "默认"）保留在末尾，绝不丢分类。
		for _, cat := range nextSettings.ShelfCategories {
			if !seen[cat] {
				seen[cat] = true
				rebuilt = append(rebuilt, cat)
			}
		}
		if !slices.Equal(rebuilt, nextSettings.ShelfCategories) {
			nextSettings.ShelfCategories = rebuilt
			settingsChanged = true
		}

	case "delete":
		name := strings.TrimSpace(cmd.Name)
		if name == "" || name == "默认" || strings.TrimSpace(cmd.NewName) != "" || len(cmd.Order) > 0 {
			return nil, errLibraryInvalid
		}
		filtered := make([]string, 0, len(nextSettings.ShelfCategories))
		for _, cat := range nextSettings.ShelfCategories {
			if cat != name {
				filtered = append(filtered, cat)
			}
		}
		if !slices.Equal(filtered, nextSettings.ShelfCategories) {
			nextSettings.ShelfCategories = filtered
			settingsChanged = true
		}
		fellBackToDefault := false
		for key, entry := range nextShelf {
			curr := normalizeShelfCategories(entry.Categories, entry.Category)
			if !slices.Contains(curr, name) {
				continue
			}
			remained := make([]string, 0, len(curr))
			for _, cat := range curr {
				if cat != name {
					remained = append(remained, cat)
				}
			}
			if len(remained) == 0 {
				fellBackToDefault = true
			}
			entry.Categories = normalizeShelfCategories(remained, "默认")
			entry.Category = entry.Categories[0]
			nextShelf[key] = entry
			shelfChanged = true
		}
		if fellBackToDefault && !slices.Contains(nextSettings.ShelfCategories, "默认") {
			nextSettings.ShelfCategories = append([]string{"默认"}, nextSettings.ShelfCategories...)
			settingsChanged = true
		}

	default:
		return nil, errLibraryInvalid
	}

	if shelfChanged && s.shelfReadOnly {
		return nil, errLibraryStorage
	}
	if settingsChanged {
		nextSettings.Revision = s.settings.Revision + 1
		if !nextSettings.valid() {
			return nil, errLibraryInvalid
		}
	}
	if shelfChanged {
		if err := s.commitShelfLocked(nextShelf); err != nil {
			return nil, err
		}
	}
	if settingsChanged {
		if err := s.persistSettings(nextSettings); err != nil {
			return nil, errLibraryStorage
		}
		s.settings = nextSettings
		s.downloadWifiOnly.Store(nextSettings.DownloadWifiOnly)
	}
	out := slices.Clone(s.settings.ShelfCategories)
	if out == nil {
		out = []string{}
	}
	return out, nil
}

type libraryUpdatesInboxResponse struct {
	Items          []libraryUpdate `json:"items"`
	LastViewedAtMs int64           `json:"lastViewedAtMs"`
	UnviewedCount  int             `json:"unviewedCount"`
}

func (s *Service) libraryUpdatesInbox() (libraryUpdatesInboxResponse, error) {
	items, lastViewedAtMs, err := s.store.libraryUpdatesRaw()
	if err != nil {
		return libraryUpdatesInboxResponse{}, err
	}
	type bookState struct {
		marks        chapterMarks
		marksOK      bool
		downloadedID map[string][]ChapterSummary // chapterID -> []chapterIdentity
	}
	states := make(map[string]bookState)
	unviewedCount := 0
	for i := range items {
		u := &items[i]
		st, loaded := states[u.BookKey]
		if !loaded {
			marks, mErr := s.readMarks(u.BookKey)
			dlMap := s.downloader.healthyDownloadedIdentities(u.BookKey)
			st = bookState{
				marks:        marks,
				marksOK:      mErr == nil,
				downloadedID: dlMap,
			}
			states[u.BookKey] = st
		}
		if st.marksOK {
			u.ReadState = cmp.Or(st.marks.Entries[u.ChapterKey].ReadState, "unread")
		} else {
			u.ReadState = ""
		}
		selected := ChapterSummary{
			ID:         u.ChapterID,
			Title:      u.Title,
			EditionKey: u.EditionKey,
			ChapterKey: u.ChapterKey,
		}
		u.Downloaded = false
		for _, offIdentity := range st.downloadedID[u.ChapterID] {
			if sameOfflineEdition(selected, offIdentity) {
				u.Downloaded = true
				break
			}
		}
		u.Unviewed = u.AddedAtMs > lastViewedAtMs
		if u.Unviewed {
			unviewedCount++
		}
	}
	return libraryUpdatesInboxResponse{
		Items:          items,
		LastViewedAtMs: lastViewedAtMs,
		UnviewedCount:  unviewedCount,
	}, nil
}

func (d *OfflineDownloader) healthyDownloadedIdentities(bookKey string) map[string][]ChapterSummary {
	result := make(map[string][]ChapterSummary)
	if d == nil || d.root == "" {
		return result
	}
	d.indexMu.Lock()
	defer d.indexMu.Unlock()
	bookDir := filepath.Join(d.root, StableHash(bookKey))
	entries, err := os.ReadDir(bookDir)
	if err != nil {
		return result
	}
	for _, e := range entries {
		if !e.IsDir() || isTempChapterDirName(e.Name()) {
			continue
		}
		chDir := filepath.Join(bookDir, e.Name())
		var m offlineChapterManifest
		if readJSONFile(filepath.Join(chDir, "manifest.json"), &m) != nil ||
			m.SchemaVersion != 1 || m.BookKey != bookKey || m.ChapterID == "" ||
			StableHash(m.ChapterID) != e.Name() || len(m.Pages) == 0 {
			continue
		}
		off := m.chapterIdentity()
		if !validChapterIdentity(bookKey, off) {
			continue
		}
		if healthy, _ := inspectOfflineChapterHealth(chDir, &m); !healthy {
			continue
		}
		result[m.ChapterID] = append(result[m.ChapterID], off)
	}
	return result
}

func (s *Server) handleLibraryUpdatesAck(w http.ResponseWriter, r *http.Request) {
	var req struct {
		SeenThroughMs int64 `json:"seenThroughMs"`
	}
	dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64<<10))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&req); err != nil && !errors.Is(err, io.EOF) {
		writeLibraryError(w, errLibraryInvalid)
		return
	} else if err == nil && dec.Decode(new(any)) != io.EOF {
		writeLibraryError(w, errLibraryInvalid)
		return
	}
	nextVal, err := s.svc.store.ackLibraryUpdates(req.SeenThroughMs)
	if err != nil {
		writeLibraryError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":             true,
		"lastViewedAtMs": nextVal,
	})
}

// knownUnreadForBooks 在不持 store 锁的前提下获取目标书目本地已知的未读话数；无本地完整目录时保持未知（不记为 >0）。
func (s *Service) knownUnreadForBooks(bookKeys []string) map[string]int {
	indexed := s.catalogUnreadCounts()
	out := make(map[string]int, len(bookKeys))
	for _, key := range bookKeys {
		if count, ok := indexed[key]; ok {
			out[key] = count
			continue
		}
		srcID, bookID, ok := splitValidBookKey(key)
		if !ok {
			continue
		}
		d, complete, err := s.loadDirectory(srcID, bookID)
		if err != nil || !complete {
			continue
		}
		marks, mErr := s.readMarks(key)
		if mErr != nil {
			continue
		}
		unread := 0
		for _, ch := range d.Chapters {
			if !ch.Missing && cmp.Or(marks.Entries[ch.ChapterKey].ReadState, "unread") == "unread" {
				unread++
			}
		}
		out[key] = unread
	}
	return out
}

func (s *Server) registerSmartShelfDownloadRoutes(mux *http.ServeMux) {
	mux.HandleFunc("POST /v1/downloads/smart-enqueue", s.handleDownloadsSmartEnqueue)
	mux.HandleFunc("POST /v1/downloads/network-state", s.handleDownloadsNetworkState)
	mux.HandleFunc("POST /v1/downloads/cleanup-read", s.handleDownloadsCleanupRead)
}

type smartEnqueueRequest struct {
	BookKeys   []string `json:"bookKeys"`
	Mode       string   `json:"mode"` // "next_n" | "all_unread" | "all_bookmarked"
	Limit      int      `json:"limit,omitempty"`
	EditionKey string   `json:"editionKey,omitempty"`
}

func (s *Server) handleDownloadsSmartEnqueue(w http.ResponseWriter, r *http.Request) {
	var req smartEnqueueRequest
	if !decodeLibraryRequest(w, r, &req) {
		return
	}
	res, err := s.svc.SmartEnqueueDownloads(r.Context(), req)
	if err != nil {
		writeLibraryError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, res)
}

func (s *Service) cachedFullCatalog(source, id string) (MangaDetail, bool, error) {
	book := s.catalog.book(BookKey(source, id))
	book.Lock()
	defer book.Unlock()
	local, err := s.loadCatalog(source, id, "")
	if err != nil {
		return MangaDetail{}, false, err
	}
	if !local.complete {
		return MangaDetail{}, false, nil
	}
	return s.projectCatalog(local, false), true, nil
}

func hasNonMissingChapters(d MangaDetail) bool {
	for _, ch := range d.Chapters {
		if !ch.Missing {
			return true
		}
	}
	return false
}

func (d *OfflineDownloader) ActiveChapterQueueSet(bookKey string) map[string]bool {
	d.mu.Lock()
	defer d.mu.Unlock()
	out := make(map[string]bool)
	for _, j := range d.jobs {
		if j != nil && j.task.BookKey == bookKey &&
			(j.task.Status == "queued" || j.task.Status == "downloading" || j.task.Status == "paused") {
			out[j.task.ChapterID] = true
		}
	}
	return out
}

func (s *Service) SmartEnqueueDownloads(ctx context.Context, req smartEnqueueRequest) (SmartEnqueueResult, error) {
	if len(req.BookKeys) == 0 {
		return SmartEnqueueResult{}, errLibraryInvalid
	}
	mode := strings.TrimSpace(req.Mode)
	switch mode {
	case "next_n":
		if req.Limit <= 0 {
			return SmartEnqueueResult{}, errLibraryInvalid
		}
		if req.Limit > 200 {
			req.Limit = 200
		}
	case "all_unread", "all_bookmarked":
		if req.Limit < 0 {
			return SmartEnqueueResult{}, errLibraryInvalid
		}
	default:
		return SmartEnqueueResult{}, errLibraryInvalid
	}

	uniqueKeys := make([]string, 0, len(req.BookKeys))
	seenKeys := make(map[string]bool, len(req.BookKeys))
	for _, rawKey := range req.BookKeys {
		key := strings.TrimSpace(rawKey)
		if _, _, ok := splitValidBookKey(key); !ok {
			return SmartEnqueueResult{}, errLibraryInvalid
		}
		if !seenKeys[key] {
			seenKeys[key] = true
			uniqueKeys = append(uniqueKeys, key)
		}
	}

	var res SmartEnqueueResult
	explicitEdition := strings.TrimSpace(req.EditionKey)

	for _, bookKey := range uniqueKeys {
		sourceID, bookID, _ := splitValidBookKey(bookKey)
		if sourceID == LocalSourceID || s.store.IsSourceDisabled(sourceID) {
			res.SkippedDisabledSource++
			continue
		}

		detail, hasCached, err := s.cachedFullCatalog(sourceID, bookID)
		if err != nil || !hasCached || !hasNonMissingChapters(detail) {
			dCtx, cancel := context.WithTimeout(ctx, 15*time.Second)
			detail, err = s.GetDetail(dCtx, sourceID, bookID)
			cancel()
			if s.store.IsSourceDisabled(sourceID) {
				res.SkippedDisabledSource++
				continue
			}
			if err != nil || !hasNonMissingChapters(detail) {
				res.SkippedNoCatalog++
				continue
			}
		}

		liveChapters := make([]ChapterSummary, 0, len(detail.Chapters))
		for _, ch := range detail.Chapters {
			if !ch.Missing {
				liveChapters = append(liveChapters, ch)
			}
		}
		if len(liveChapters) == 0 {
			res.SkippedNoCatalog++
			continue
		}
		slices.SortStableFunc(liveChapters, func(a, b ChapterSummary) int {
			return cmp.Compare(a.Index, b.Index)
		})

		targetEdition := explicitEdition
		if targetEdition == "" && detail.Anchor != nil {
			if detail.Anchor.EditionKey != "" && slices.ContainsFunc(liveChapters, func(ch ChapterSummary) bool {
				return ch.EditionKey == detail.Anchor.EditionKey
			}) {
				targetEdition = detail.Anchor.EditionKey
			} else if detail.Anchor.ChapterID != "" {
				matchedEdition := ""
				matches := 0
				for _, ch := range liveChapters {
					if ch.ID == detail.Anchor.ChapterID {
						matchedEdition = ch.EditionKey
						matches++
					}
				}
				if matches == 1 {
					targetEdition = matchedEdition
				}
			}
		}
		if targetEdition == "" {
			targetEdition = liveChapters[0].EditionKey
		}

		editionChapters := make([]ChapterSummary, 0, len(liveChapters))
		for _, ch := range liveChapters {
			if ch.EditionKey == targetEdition {
				editionChapters = append(editionChapters, ch)
			}
		}
		if len(editionChapters) == 0 {
			continue
		}

		queuedSet := s.downloader.ActiveChapterQueueSet(bookKey)
		var toEnqueue []ChapterSummary
		trySelect := func(ch ChapterSummary) {
			if ch.Downloaded && !ch.Damaged {
				res.SkippedAlreadyDownloaded++
				return
			}
			if queuedSet[ch.ID] {
				res.SkippedQueued++
				return
			}
			toEnqueue = append(toEnqueue, ch)
		}

		switch mode {
		case "next_n":
			startIdx := 0
			anchorPos := -1
			if detail.Anchor != nil {
				for i, ch := range editionChapters {
					if detail.Anchor.ChapterKey != "" {
						if ch.ChapterKey == detail.Anchor.ChapterKey {
							anchorPos = i
							break
						}
					} else if ch.ID == detail.Anchor.ChapterID {
						anchorPos = i
						break
					}
				}
			}
			if anchorPos >= 0 {
				if editionChapters[anchorPos].ReadState == "read" {
					startIdx = anchorPos + 1
				} else {
					startIdx = anchorPos
				}
			} else {
				maxReadPos := -1
				for i, ch := range editionChapters {
					if ch.ReadState == "read" {
						maxReadPos = i
					}
				}
				if maxReadPos >= 0 {
					startIdx = maxReadPos + 1
				}
			}
			for i := startIdx; i < len(editionChapters) && len(toEnqueue) < req.Limit; i++ {
				trySelect(editionChapters[i])
			}

		case "all_unread":
			for _, ch := range editionChapters {
				if ch.ReadState != "read" {
					trySelect(ch)
				}
			}

		case "all_bookmarked":
			for _, ch := range editionChapters {
				if ch.Bookmarked {
					trySelect(ch)
				}
			}
		}

		if len(toEnqueue) == 0 {
			continue
		}

		coverURL := detail.CoverURL
		if isCustomCoverURL(coverURL) {
			if meta, ok := s.store.LoadBookMeta(bookKey); ok && !isCustomCoverURL(meta.CoverURL) {
				coverURL = meta.CoverURL
			} else if shelfItem, ok := s.store.GetShelfEntry(bookKey); ok && !isCustomCoverURL(shelfItem.CoverURL) {
				coverURL = shelfItem.CoverURL
			} else {
				coverURL = ""
			}
		}

		baseReq := EnqueueDownloadRequest{
			SourceID:    sourceID,
			BookID:      bookID,
			BookTitle:   detail.Title,
			CoverURL:    coverURL,
			DefaultMode: detail.DefaultMode,
			Chapters:    toEnqueue,
		}
		enqueuedForBook := 0
		if tasks, enqErr := s.downloader.enqueue(baseReq); enqErr == nil {
			enqueuedForBook = len(tasks)
		} else {
			for _, ch := range toEnqueue {
				single := baseReq
				single.Chapters = []ChapterSummary{ch}
				if tasks, singleErr := s.downloader.enqueue(single); singleErr == nil {
					enqueuedForBook += len(tasks)
				}
			}
		}
		if enqueuedForBook > 0 {
			res.EnqueuedChapters += enqueuedForBook
			res.AffectedBooks++
		}
	}

	return res, nil
}

type downloadNetworkStateRequest struct {
	UnmeteredWifi     *bool `json:"unmeteredWifi,omitempty"`
	AllowCellularOnce *bool `json:"allowCellularOnce,omitempty"`
}

func (s *Server) handleDownloadsNetworkState(w http.ResponseWriter, r *http.Request) {
	var req downloadNetworkStateRequest
	if !decodeLibraryRequest(w, r, &req) {
		return
	}
	summary := s.svc.Downloader().SetNetworkState(req.UnmeteredWifi, req.AllowCellularOnce)
	writeJSON(w, http.StatusOK, summary)
}

func (d *OfflineDownloader) effectiveUnmeteredWifiLocked() bool {
	if !d.wifiInitialized {
		return true
	}
	return d.unmeteredWifi
}

func (d *OfflineDownloader) isWifiOnly() bool {
	if d.svc != nil && d.svc.store != nil {
		return d.svc.store.downloadWifiOnly.Load()
	}
	return false
}

func (d *OfflineDownloader) isWifiGatedLocked() bool {
	return d.isWifiOnly() && !d.effectiveUnmeteredWifiLocked() && !d.allowCellularOnce
}

func (d *OfflineDownloader) activeCountLocked() int {
	active := 0
	for _, j := range d.jobs {
		if j != nil && (j.task.Status == "queued" || j.task.Status == "downloading") {
			active++
		}
	}
	return active
}

func (d *OfflineDownloader) resetCellularOnceIfIdleLocked() {
	if d.allowCellularOnce && d.activeCountLocked() == 0 {
		d.allowCellularOnce = false
	}
}

func (d *OfflineDownloader) interruptDownloadingForGateLocked() {
	for _, j := range d.jobs {
		if j != nil && j.task.Status == "downloading" && !j.paused {
			j.requeueOnGate = true
			if j.cancel != nil {
				j.cancel()
				j.cancel = nil
			}
		}
	}
}

// Wake 在 downloadWifiOnly 设置发生变更时立即同步门控状态、推进游标并唤醒等待中的工作协程。
func (d *OfflineDownloader) Wake() {
	d.mu.Lock()
	if d.closed {
		d.mu.Unlock()
		return
	}
	gated := d.isWifiGatedLocked()
	if gated {
		d.interruptDownloadingForGateLocked()
	}
	d.notifySummaryLocked()
	d.mu.Unlock()
	if !gated {
		d.poke()
	}
}

// SetNetworkState 更新当前网络计费类型与单次蜂窝放行标志；变化时推进游标、广播长轮询并唤醒下载协程。
func (d *OfflineDownloader) SetNetworkState(unmeteredWifi, allowCellularOnce *bool) DownloadSummary {
	d.mu.Lock()
	if !d.wifiInitialized {
		d.wifiInitialized = true
		d.unmeteredWifi = true
	}
	prevUnmetered := d.unmeteredWifi
	prevAllow := d.allowCellularOnce

	if unmeteredWifi != nil {
		d.unmeteredWifi = *unmeteredWifi
		if d.unmeteredWifi {
			d.allowCellularOnce = false
		}
	}
	if allowCellularOnce != nil {
		if *allowCellularOnce {
			if !d.unmeteredWifi {
				d.allowCellularOnce = true
			}
		} else {
			d.allowCellularOnce = false
		}
	}

	gated := d.isWifiGatedLocked()
	if gated {
		d.interruptDownloadingForGateLocked()
	}
	changed := d.unmeteredWifi != prevUnmetered || d.allowCellularOnce != prevAllow
	if changed && !d.closed {
		d.notifySummaryLocked()
	}
	sum := d.summaryLocked()
	closed := d.closed
	d.mu.Unlock()

	if !closed && !gated {
		d.poke()
	}
	return sum
}

type readCleanupRequest struct {
	DryRun            bool     `json:"dryRun"`
	KeepRecentPerBook int      `json:"keepRecentPerBook"`
	ProtectBookmarked bool     `json:"protectBookmarked"`
	BookKeys          []string `json:"bookKeys,omitempty"`
}

func (s *Server) handleDownloadsCleanupRead(w http.ResponseWriter, r *http.Request) {
	req := readCleanupRequest{
		DryRun:            true,
		ProtectBookmarked: true,
	}
	if !decodeLibraryRequest(w, r, &req) {
		return
	}
	res, err := s.svc.CleanupReadChapters(req)
	if err != nil {
		writeLibraryError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, res)
}

func (s *Service) activeReaderBookSet() map[string]bool {
	s.readers.mu.Lock()
	defer s.readers.mu.Unlock()
	out := make(map[string]bool, len(s.readers.active))
	for _, r := range s.readers.active {
		if r != nil && r.ctx.Err() == nil && r.bookKey != "" {
			out[r.bookKey] = true
		}
	}
	return out
}

func (s *Service) CleanupReadChapters(req readCleanupRequest) (ReadCleanupResult, error) {
	keepRecent := req.KeepRecentPerBook
	if keepRecent < 0 {
		keepRecent = 0
	} else if keepRecent > 50 {
		keepRecent = 50
	}

	var filterBooks map[string]bool
	if len(req.BookKeys) > 0 {
		filterBooks = make(map[string]bool, len(req.BookKeys))
		for _, raw := range req.BookKeys {
			clean := strings.TrimSpace(raw)
			if _, _, ok := splitValidBookKey(clean); !ok {
				return ReadCleanupResult{}, errLibraryInvalid
			}
			filterBooks[clean] = true
		}
	}

	// 锁序：先在获取 book.Mutex 与 downloader.indexMu 前读取书架展示标题，绝不持 store.mu 获取下级锁。
	shelfTitles := make(map[string]string)
	for _, item := range s.store.ListShelf() {
		if item.Title != "" {
			shelfTitles[item.BookKey] = item.Title
		}
	}

	emptyRes := ReadCleanupResult{
		DryRun: req.DryRun,
		Items:  []ReadCleanupBookItem{},
	}

	d := s.downloader
	if d == nil || d.root == "" {
		return emptyRes, nil
	}

	type publishedChapter struct {
		dir        string
		manifest   offlineChapterManifest
		identity   ChapterSummary
		bytes      int64
		hasStaging bool
	}

	type readCandidate struct {
		publishedChapter
		bookmarked bool
		hasCatIdx  bool
		orderIdx   int
	}

	// 真实删除时，先收集目标 bookKey 集合，再严格遵循全局锁序 book.Mutex(字典序) -> downloader.indexMu -> downloader.mu，
	// 在共同临界区内复核活跃阅读会话、活跃队列/staging、读标、最近 N 话与书签保护后删盘，杜绝并发 openReader TOCTOU。
	candidateBookSet := make(map[string]bool)
	if !req.DryRun {
		if len(filterBooks) > 0 {
			maps.Copy(candidateBookSet, filterBooks)
		} else {
			d.indexMu.Lock()
			d.walkOfflineChapters(func(chPath string, m *offlineChapterManifest) {
				if m.BookKey == "" || m.ChapterID == "" || chPath != d.chapterDir(m.BookKey, m.ChapterID) {
					return
				}
				candidateBookSet[m.BookKey] = true
			})
			d.indexMu.Unlock()
		}
	}

	var (
		res        ReadCleanupResult
		deletedAny bool
		deleteErr  error
	)

	for attempt := 0; ; attempt++ {
		var lockedBooks []*catalogBook
		lockedBookMap := make(map[string]*catalogBook, len(candidateBookSet))
		if !req.DryRun {
			for _, bk := range slices.Sorted(maps.Keys(candidateBookSet)) {
				b := s.catalog.book(bk)
				b.Lock()
				lockedBooks = append(lockedBooks, b)
				lockedBookMap[bk] = b
			}
		}
		unlockAll := func() {
			d.indexMu.Unlock()
			for i := len(lockedBooks) - 1; i >= 0; i-- {
				lockedBooks[i].Unlock()
			}
		}

		d.indexMu.Lock()

		byBook := make(map[string][]publishedChapter)
		missingLock := false
		d.walkOfflineChapters(func(chPath string, m *offlineChapterManifest) {
			if m.BookKey == "" || m.ChapterID == "" || chPath != d.chapterDir(m.BookKey, m.ChapterID) {
				return
			}
			// 本地书没有可重新下载的来源，预览和执行都排除原件。
			if m.SourceID == LocalSourceID || strings.HasPrefix(m.BookKey, LocalSourceID+"::") {
				return
			}
			if len(filterBooks) > 0 && !filterBooks[m.BookKey] {
				return
			}
			if !req.DryRun && lockedBookMap[m.BookKey] == nil {
				candidateBookSet[m.BookKey] = true
				missingLock = true
			}
			_, stagingErr := os.Lstat(d.stagingDir(m.BookKey, m.ChapterID))
			byBook[m.BookKey] = append(byBook[m.BookKey], publishedChapter{
				dir:        chPath,
				manifest:   *m,
				identity:   m.chapterIdentity(),
				bytes:      dirSize(chPath),
				hasStaging: !errors.Is(stagingErr, os.ErrNotExist),
			})
		})
		if !req.DryRun && missingLock && attempt < 2 {
			unlockAll()
			continue
		}

		res = ReadCleanupResult{
			DryRun: req.DryRun,
			Items:  []ReadCleanupBookItem{},
		}
		activeReaderBooks := s.activeReaderBookSet()

		d.mu.Lock()
		activeJobChapters := make(map[string]bool)
		for _, j := range d.jobs {
			if j != nil && (j.task.Status == "queued" || j.task.Status == "downloading" || j.task.Status == "paused") {
				activeJobChapters[j.task.BookKey+"\x00"+j.task.ChapterID] = true
			}
		}
		d.mu.Unlock()

		var toDelete []publishedChapter
		affectedBookSet := make(map[string]bool)

		for _, bookKey := range slices.Sorted(maps.Keys(byBook)) {
			chaps := byBook[bookKey]
			hasActiveReader := activeReaderBooks[bookKey]
			if !req.DryRun {
				book := lockedBookMap[bookKey]
				if book == nil {
					hasActiveReader = true
				} else if book.readerID != "" {
					if r := s.readers.get(book.readerID); r != nil && r.ctx.Err() == nil {
						hasActiveReader = true
					}
				}
			}
			// 硬保护 1：整书存在活跃阅读器会话时，全部章节计入 protectedActiveSession，绝不删除。
			if hasActiveReader {
				res.ProtectedActiveSession += len(chaps)
				continue
			}

			var nonActive []publishedChapter
			for _, ch := range chaps {
				if activeJobChapters[bookKey+"\x00"+ch.manifest.ChapterID] || ch.hasStaging {
					res.ProtectedActiveSession++
					continue
				}
				nonActive = append(nonActive, ch)
			}
			if len(nonActive) == 0 {
				continue
			}

			// 硬保护 2：读取本地 catalog 读标；找不到读标或 readState != "read"（unread / inProgress）计入 protectedUnread。
			marks, marksErr := s.readMarks(bookKey)
			var dirDetail MangaDetail
			var hasDir bool
			if srcID, bookID, ok := splitValidBookKey(bookKey); ok {
				if loaded, complete, dirErr := s.loadDirectory(srcID, bookID); dirErr == nil && complete {
					dirDetail = loaded
					hasDir = true
				}
			}
			catIdxByKey := make(map[string]int)
			catIdxByID := make(map[string]int)
			if hasDir {
				for _, c := range dirDetail.Chapters {
					if !c.Missing {
						catIdxByKey[c.ChapterKey] = c.Index
						catIdxByID[c.ID] = c.Index
					}
				}
			}

			var readChaps []readCandidate
			for _, ch := range nonActive {
				if marksErr != nil {
					res.ProtectedUnread++
					continue
				}
				mark, ok := marks.Entries[ch.identity.ChapterKey]
				if !ok || mark.ReadState != "read" {
					res.ProtectedUnread++
					continue
				}
				rc := readCandidate{
					publishedChapter: ch,
					bookmarked:       mark.Bookmarked,
					orderIdx:         ch.manifest.ChapterIndex,
				}
				if idx, found := catIdxByKey[ch.identity.ChapterKey]; found {
					rc.hasCatIdx = true
					rc.orderIdx = idx
				} else if idx, found := catIdxByID[ch.manifest.ChapterID]; found {
					rc.hasCatIdx = true
					rc.orderIdx = idx
				}
				readChaps = append(readChaps, rc)
			}
			if len(readChaps) == 0 {
				continue
			}

			// 硬保护 3：按目录 Index 升序（无目录索引按 ChapterID 稳定排序），末尾最新 keepRecentPerBook 话计入 protectedRecent。
			slices.SortStableFunc(readChaps, func(a, b readCandidate) int {
				if a.hasCatIdx && b.hasCatIdx {
					if c := cmp.Compare(a.orderIdx, b.orderIdx); c != 0 {
						return c
					}
				} else if a.hasCatIdx != b.hasCatIdx {
					if a.hasCatIdx {
						return -1
					}
					return 1
				} else if c := cmp.Compare(a.orderIdx, b.orderIdx); c != 0 {
					return c
				}
				return cmp.Compare(a.manifest.ChapterID, b.manifest.ChapterID)
			})

			if keepRecent > 0 {
				keep := min(keepRecent, len(readChaps))
				res.ProtectedRecent += keep
				readChaps = readChaps[:len(readChaps)-keep]
			}
			if len(readChaps) == 0 {
				continue
			}

			// 硬保护 4：其余已读章节若 protectBookmarked && bookmarked -> 计入 protectedBookmarked。
			var bookCandidates []publishedChapter
			var bookBytes int64
			for _, rc := range readChaps {
				if req.ProtectBookmarked && rc.bookmarked {
					res.ProtectedBookmarked++
					continue
				}
				bookCandidates = append(bookCandidates, rc.publishedChapter)
				bookBytes += rc.bytes
			}
			if len(bookCandidates) == 0 {
				continue
			}

			title := cmp.Or(shelfTitles[bookKey], dirDetail.Title, bookCandidates[0].manifest.BookTitle, bookKey)
			res.Items = append(res.Items, ReadCleanupBookItem{
				BookKey:      bookKey,
				BookTitle:    title,
				ChapterCount: len(bookCandidates),
				Bytes:        bookBytes,
			})
			res.CandidateChapters += len(bookCandidates)
			res.AffectedBooks++
			res.FreedBytes += bookBytes
			toDelete = append(toDelete, bookCandidates...)
			affectedBookSet[bookKey] = true
		}

		if !req.DryRun && len(toDelete) > 0 {
			for _, ch := range toDelete {
				if err := os.RemoveAll(ch.dir); err != nil {
					deleteErr = errLibraryStorage
					break
				}
				deletedAny = true
				if d.offlineIndex != nil {
					if chapters := d.offlineIndex[ch.manifest.BookKey]; chapters != nil {
						delete(chapters, ch.manifest.ChapterID)
						if len(chapters) == 0 {
							delete(d.offlineIndex, ch.manifest.BookKey)
						}
					}
				}
			}
			for bookKey := range affectedBookSet {
				bookDir := filepath.Join(d.root, StableHash(bookKey))
				if entries, err := os.ReadDir(bookDir); err == nil && len(entries) == 0 {
					_ = os.Remove(bookDir)
				}
			}
			if deletedAny {
				d.overviewValid = false
				d.overviewBooks = nil
				d.overviewBytes = 0
				d.overviewChecks = nil
				d.mu.Lock()
				d.offlineRevision++
				d.notifySummaryLocked()
				d.mu.Unlock()
			}
		}
		unlockAll()
		break
	}

	if deletedAny {
		s.store.mu.Lock()
		s.store.shelfView = nil
		s.store.mu.Unlock()
	}
	if deleteErr != nil {
		return ReadCleanupResult{}, deleteErr
	}
	return res, nil
}
