package mobilecore

import (
	"net/http"
	"strconv"
	"strings"
)

func (s *Server) handleBookChapters(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query()
	source, id := q.Get("source"), q.Get("id")
	offset, limit := 0, 256
	var state uint64
	var err error
	if q.Has("offset") {
		offset, err = strconv.Atoi(q.Get("offset"))
	}
	if err == nil && q.Has("limit") {
		limit, err = strconv.Atoi(q.Get("limit"))
	}
	if err == nil && q.Has("stateRevision") {
		state, err = strconv.ParseUint(q.Get("stateRevision"), 10, 64)
	}
	revision := q.Get("catalogRevision")
	if err != nil || !validCatalogBook(source, id) || offset < 0 || limit <= 0 ||
		(offset > 0 && revision == "") || (revision != "") != q.Has("stateRevision") {
		writeLibraryError(w, errLibraryInvalid)
		return
	}
	detail, err := s.svc.cachedCatalog(source, id)
	if err != nil {
		writeLibraryError(w, err)
		return
	}
	total := len(detail.Chapters)
	if revision != "" && (total == 0 || revision != detail.CatalogRevision || state != detail.StateRevision) {
		writeLibraryError(w, errLibraryConflict)
		return
	}
	if total == 0 {
		writeJSON(w, http.StatusOK, map[string]any{"detail": nil, "total": 0})
		return
	}
	offset = min(offset, total)
	detail.Chapters = detail.Chapters[offset : offset+min(total-offset, limit, 256)]
	writeJSON(w, http.StatusOK, map[string]any{"detail": detail, "total": total})
}

func (s *Service) cachedCatalog(source, id string) (MangaDetail, error) {
	book := s.catalog.book(BookKey(source, id))
	book.Lock()
	defer book.Unlock()
	local, err := s.loadCatalog(source, id, "")
	if err != nil {
		return MangaDetail{}, err
	}
	return s.projectCatalog(local, false), nil
}

func validChapterCommand(c libraryCommand) bool {
	if !validCatalogBook(c.SourceID, c.BookID) || strings.TrimSpace(c.EditionKey) == "" || !validLibraryTargets(c.ChapterKeys) {
		return false
	}
	switch c.Mode {
	case "autoRead", "autoProgress":
		return c.MarkRevision != nil && len(c.ChapterKeys) == 1 && !c.AllMatching && c.BeforeKey == "" && len(c.Filters) == 0
	case "read", "unread", "bookmark", "unbookmark", "validate", "download":
		if c.CatalogRevision == "" || c.StateRevision == nil || c.MarkRevision != nil {
			return false
		}
	default:
		return false
	}
	if c.BeforeKey != "" && (c.Mode != "read" || c.AllMatching || len(c.Filters) != 0) {
		return false
	}
	for _, f := range c.Filters {
		if f != "unread" && f != "bookmarked" && f != "downloaded" {
			return false
		}
	}
	return true
}

func chapterMatches(ch ChapterSummary, filters []string) bool {
	for _, f := range filters {
		if (f == "unread" && ch.ReadState != "unread") || (f == "bookmarked" && !ch.Bookmarked) ||
			(f == "downloaded" && !ch.Downloaded) {
			return false
		}
	}
	return true
}

