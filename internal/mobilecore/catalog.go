package mobilecore

import (
	"cmp"
	"crypto/sha256"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"maps"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"sync"
)

// 同一本书的目录发布、状态命令与本地读取串行，网络等待不占锁；摘要不持有各书目录。
type catalogState struct {
	books  sync.Map // bookKey -> *catalogBook
	mu     sync.Mutex
	unread map[string]int
	dirty  bool
}

type catalogBook struct {
	sync.Mutex
	request uint64
	// 关闭后仍保留打开顺序，防止迟到的旧请求重新取得写权。
	openSeq  uint64
	readerID string
}

func (c *catalogState) book(key string) *catalogBook {
	book, _ := c.books.LoadOrStore(key, &catalogBook{})
	return book.(*catalogBook)
}

func validCatalogBook(source, id string) bool {
	return source != "" && id != "" && source == strings.TrimSpace(source) && id == strings.TrimSpace(id) &&
		!strings.Contains(source, "::") && !strings.ContainsAny(source+id, "\x00\r\n")
}

// 只识别来源明示的版本标记，不把话号、标题相似、相邻位置当成相同章节的证据。
var (
	rawEdition         = regexp.MustCompile(`(?i)(?:^|[^a-z])raws?(?:$|[^a-z])`)
	chapterNumber      = regexp.MustCompile(`第?\d+(?:\.\d+)?\s*[话話章回卷]`)
	translationEdition = regexp.MustCompile(`([^\s\[\]【】()（）:：/]*(?:汉化组|漢化組|翻译组|翻譯組|译本|譯本|译组|譯組|汉化版|漢化版|简中版|繁中版))(?:\s*[:：]\s*)?([^\s\[\]【】()（）:：/]*)`)
)

func editionLabel(id, title string) string {
	if rawEdition.MatchString(title) || rawEdition.MatchString(id) {
		return "raw"
	}
	// 与 Dart ReadingAnchor._edition 同步。保留后置名称，忽略分隔冒号的全半角和空白。
	parts := translationEdition.FindStringSubmatch(chapterNumber.ReplaceAllString(title, " "))
	if parts == nil {
		return ""
	}
	return strings.ToLower(parts[1] + parts[2])
}

func chapterIdentity(book, edition, id string) string {
	return StableHash(book + "\x00" + edition + "\x00" + id)
}

func bindChapter(book, evidence string, ch *ChapterSummary) {
	ch.EditionKey = StableHash(book + "\x00" + evidence + "\x00" + editionLabel(ch.ID, ch.Title))
	ch.ChapterKey = chapterIdentity(book, ch.EditionKey, ch.ID)
}

func bindChapters(book, evidence string, chapters []ChapterSummary) {
	for i := range chapters {
		bindChapter(book, evidence, &chapters[i])
	}
}

func validChapterIdentity(book string, ch ChapterSummary) bool {
	return ch.ID != "" && ch.ID == strings.TrimSpace(ch.ID) && !strings.ContainsAny(ch.ID, "\x00\r\n") &&
		ch.EditionKey != "" && ch.ChapterKey == chapterIdentity(book, ch.EditionKey, ch.ID)
}

func validDirectory(d MangaDetail, source, id string) bool {
	if d.SourceID != source || d.BookID != id || d.BookKey != BookKey(source, id) || strings.TrimSpace(d.Title) == "" {
		return false
	}
	ids, keys := make(map[string]bool, len(d.Chapters)), make(map[string]bool, len(d.Chapters))
	for _, ch := range d.Chapters {
		if !validChapterIdentity(d.BookKey, ch) || keys[ch.ChapterKey] || strings.TrimSpace(ch.Title) == "" {
			return false
		}
		keys[ch.ChapterKey] = true
		// 丢失的旧版本仅供用户找回本机内容，不能充当来源返回的有效章节。
		if !ch.Missing {
			if ids[ch.ID] {
				return false
			}
			ids[ch.ID] = true
		}
	}
	return len(ids) != 0
}

// 读标和书签独立于可被来源刷新替换的 meta。只保存有状态的行，保留书签的原始身份和标题。
type chapterMarks struct {
	SchemaVersion int                       `json:"schemaVersion"`
	BookKey       string                    `json:"bookKey"`
	Revision      uint64                    `json:"revision"`
	Entries       map[string]ChapterSummary `json:"entries"`
}

