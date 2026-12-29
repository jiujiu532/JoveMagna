package mobilecore

import (
	"cmp"
	"crypto/rand"
	"crypto/sha256"
	"encoding/json"
	"math"
	"regexp"
	"slices"
	"strings"
	"time"
)

type migrationSelection struct {
	ID            string `json:"id"`
	FromBookKey   string `json:"fromBookKey"`
	TargetBookKey string `json:"targetBookKey"`
}

type migrationMergeResult struct {
	Matched   int `json:"matched"`
	Read      int `json:"read"`
	Bookmarks int `json:"bookmarks"`
}

type migrationMatchItem struct {
	Title       string `json:"title"`
	TargetTitle string `json:"targetTitle"`
	Status      string `json:"status"`
}

type migrationMatchPreview struct {
	migrationMergeResult
	PreviewID string               `json:"previewId"`
	Missing   int                  `json:"missing"`
	Conflicts int                  `json:"conflicts"`
	Items     []migrationMatchItem `json:"items"`
}

type migrationMatch struct {
	id        string
	expiresAt time.Time
	selection migrationSelection
	base      [32]byte
	applied   bool
	result    migrationMergeResult
}

type migrationCatalog struct {
	Detail MangaDetail
	Marks  chapterMarks
	Entry  ShelfEntry
	Anchor ReadingAnchor
}

func (s *Service) matchMigration(req migrationSelection) (migrationMatchPreview, error) {
	if (req.ID == "") == (req.FromBookKey == "") || req.FromBookKey == req.TargetBookKey || len(req.ID) > 128 {
		return migrationMatchPreview{}, errLibraryInvalid
	}
	m := &s.migrations
	m.mu.Lock()
	defer m.mu.Unlock()
	m.prune(time.Now())
	p := migrationMatch{id: rand.Text(), selection: req}
	out, err := s.planMigration(&p, false)
	if err != nil {
		return migrationMatchPreview{}, err
	}
	p.expiresAt = time.Now().Add(backupPreviewTTL)
	m.matches = append(m.matches, p)
	if len(m.matches) > maxBackupPreviews {
		m.matches = slices.Delete(m.matches, 0, 1)
	}
	return out, nil
}

func (s *Service) mergeMigration(id string) (migrationMergeResult, error) {
	if id == "" {
		return migrationMergeResult{}, errLibraryInvalid
	}
	m := &s.migrations
	m.mu.Lock()
	defer m.mu.Unlock()
	m.prune(time.Now())
	for i := range m.matches {
		p := &m.matches[i]
		if p.id != id {
			continue
		}
		if !p.applied {
			if _, err := s.planMigration(p, true); err != nil {
				// 预览时已验证过选择，确认时目标不再存在也属于修订冲突。
				if err == errLibraryInvalid {
					err = errLibraryConflict
				}
				return migrationMergeResult{}, err
			}
			p.applied = true
		}
		return p.result, nil
	}
	return migrationMergeResult{}, errLibraryConflict
}

// 只读已缓存的完整目录与独立读标。projectCatalog 可能维护索引，预览不能调用。
func (s *Service) migrationCatalogLocked(key string) (migrationCatalog, error) {
	source, id, _ := splitValidBookKey(key)
	d, cached, err := s.loadDirectory(source, id)
	if err != nil {
		return migrationCatalog{}, err
	}
	if !cached || len(d.Chapters) > migrationMaxPerBook {
		return migrationCatalog{}, errLibraryInvalid
	}
	marks, err := s.readMarks(key)
	if err != nil {
		return migrationCatalog{}, err
	}
	return migrationCatalog{Detail: d, Marks: marks, Entry: s.store.shelf[key], Anchor: s.store.anchors[key]}, nil
}

func (c migrationCatalog) sourceBook() migrationBook {
	b := migrationBook{Title: c.Detail.Title, Categories: normalizeShelfCategories(c.Entry.Categories, c.Entry.Category)}
	for _, chapter := range c.Detail.Chapters {
		mark := c.Marks.Entries[chapter.ChapterKey]
		b.Chapters = append(b.Chapters, migrationChapter{URL: chapter.ID, Title: chapter.Title,
			Read: mark.ReadState == "read", Bookmark: mark.Bookmarked, missing: chapter.Missing})
	}
	return b
}