// 用户确认的是明确键集，不是页内位置或条数。即使总数没变，增删任一命中项也须重选。
func resolveChapterTargets(d MangaDetail, c libraryCommand) ([]int, error) {
	if c.MarkRevision == nil && (d.CatalogRevision != c.CatalogRevision || d.StateRevision != *c.StateRevision) {
		return nil, errLibraryConflict
	}
	selected := make(map[string]bool, len(c.ChapterKeys))
	for _, key := range c.ChapterKeys {
		selected[key] = true
	}
	indices := make([]int, 0, len(selected))
	foundBefore := c.BeforeKey == ""
	for i, ch := range d.Chapters {
		if ch.EditionKey != c.EditionKey {
			continue
		}
		if ch.ChapterKey == c.BeforeKey {
			foundBefore = true
			break
		}
		match := chapterMatches(ch, c.Filters)
		if !selected[ch.ChapterKey] {
			if (c.AllMatching || c.BeforeKey != "") && match {
				return nil, errLibraryConflict
			}
			continue
		}
		if !match || (c.MarkRevision != nil && (ch.MarkRevision != *c.MarkRevision || (ch.Missing && !ch.Downloaded))) {
			return nil, errLibraryConflict
		}
		indices = append(indices, i)
	}
	if !foundBefore || len(indices) != len(selected) {
		return nil, errLibraryConflict
	}
	return indices, nil
}

// libraryBatch 在进入这里前已核对操作号，只有整本写入成功才会记录回执。
func (s *Service) changeChapters(c libraryCommand) error {
	if !validChapterCommand(c) {
		return errLibraryInvalid
	}
	key := BookKey(c.SourceID, c.BookID)
	book := s.catalog.book(key)
	book.Lock()
	defer book.Unlock()
	// 校验命中集至落盘期间，下载发布或删除不能悄悄改变「已下载」筛选结果。
	s.downloader.indexMu.Lock()
	defer s.downloader.indexMu.Unlock()
	if c.MarkRevision != nil && !s.readerMarkAllowed(book, c) {
		return errLibraryConflict
	}
	local, err := s.loadCatalog(c.SourceID, c.BookID, "")
	if err != nil {
		return err
	}
	d := s.projectCatalog(local, false)
	if d.MarksUnavailable {
		return errLibraryStorage
	}
	targets, err := resolveChapterTargets(d, c)
	if err != nil || c.Mode == "validate" {
		return err
	}
	if c.Mode == "download" {
		// 只使用刚核对过的本机目录，在释放目录锁和下载索引锁之前完成入队。
		if s.store.IsSourceDisabled(d.SourceID) {
			return errLibraryInvalid
		}
		origCover := d.CoverURL
		if isCustomCoverURL(origCover) {
			origCover = local.detail.CoverURL
		}
		req := EnqueueDownloadRequest{SourceID: d.SourceID, BookID: d.BookID, BookTitle: d.Title,
			CoverURL: origCover, DefaultMode: d.DefaultMode}
		for _, i := range targets {
			ch := d.Chapters[i]
			if ch.Missing || ch.Downloaded {
				continue
			}
			// 旧下载以章节 ID 命名，不允许另一版本覆盖该 ID 下的本地副本。
			if _, exists := local.offline[ch.ID]; exists {
				return errLibraryConflict
			}
			req.Chapters = append(req.Chapters, ch)
		}
		if len(req.Chapters) == 0 {
			return errLibraryInvalid
		}
		_, err := s.downloader.enqueue(req)
		return err
	}
	changed := false
	for _, i := range targets {
		ch := &d.Chapters[i]
		previous := *ch
		switch c.Mode {
		case "read", "unread":
			// 即使本来就是未读，用户明确操作也应让先前打开的阅读器失效。
			ch.MarkRevision++
			ch.ReadState = c.Mode
		case "bookmark", "unbookmark":
			ch.Bookmarked = c.Mode == "bookmark"
		case "autoRead":
			ch.ReadState = "read"
		case "autoProgress":
			if ch.ReadState == "unread" {
				ch.ReadState = "inProgress"
			}
		}
		if *ch != previous {
			entry := *ch
			entry.Downloaded, entry.OfflinePages, entry.Missing = false, 0, false
			local.marks.Entries[ch.ChapterKey] = entry
			changed = true
		}
	}
	if !changed {
		return nil
	}
	local.marks.Revision++
	if writeJSONAtomic(s.marksPath(key), local.marks) != nil {
		return errLibraryStorage
	}
	if local.complete {
		s.indexUnread(d, true)
	}
	return nil
}