func (s *Service) marksPath(key string) string {
	return filepath.Join(s.store.Root(), "catalog", StableHash(key)+".json")
}

func (s *Service) readMarks(key string) (chapterMarks, error) {
	var m chapterMarks
	err := readJSONFile(s.marksPath(key), &m)
	if os.IsNotExist(err) {
		return chapterMarks{SchemaVersion: 1, BookKey: key, Revision: 1, Entries: make(map[string]ChapterSummary)}, nil
	}
	if err != nil || m.SchemaVersion != 1 || m.BookKey != key || m.Revision == 0 || m.Entries == nil {
		return chapterMarks{}, errLibraryStorage
	}
	for k, ch := range m.Entries {
		if k != ch.ChapterKey || !validChapterIdentity(key, ch) || ch.MarkRevision >= m.Revision ||
			(ch.ReadState != "read" && ch.ReadState != "unread" && ch.ReadState != "inProgress") {
			return chapterMarks{}, errLibraryStorage
		}
	}
	return m, nil
}

type localCatalog struct {
	detail           MangaDetail
	complete         bool // 清单重建的临时视图不能作为完整目录，也不能生成全书未读数。
	marks            chapterMarks
	marksUnavailable bool // 读标损坏或版本未知时仍允许阅读，严禁用空状态覆盖原件。
	anchor           *ReadingAnchor
	target           offlineChapterManifest
	offline          map[string]ChapterSummary
	damaged          map[string]ChapterSummary
}

// 只有同书且全表无键的旧目录允许由完整在线结果恢复；读取仍按存储错误处理。
var errLegacyDirectory = fmt.Errorf("旧目录不完整：%w", errLibraryStorage)

// 既有 meta 只在内存中补键；取在线清单时只核对目录，不额外扫描离线图片或读标。
func (s *Service) loadDirectory(source, id string) (MangaDetail, bool, error) {
	key := BookKey(source, id)
	d, err := s.store.readBookMeta(key)
	if os.IsNotExist(err) {
		return MangaDetail{}, false, nil
	}
	if err != nil || d.BookKey != key || d.SourceID != source || d.BookID != id {
		return MangaDetail{}, false, errLibraryStorage
	}
	legacy := !slices.ContainsFunc(d.Chapters, func(ch ChapterSummary) bool {
		return ch.EditionKey != "" || ch.ChapterKey != ""
	})
	if legacy {
		bindChapters(key, "legacy", d.Chapters)
	}
	if !validDirectory(d, source, id) {
		if legacy {
			return MangaDetail{}, false, errLegacyDirectory
		}
		return MangaDetail{}, false, errLibraryStorage
	}
	return d, true, nil
}

// 调用方持有该书的锁。不在读取时迁移或按续读位置反推读标。
func (s *Service) loadCatalog(source, id, chapter string) (localCatalog, error) {
	d, cached, err := s.loadDirectory(source, id)
	if err != nil {
		return localCatalog{}, err
	}
	return s.catalogStateFor(source, id, chapter, d, cached), nil
}

func (s *Service) catalogStateFor(source, id, chapter string, d MangaDetail, cached bool) localCatalog {
	key := BookKey(source, id)
	anchor, _ := s.store.GetAnchor(key)
	if anchor != nil {
		chapter = anchor.ChapterID
	} else if cached && chapter == "" {
		chapter = d.Chapters[0].ID
	}
	marks, marksErr := s.readMarks(key)
	target, offline, damaged, fallback := s.downloader.offlineReadCatalog(source, id, chapter)
	// 只有旧副本能证明无键位置所属的旧版。GetAnchor 返回副本，补键不改动磁盘或历史。
	if anchor != nil && anchor.ChapterKey == "" && anchor.EditionKey == "" && target.ChapterKey == "" &&
		target.EditionKey == "" && target.matchesAnchor(anchor) &&
		editionLabel(chapter, anchor.ChapterTitle) == editionLabel(chapter, target.ChapterTitle) {
		off := offline[chapter]
		anchor.ChapterKey, anchor.EditionKey = off.ChapterKey, off.EditionKey
	}
	if !cached {
		metaSrc := target
		if metaSrc.ChapterID == "" {
			metaSrc = fallback
		}
		d = MangaDetail{SourceID: source, BookID: id, BookKey: key, Title: metaSrc.BookTitle,
			CoverURL: metaSrc.CoverURL, DefaultMode: metaSrc.DefaultMode}
		if d.Title == "" {
			d.Title = id
		}
		for _, ch := range offline {
			d.Chapters = append(d.Chapters, ch)
		}
		for _, ch := range damaged {
			d.Chapters = append(d.Chapters, ch)
		}
		slices.SortFunc(d.Chapters, compareLocalChapters)
	}
	if d.DefaultMode == "" {
		d.DefaultMode = DefaultReadingModeForSource(source)
	}
	return localCatalog{detail: d, complete: cached, anchor: anchor, target: target, offline: offline,
		damaged: damaged, marks: marks, marksUnavailable: marksErr != nil}
}