// 调用方持有 migrations.mu。确认只接收随机预览号，按预览时的选择在相同锁内重新取证、计算和提交。
func (s *Service) planMigration(p *migrationMatch, commit bool) (migrationMatchPreview, error) {
	out := migrationMatchPreview{PreviewID: p.id, Items: []migrationMatchItem{}}
	req := p.selection
	keys := []string{req.TargetBookKey}
	var source migrationBook
	var pendingBase [32]byte
	if req.FromBookKey != "" {
		keys = append(keys, req.FromBookKey)
		slices.Sort(keys)
	} else {
		lib, digest, err := s.readMigrationLibrary()
		if err != nil {
			return out, err
		}
		pendingBase = digest
		for _, b := range lib.Books {
			if b.ID == req.ID {
				source = b
				break
			}
		}
		if source.ID == "" {
			return out, errLibraryInvalid
		}
	}
	s.library.batchMu.Lock()
	defer s.library.batchMu.Unlock()
	for _, key := range keys {
		if _, _, ok := splitValidBookKey(key); !ok || len(key) > 8192 {
			return out, errLibraryInvalid
		}
		book := s.catalog.book(key)
		book.Lock()
		defer book.Unlock()
		if commit && book.readerID != "" {
			if r := s.readers.get(book.readerID); r != nil && r.ctx.Err() == nil {
				return out, errLibraryConflict
			}
		}
	}
	s.downloader.indexMu.Lock()
	defer s.downloader.indexMu.Unlock()
	s.store.settingsMu.Lock()
	defer s.store.settingsMu.Unlock()
	s.store.mu.Lock()
	defer s.store.mu.Unlock()
	if s.store.shelfReadOnly {
		return out, errLibraryStorage
	}
	var from migrationCatalog
	if req.FromBookKey != "" {
		var err error
		from, err = s.migrationCatalogLocked(req.FromBookKey)
		if err != nil {
			return out, err
		}
		if from.Entry.BookKey == "" {
			if commit {
				return out, errLibraryConflict
			}
			return out, errLibraryInvalid
		}
		source = from.sourceBook()
	}
	target, err := s.migrationCatalogLocked(req.TargetBookKey)
	if err != nil {
		return out, err
	}
	// 同话数的换链、同修订的外部替换、在另一界面修改分类或续读位置都需要重新预览。
	hash := sha256.New()
	enc := json.NewEncoder(hash)
	for _, snapshot := range []any{req, pendingBase, from, target, s.store.settings.Revision} {
		if enc.Encode(snapshot) != nil {
			return out, errLibraryStorage
		}
	}
	base := [32]byte(hash.Sum(nil))
	if commit && (base != p.base || !time.Now().Before(p.expiresAt)) {
		return out, errLibraryConflict
	}
	out.compareChapters(source, &target)
	if !commit {
		p.base, p.result = base, out.migrationMergeResult
		return out, nil
	}
	if out.Matched == 0 || out.migrationMergeResult != p.result {
		return out, errLibraryConflict
	}
	if out.Read > 0 || out.Bookmarks > 0 {
		if target.Marks.Revision >= math.MaxUint64-1 {
			return out, errLibraryStorage
		}
		target.Marks.Revision++
	}
	return out, s.commitMigrationLocked(target, source.Categories, out.Read+out.Bookmarks > 0)
}

var (
	migrationVolume  = regexp.MustCompile(`(?i)(?:第\s*([0-9]+)\s*[卷巻]|\bvol(?:ume)?\.?\s*([0-9]+)\b)`)
	migrationNumber  = regexp.MustCompile(`^(?:第|chapter|ch\.?|episode|ep\.?|#)?([0-9]+(?:\.[0-9]+)?)(?:话|話|章|回)?(.*)$`)
	migrationSpecial = regexp.MustCompile(`(?i)番外|外[传傳篇]|特[别別典刊]|加[笔筆更]|附[录錄]|序章|[后後]记|插曲|短篇|单行本|單行本|[卷巻]|extra|bonus|special|omake|side\s*story|prologue|epilogue|volume|vol\.`)
)

type migrationIdentity struct {
	key, suffix, edition string
	conflict             bool
}

func migrationNumberKey(n string) string {
	whole, fraction, _ := strings.Cut(n, ".")
	whole = cmp.Or(strings.TrimLeft(whole, "0"), "0")
	if fraction = strings.TrimRight(fraction, "0"); fraction != "" {
		return whole + "." + fraction
	}
	return whole
}

