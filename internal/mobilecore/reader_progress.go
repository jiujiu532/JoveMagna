package mobilecore

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// 读不到或读不懂的按书位置不是「从未读过」。启动缓存只用于展示，写入前仍核对原件。
// 调用方持有 store.mu；旧版入口也必须经过这里，避免覆盖未知版本或损坏记录。
func (s *LocalStore) checkProgressLocked(key string) error {
	a, exists := s.anchors[key]
	raw, err := os.ReadFile(filepath.Join(s.root, "progress", StableHash(key)+".json"))
	if os.IsNotExist(err) && !exists {
		return nil
	}
	if err != nil || !exists || a.BookKey != key || (a.SchemaVersion != 1 && a.SchemaVersion != 2) {
		return errLibraryStorage
	}
	var disk ReadingAnchor
	fields, err := settingsObject(raw)
	if err != nil || json.Unmarshal(raw, &disk) != nil || disk != a || fields["imageIndex"] == nil || fields["relativeOffset"] == nil {
		return errLibraryStorage
	}
	return nil
}

func (s *LocalStore) beginReaderProgress(key string) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.readerBooks[key] = true
	if s.checkProgressLocked(key) != nil {
		return true
	}
	a, exists := s.anchors[key]
	return exists && !validStoredAnchor(key, a)
}

func validStoredAnchor(key string, a ReadingAnchor) bool {
	if !validCatalogBook(a.SourceID, a.BookID) || a.BookKey != key || BookKey(a.SourceID, a.BookID) != key ||
		strings.TrimSpace(a.ChapterID) == "" || a.ImageIndex < 0 || a.TotalInChapter < 0 ||
		!(a.RelativeOffset >= 0 && a.RelativeOffset <= 1) || !(a.ViewportAnchor >= 0 && a.ViewportAnchor <= 1) {
		return false
	}
	if a.SchemaVersion == 1 && a.ChapterKey == "" && a.EditionKey == "" {
		return true
	}
	if !validChapterIdentity(key, ChapterSummary{ID: a.ChapterID, EditionKey: a.EditionKey, ChapterKey: a.ChapterKey}) {
		return false
	}
	if a.SchemaVersion == 1 {
		return true
	}
	return a.SchemaVersion == 2 && strings.TrimSpace(a.ManifestRevision) != "" && a.ImageID != "" &&
		a.ImageIndex < a.TotalInChapter && a.ViewportAnchor == .5 &&
		(a.ReadingMode == "webtoon" && a.Direction == "vertical" ||
			a.ReadingMode == "paged" && (a.Direction == "ltr" || a.Direction == "rtl"))
}

func sameReaderChapter(a *ReadingAnchor, ch ChapterSummary) bool {
	return a.ChapterID == ch.ID && a.EditionKey == ch.EditionKey && a.ChapterKey == ch.ChapterKey
}

func readerAnchorStatus(a *ReadingAnchor, m ChapterManifest, resume, protected bool) (string, *ReadingAnchor) {
	if protected {
		return "protected", nil
	}
	if a == nil || a.ChapterID != m.ChapterID || a.EditionKey != m.EditionKey || a.ChapterKey != m.ChapterKey {
		return "none", nil // 用户明确另选一章，不把旧页序套给新章。
	}
	if a.SchemaVersion != 2 || a.ManifestRevision != m.Revision || a.TotalInChapter != len(m.Pages) ||
		a.ImageIndex >= len(m.Pages) || a.ImageID != m.Pages[a.ImageIndex].ImageID {
		// 当前来源的 p001 仅代表页序。保留旧页号（包括越界），由界面决定是否可试读。
		return "confirm", a
	}
	if resume {
		return "exact", a
	}
	return "none", nil
}

func (s *Service) commitReader(q readerCommit) error {
	if q.ReaderID == "" || q.Seq == 0 || q.ManifestRevision == "" {
		return errLibraryInvalid
	}
	r := s.readers.get(q.ReaderID)
	if r == nil {
		return errLibraryConflict
	}
	r.book.Lock()
	defer r.book.Unlock()
	if !r.active() || r.anchorStatus == "protected" {
		return errLibraryConflict
	}
	if q == r.lastCommit {
		return nil
	}
	if q.Seq <= r.lastCommit.Seq || q.Confirm != (r.anchorStatus == "confirm") {
		return errLibraryConflict
	}
	d, a := r.detail, q.Anchor
	ch := r.chapters[a.ChapterKey]
	if ch == nil || !sameReaderChapter(&a, ch.chapter) || a.SourceID != d.SourceID || a.BookID != d.BookID ||
		a.SchemaVersion != 2 || !validStoredAnchor(d.BookKey, a) || a.ManifestRevision != q.ManifestRevision ||
		q.ManifestRevision != ch.manifest.Revision || a.TotalInChapter != len(ch.manifest.Pages) {
		return errLibraryConflict
	}
	p := ch.manifest.Pages[a.ImageIndex]
	// 出帧由 Flutter 取证；核心至少能拒绝没成功交付到本会话的图片或错误页号。
	if a.ImageID != p.ImageID || p.Index != a.ImageIndex || !ch.served[p.ImageToken] || !s.readerDirectoryCurrent(r) {
		return errLibraryConflict
	}
	if ch.manifest.Offline {
		s.downloader.indexMu.Lock()
		defer s.downloader.indexMu.Unlock()
		if !s.downloader.readerPublicationCurrent(ch) {
			return errLibraryConflict
		}
	}
	s.store.mu.Lock()
	defer s.store.mu.Unlock()
	if err := s.store.checkProgressLocked(d.BookKey); err != nil {
		return err
	}
	a.ChapterTitle = ch.chapter.Title
	a.UpdatedAtMs = time.Now().UnixMilli()
	if err := s.store.saveProgressLocked(a, d.Title, d.CoverURL, d.AltCoverURL); err != nil {
		return errLibraryStorage
	}
	// 只有主记录原子替换成功才推进序号和解除试读保护，历史索引可重建。
	r.lastCommit, r.anchorStatus = q, "exact"
	return nil
}

// 在书锁、索引锁内复核。手动命令不经过此处；旧客户端仅可操作尚未切换到会话协议的书。
func (s *Service) readerMarkAllowed(book *catalogBook, c libraryCommand) bool {
	if c.ReaderID == "" {
		if book.openSeq != 0 {
			return false
		}
		key := BookKey(c.SourceID, c.BookID)
		s.store.mu.RLock()
		defer s.store.mu.RUnlock()
		a, ok := s.store.anchors[key]
		return (!ok || a.SchemaVersion == 1) && s.store.checkProgressLocked(key) == nil
	}
	r := s.readers.get(c.ReaderID)
	if r == nil || r.book != book || !r.active() || (r.anchorStatus != "none" && r.anchorStatus != "exact") {
		return false
	}
	ch := r.chapters[c.ChapterKeys[0]]
	if ch == nil || ch.chapter.EditionKey != c.EditionKey || ch.chapter.MarkRevision != *c.MarkRevision ||
		(ch.manifest.Offline && !s.downloader.readerPublicationCurrent(ch)) || !s.readerDirectoryCurrent(r) {
		return false
	}
	if c.Mode == "autoRead" {
		pages := ch.manifest.Pages
		return ch.served[pages[len(pages)-1].ImageToken]
	}
	for _, served := range ch.served {
		if served {
			return true
		}
	}
	return false
}