func compareLocalChapters(a, b ChapterSummary) int {
	return cmp.Or(cmp.Compare(a.Index, b.Index), cmp.Compare(a.ID, b.ID), cmp.Compare(a.ChapterKey, b.ChapterKey))
}

// 只补有本机副本或书签的缺失项，置于来源正序之后。换链无稳定 ID 时保留旧键，不转移读标。
// 缺失项的 Index 对齐到其在旧目录里紧邻的下一个仍存活章节的新下标（若位于末尾则取 start），
// 使连续下架多话或前部插章后，neighbors() 仍能在同一坐标系内精确阻断跨越缺章的连读。
func (l localCatalog) retainMissing(next *MangaDetail) {
	seen := make(map[string]bool, len(next.Chapters))
	start := len(next.Chapters)
	liveIndex := make(map[string]int, start)
	for _, ch := range next.Chapters {
		seen[ch.ChapterKey] = true
		liveIndex[ch.ChapterKey] = ch.Index
	}
	mappedIndex := make(map[string]int, len(l.detail.Chapters))
	if len(l.detail.Chapters) > 0 {
		ordered := slices.Clone(l.detail.Chapters)
		slices.SortStableFunc(ordered, func(a, b ChapterSummary) int {
			if c := cmp.Compare(a.Index, b.Index); c != 0 {
				return c
			}
			if a.Missing != b.Missing {
				if a.Missing {
					return -1
				}
				return 1
			}
			return 0
		})
		nextSurviving := start
		for i := len(ordered) - 1; i >= 0; i-- {
			if idx, ok := liveIndex[ordered[i].ChapterKey]; ok {
				nextSurviving = idx
			} else {
				mappedIndex[ordered[i].ChapterKey] = nextSurviving
			}
		}
	}
	retain := func(ch ChapterSummary) {
		if seen[ch.ChapterKey] || (l.offlinePages(ch) == 0 && !l.isDamaged(ch) && !l.marks.Entries[ch.ChapterKey].Bookmarked) {
			return
		}
		if idx, ok := mappedIndex[ch.ChapterKey]; ok {
			ch.Index = idx
		}
		ch.Missing = true
		ch.Downloaded, ch.OfflinePages, ch.Damaged = false, 0, false
		ch.ReadState, ch.MarkRevision, ch.Bookmarked = "", 0, false
		next.Chapters = append(next.Chapters, ch)
		seen[ch.ChapterKey] = true
	}
	for _, ch := range l.detail.Chapters {
		retain(ch)
	}
	for _, ch := range l.marks.Entries {
		if ch.Bookmarked {
			retain(ch)
		}
	}
	// 旧详情可能比下载清单更早；仅在已确认的新目录里补入这些孤立副本。
	for _, off := range l.offline {
		retain(off)
	}
	for _, dmg := range l.damaged {
		retain(dmg)
	}
	slices.SortFunc(next.Chapters[start:], compareLocalChapters)
}

func (l localCatalog) offlinePages(ch ChapterSummary) int {
	off, ok := l.offline[ch.ID]
	if !ok || !sameOfflineEdition(ch, off) {
		return 0
	}
	return off.OfflinePages
}

func (l localCatalog) isDamaged(ch ChapterSummary) bool {
	dmg, ok := l.damaged[ch.ID]
	return ok && sameOfflineEdition(ch, dmg)
}

func catalogRevision(chapters []ChapterSummary) string {
	keys, _ := json.Marshal(chapters)
	return StableHash(string(keys))
}