// 章号只用于找候选。标题剩余部分和明确译本也要相同，不能让较早遇到的一版抢占重号。
func identifyMigrationChapter(ch migrationChapter, bookEdition string) migrationIdentity {
	name := strings.ToLower(strings.Join(strings.Fields(ch.Title), ""))
	label := cmp.Or(editionLabel(ch.URL, ch.Title), bookEdition)
	id := migrationIdentity{key: "title:" + name, edition: label, conflict: ch.Untitled || name == "" || migrationSpecial.MatchString(name)}
	if group := strings.ToLower(strings.Join(strings.Fields(ch.Scanlator), "")); group != "" && group != label {
		id.conflict = true
	}
	// 译组前缀不能掩盖重号，保留前后标题以区分不同版本。
	parts := migrationNumber.FindStringSubmatch(name)
	if parts == nil {
		if embedded := chapterNumber.FindStringIndex(name); embedded != nil {
			parts = migrationNumber.FindStringSubmatch(name[embedded[0]:])
			id.suffix = name[:embedded[0]] + "\x00"
		}
	}
	if parts != nil {
		number := migrationNumberKey(parts[1])
		id.key, id.suffix = "number:"+number, id.suffix+parts[2]
		if ch.Number != "" && migrationNumberKey(ch.Number) != number {
			id.conflict = true
		}
	} else if ch.Number != "" {
		// 备份给出的数字没有章名佐证，只参与重号检测。
		id.key, id.conflict = "number:"+migrationNumberKey(ch.Number), true
	}
	return id
}

func migrationBookVolume(title string) string {
	if parts := migrationVolume.FindStringSubmatch(title); parts != nil {
		return migrationNumberKey(cmp.Or(parts[1], parts[2]))
	}
	return ""
}

func (out *migrationMatchPreview) compareChapters(from migrationBook, to *migrationCatalog) {
	sourceIDs := make([]migrationIdentity, len(from.Chapters))
	sourceCounts := make(map[string]int)
	urls := make(map[string]int)
	fromEdition := editionLabel(from.URL, from.Title)
	fromVolume, toVolume := migrationBookVolume(from.Title), migrationBookVolume(to.Detail.Title)
	for i, ch := range from.Chapters {
		sourceIDs[i] = identifyMigrationChapter(ch, fromEdition)
		// 本机目录不含独立语言字段，不能以站名或默认语言代替译本证据。
		volume := strings.TrimSpace(ch.Volume)
		if volume != "" {
			volume = migrationNumberKey(volume)
		}
		if cmp.Or(volume, fromVolume) != toVolume || (fromVolume != "" && fromVolume != toVolume) || strings.TrimSpace(ch.Language) != "" {
			sourceIDs[i].conflict = true
		}
		sourceCounts[sourceIDs[i].key]++
		if ch.URL != "" {
			urls[ch.URL]++
		}
	}
	targetIDs := make([]migrationIdentity, len(to.Detail.Chapters))
	candidates := make(map[string][]int)
	targetEdition := editionLabel("", to.Detail.Title)
	for i, ch := range to.Detail.Chapters {
		if !ch.Missing {
			id := identifyMigrationChapter(migrationChapter{URL: ch.ID, Title: ch.Title}, targetEdition)
			targetIDs[i] = id
			candidates[id.key] = append(candidates[id.key], i)
		}
	}
	for i, ch := range from.Chapters {
		id := sourceIDs[i]
		targets := candidates[id.key]
		item := migrationMatchItem{Title: ch.Title, Status: "conflict"}
		switch {
		case ch.missing:
			item.Status = "missing"
		case ch.Untitled:
		case sourceCounts[id.key] > 1 || len(targets) > 1 || urls[ch.URL] > 1:
			item.Status = "duplicate"
		case id.conflict:
		case len(targets) == 0:
			item.Status = "missing"
		default:
			idx := targets[0]
			target := to.Detail.Chapters[idx]
			item.TargetTitle = target.Title
			if id == targetIDs[idx] {
				item.Status = "matched"
				out.transferMark(ch, target, to)
			}
		}
		switch item.Status {
		case "missing":
			out.Missing++
		case "matched":
			out.Matched++
		default:
			out.Conflicts++
		}
		out.Items = append(out.Items, item)
	}
}

func (out *migrationMatchPreview) transferMark(ch migrationChapter, target ChapterSummary, to *migrationCatalog) {
	old := to.Marks.Entries[target.ChapterKey]
	mark := cleanChapterMarkEntry(target)
	mark.MarkRevision, mark.ReadState, mark.Bookmarked = old.MarkRevision, cmp.Or(old.ReadState, "unread"), old.Bookmarked
	// 手动未读、在读和当前位置优先。书签独立取并集，计数只反馈实际新增的标记。
	anchored := to.Anchor.ChapterKey == target.ChapterKey || to.Anchor.ChapterID == target.ID
	if ch.Read && mark.ReadState == "unread" && mark.MarkRevision == 0 && !anchored {
		mark.ReadState = "read"
		mark.MarkRevision++
		out.Read++
	}
	if ch.Bookmark && !mark.Bookmarked {
		mark.Bookmarked = true
		out.Bookmarks++
	}
	if mark.ReadState != cmp.Or(old.ReadState, "unread") || mark.Bookmarked != old.Bookmarked {
		to.Marks.Entries[target.ChapterKey] = mark
	}
}
