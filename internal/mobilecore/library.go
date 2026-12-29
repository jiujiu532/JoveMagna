package mobilecore

import (
	"crypto/rand"
	"encoding/json"
	"io"
	"maps"
	"math"
	"net/http"
	"reflect"
	"slices"
	"strconv"
	"strings"
	"sync"
)

// 书架快照由 LocalStore.mu 保护；任务和命令回执仅在本次核心运行期间有效。
type libraryState struct {
	batchMu sync.Mutex
	applied []libraryReceipt

	mu     sync.Mutex
	worker sync.WaitGroup
	closed bool
	tasks  []*libraryRefresh
}

type libraryReceipt struct{ id, fingerprint string }

type librarySnapshot struct {
	Revision string       `json:"revision"`
	Items    []ShelfEntry `json:"items"`
	Total    int          `json:"total"`
}

func (s *Server) registerLibraryRoutes(mux *http.ServeMux) {
	mux.HandleFunc("GET /v1/library/summary", s.handleLibrarySummary)
	mux.HandleFunc("GET /v1/library/updates", func(w http.ResponseWriter, r *http.Request) {
		inbox, err := s.svc.libraryUpdatesInbox()
		if err != nil {
			writeLibraryError(w, err)
			return
		}
		writeJSON(w, http.StatusOK, inbox)
	})
	mux.HandleFunc("POST /v1/library/updates/ack", s.handleLibraryUpdatesAck)
	mux.HandleFunc("POST /v1/library/categories", s.handleLibraryCategories)
	mux.HandleFunc("POST /v1/library/batch", func(w http.ResponseWriter, r *http.Request) {
		var c libraryCommand
		if !decodeLibraryRequest(w, r, &c) {
			return
		}
		if err := s.svc.libraryBatch(c); err != nil {
			writeLibraryError(w, err)
			return
		}
		writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
	})
	mux.HandleFunc("POST /v1/library/refresh", func(w http.ResponseWriter, r *http.Request) {
		var req libraryRefreshRequest
		if !decodeLibraryRequest(w, r, &req) {
			return
		}
		id, err := s.svc.startLibraryRefresh(req)
		if err != nil {
			writeLibraryError(w, err)
			return
		}
		writeJSON(w, http.StatusOK, map[string]string{"taskId": id})
	})
	mux.HandleFunc("GET /v1/library/refresh", func(w http.ResponseWriter, r *http.Request) {
		report, ok := s.svc.library.report(r.URL.Query().Get("taskId"))
		if !ok {
			writeLibraryError(w, errLibraryInvalid)
			return
		}
		writeJSON(w, http.StatusOK, report)
	})
}

func decodeLibraryRequest(w http.ResponseWriter, r *http.Request, dst any) bool {
	d := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20))
	d.DisallowUnknownFields()
	if d.Decode(dst) != nil || d.Decode(new(any)) != io.EOF {
		writeLibraryError(w, errLibraryInvalid)
		return false
	}
	return true
}

func (s *Server) handleLibrarySummary(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query()
	offset, limit := 0, 256
	var err error
	if q.Has("offset") {
		offset, err = strconv.Atoi(q.Get("offset"))
	}
	if err == nil && q.Has("limit") {
		limit, err = strconv.Atoi(q.Get("limit"))
	}
	revision := q.Get("revision")
	if err != nil || offset < 0 || limit <= 0 || (offset > 0 && revision == "") {
		writeLibraryError(w, errLibraryInvalid)
		return
	}
	page, err := s.svc.librarySummary(revision)
	if err != nil {
		writeLibraryError(w, err)
		return
	}
	offset = min(offset, page.Total)
	page.Items = page.Items[offset:min(offset+min(limit, 256), page.Total)]
	writeJSON(w, http.StatusOK, page)
}