// 所有入口按同一规则叠加本机状态，不把下载、读标或书架字段写回来源缓存。
func (s *Service) projectCatalog(l localCatalog, online bool) MangaDetail {
	d := l.detail
	d.Authors = slices.Clone(d.Authors)
	d.Tags = slices.Clone(d.Tags)
	d.Categories = slices.Clone(d.Categories)
	d.Originals = slices.Clone(d.Originals)
	d.Characters = slices.Clone(d.Characters)
	d.Chapters = slices.Clone(d.Chapters)
	d.FromOffline, d.Warning = !online, ""
	d.MarksUnavailable = l.marksUnavailable
	if d.MarksUnavailable {
		d.Warning = "读标和书签暂不可用，已保留原始记录，可继续阅读"
	}
	d.Anchor = l.anchor
	d.InShelf, d.ShelfCategory = false, ""
	if entry, ok := s.store.GetShelfEntry(d.BookKey); ok && entry.SourceID == d.SourceID && entry.BookID == d.BookID {
		d.InShelf, d.ShelfCategory = true, entry.Category
	}
	if !l.complete {
		l.retainMissing(&d)
	}
	// 书签撤销、删除副本后，旧快照中的缺失行不再占据目录位置。
	d.Chapters = slices.DeleteFunc(d.Chapters, func(ch ChapterSummary) bool {
		return ch.Missing && !l.marks.Entries[ch.ChapterKey].Bookmarked && l.offlinePages(ch) == 0 && !l.isDamaged(ch)
	})
	d.CatalogRevision = catalogRevision(d.Chapters)
	d.StateRevision = l.marks.Revision
	var downloads []string
	for i := range d.Chapters {
		ch := &d.Chapters[i]
		mark := l.marks.Entries[ch.ChapterKey]
		ch.ReadState, ch.Bookmarked, ch.MarkRevision = mark.ReadState, mark.Bookmarked, mark.MarkRevision
		if ch.ReadState == "" && !l.marksUnavailable {
			ch.ReadState = "unread"
		}
		ch.OfflinePages = l.offlinePages(*ch)
		ch.Downloaded = ch.OfflinePages > 0
		ch.Damaged = !ch.Downloaded && l.isDamaged(*ch)
		if ch.Downloaded {
			downloads = append(downloads, ch.ChapterKey)
		} else if ch.Damaged {
			downloads = append(downloads, "damaged:"+ch.ChapterKey)
		}
	}
	// 下载集在两页之间也可能变化。状态令牌绑定本书实际命中集，不借用全局下载游标。
	if len(downloads) > 0 {
		sum := sha256.Sum256([]byte(strings.Join(downloads, "\x00")))
		d.StateRevision += binary.BigEndian.Uint64(sum[:]) >> 2
	}
	if l.complete || l.marksUnavailable {
		s.indexUnread(d, online || l.marksUnavailable)
	}
	d.ReaderPrefs = nil
	if prefs, coverURL := s.store.ResolveBookPrefsAndCover(d.BookKey); prefs != nil {
		d.ReaderPrefs = prefs
		if coverURL != "" {
			d.CoverURL = coverURL
		}
	}
	return d
}

func (s *Service) unreadIndexPath() string {
	return filepath.Join(s.store.Root(), "catalog", "unread.json")
}

func (s *Service) loadUnreadLocked() {
	if s.catalog.unread != nil {
		return
	}
	var counts map[string]int
	if err := readJSONFile(s.unreadIndexPath(), &counts); err != nil || counts == nil {
		counts = make(map[string]int)
	}
	s.catalog.unread = counts
}

// 摘要只读这一份可丢弃的轻量索引；索引缺失时按实际访问的书逐步重建，未知不报零。
func (s *Service) catalogUnreadCounts() map[string]int {
	s.catalog.mu.Lock()
	defer s.catalog.mu.Unlock()
	s.loadUnreadLocked()
	return maps.Clone(s.catalog.unread)
}

func (s *Service) indexUnread(d MangaDetail, persist bool) {
	count := 0
	for _, ch := range d.Chapters {
		if !ch.Missing && ch.ReadState == "unread" {
			count++
		}
	}
	c := &s.catalog
	c.mu.Lock()
	defer c.mu.Unlock()
	s.loadUnreadLocked()
	if prior, ok := c.unread[d.BookKey]; d.MarksUnavailable {
		// 读标未知既不是零也不是全书未读；撤销旧投影，不写回读标原件。
		if ok {
			delete(c.unread, d.BookKey)
			c.dirty = true
		}
	} else if !ok || prior != count {
		c.unread[d.BookKey], c.dirty = count, true
	}
	if persist && c.dirty {
		c.dirty = writeJSONAtomic(s.unreadIndexPath(), c.unread) != nil
	}
}