// 第一页固定排序、锚点和各域角标，后续页只切同一份不可变快照，不重复扫目录。
func (s *Service) librarySummary(revision string) (librarySnapshot, error) {
	store := s.store
	if revision != "" {
		store.mu.RLock()
		defer store.mu.RUnlock()
		if store.shelfView == nil || store.shelfView.Revision != revision {
			return librarySnapshot{}, errLibraryConflict
		}
		return *store.shelfView, nil
	}
	unread := s.catalogUnreadCounts()
	downloaded := s.downloader.DownloadCounts()
	store.mu.Lock()
	defer store.mu.Unlock()
	if err := store.loadLibraryChecksLocked(); err != nil {
		return librarySnapshot{}, err
	}
	items := store.listShelfLocked()
	for i := range items {
		item := &items[i]
		item.DownloadedChapters = downloaded[item.BookKey]
		item.UnreadCount = nil
		if count, ok := unread[item.BookKey]; ok {
			item.UnreadCount = &count
		}
		item.NewlyAddedCount = 0
		item.UnviewedAddedCount = 0
		lastViewed := store.checks.LastViewedAtMs
		for _, edition := range store.checks.Books[item.BookKey] {
			item.NewlyAddedCount += len(edition.Updates)
			for _, u := range edition.Updates {
				if u.AddedAtMs > lastViewed {
					item.UnviewedAddedCount++
				}
			}
		}
	}
	if store.shelfView == nil || !reflect.DeepEqual(store.shelfView.Items, items) {
		store.shelfView = &librarySnapshot{Revision: rand.Text(), Items: items, Total: len(items)}
	}
	return *store.shelfView, nil
}

func validLibraryTargets(keys []string) bool {
	seen := make(map[string]bool, len(keys))
	for _, key := range keys {
		if strings.TrimSpace(key) == "" || seen[key] {
			return false
		}
		seen[key] = true
	}
	return len(keys) > 0
}

func (s *Service) libraryBatch(c libraryCommand) error {
	if strings.TrimSpace(c.OperationID) == "" {
		return errLibraryInvalid
	}
	// 同一次操作重放必须先于修订检查；失败不记回执，允许修复存储后再试。
	data, _ := json.Marshal(c)
	receipt := libraryReceipt{c.OperationID, StableHash(string(data))}
	l := &s.library
	l.batchMu.Lock()
	defer l.batchMu.Unlock()
	for _, prior := range l.applied {
		if prior.id == receipt.id {
			if prior != receipt {
				return errLibraryConflict
			}
			return nil
		}
	}
	var err error
	if c.Action == "chapters" {
		err = s.changeChapters(c)
	} else {
		err = s.store.changeShelf(c)
	}
	if err != nil {
		return err
	}
	l.applied = append(l.applied, receipt)
	if len(l.applied) > 256 {
		l.applied = l.applied[1:]
	}
	return nil
}

func (s *LocalStore) changeShelf(c libraryCommand) error {
	if c.BaseRevision == "" || !validLibraryTargets(c.BookKeys) ||
		c.SourceID != "" || c.BookID != "" || c.EditionKey != "" || c.CatalogRevision != "" ||
		c.StateRevision != nil || c.MarkRevision != nil || c.ReaderID != "" ||
		len(c.ChapterKeys) > 0 || c.Mode != "" || c.BeforeKey != "" || len(c.Filters) > 0 || c.AllMatching {
		return errLibraryInvalid
	}
	var cleanMoveCat string
	var addList []string
	var removeSet map[string]bool
	switch c.Action {
	case "remove":
		if strings.TrimSpace(c.Category) != "" || c.Following != nil || c.AutoDownload != nil ||
			len(c.AddCategories) > 0 || len(c.RemoveCategories) > 0 {
			return errLibraryInvalid
		}
	case "move":
		var ok bool
		cleanMoveCat, ok = validShelfCategoryName(c.Category)
		if !ok || c.Following != nil || c.AutoDownload != nil ||
			len(c.AddCategories) > 0 || len(c.RemoveCategories) > 0 {
			return errLibraryInvalid
		}
	case "follow":
		if c.Following == nil || strings.TrimSpace(c.Category) != "" || c.AutoDownload != nil ||
			len(c.AddCategories) > 0 || len(c.RemoveCategories) > 0 {
			return errLibraryInvalid
		}
	case "auto_download":
		if c.AutoDownload == nil || strings.TrimSpace(c.Category) != "" || c.Following != nil ||
			len(c.AddCategories) > 0 || len(c.RemoveCategories) > 0 {
			return errLibraryInvalid
		}
	case "set_categories":
		if strings.TrimSpace(c.Category) != "" || c.Following != nil || c.AutoDownload != nil ||
			len(c.AddCategories)+len(c.RemoveCategories) == 0 {
			return errLibraryInvalid
		}
		seenAdd := make(map[string]bool, len(c.AddCategories))
		for _, raw := range c.AddCategories {
			clean, ok := validShelfCategoryName(raw)
			if !ok {
				return errLibraryInvalid
			}
			if !seenAdd[clean] {
				seenAdd[clean] = true
				addList = append(addList, clean)
			}
		}
		removeSet = make(map[string]bool, len(c.RemoveCategories))
		for _, raw := range c.RemoveCategories {
			clean, ok := validShelfCategoryName(raw)
			if !ok {
				return errLibraryInvalid
			}
			removeSet[clean] = true
		}
		if len(addList)+len(removeSet) == 0 {
			return errLibraryInvalid
		}
	default:
		return errLibraryInvalid
	}

	if c.Action == "set_categories" {
		s.settingsMu.Lock()
		defer s.settingsMu.Unlock()
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.shelfReadOnly {
		return errLibraryStorage
	}
	if s.shelfView == nil || c.BaseRevision != s.shelfView.Revision {
		return errLibraryConflict
	}

	var nextSettings AppSettings
	settingsChanged := false
	fellBackToDefault := false
	if c.Action == "set_categories" {
		nextSettings = s.settings.clone()
		for _, cat := range addList {
			if !slices.Contains(nextSettings.ShelfCategories, cat) {
				nextSettings.ShelfCategories = append(nextSettings.ShelfCategories, cat)
				settingsChanged = true
			}
		}
	}

	next := maps.Clone(s.shelf)
	for _, key := range c.BookKeys {
		entry, ok := next[key]
		if !ok {
			return errLibraryInvalid
		}
		switch c.Action {
		case "remove":
			delete(next, key)
			continue
		case "move":
			entry.Categories = []string{cleanMoveCat}
			entry.Category = cleanMoveCat
		case "follow":
			entry.Following = *c.Following
		case "auto_download":
			entry.AutoDownload = *c.AutoDownload
		case "set_categories":
			curr := normalizeShelfCategories(entry.Categories, entry.Category)
			updated := make([]string, 0, len(curr)+len(addList))
			for _, cat := range curr {
				if !removeSet[cat] {
					updated = append(updated, cat)
				}
			}
			for _, cat := range addList {
				if !slices.Contains(updated, cat) {
					updated = append(updated, cat)
				}
			}
			if len(updated) == 0 {
				fellBackToDefault = true
			}
			entry.Categories = normalizeShelfCategories(updated, "默认")
			entry.Category = entry.Categories[0]
		}
		next[key] = entry
	}
	if c.Action == "set_categories" {
		if fellBackToDefault && !slices.Contains(nextSettings.ShelfCategories, "默认") {
			nextSettings.ShelfCategories = append([]string{"默认"}, nextSettings.ShelfCategories...)
			settingsChanged = true
		}
		if settingsChanged {
			if s.settingsReadOnly || s.settings.Revision == math.MaxInt {
				return errLibraryStorage
			}
			nextSettings.Revision = s.settings.Revision + 1
			if !nextSettings.valid() {
				return errLibraryInvalid
			}
		}
	}
	if err := s.commitShelfLocked(next); err != nil {
		return err
	}
	if settingsChanged {
		if err := s.persistSettings(nextSettings); err != nil {
			return errLibraryStorage
		}
		s.settings = nextSettings
		s.downloadWifiOnly.Store(nextSettings.DownloadWifiOnly)
	}
	return nil
}
