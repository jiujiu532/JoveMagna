package mobilecore

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
)

// 旧副本只属于旧版分区。仅在内存中补键，绝不按相同网址、标题让正式版本认领原图。
func (m *offlineChapterManifest) chapterIdentity() ChapterSummary {
	ch := ChapterSummary{ID: m.ChapterID, Title: m.ChapterTitle, Index: m.ChapterIndex,
		EditionKey: m.EditionKey, ChapterKey: m.ChapterKey}
	if ch.ID != "" && ch.EditionKey == "" && ch.ChapterKey == "" {
		bindChapter(m.BookKey, "legacy", &ch)
	}
	return ch
}

// 唯有无键的旧请求可退回明示版本标签匹配，副本读取前已补齐旧版双键。
func sameOfflineEdition(selected, off ChapterSummary) bool {
	if off.ChapterKey != "" || off.EditionKey != "" {
		return selected.ChapterKey == off.ChapterKey && selected.EditionKey == off.EditionKey
	}
	return editionLabel(selected.ID, selected.Title) == editionLabel(off.ID, off.Title)
}

// 无稳定键的调用只能选中唯一可读目标。缺目录时只接受从现存副本重建出的身份。
func (s *Service) manifestTarget(source, id string, selected, off ChapterSummary) (ChapterSummary, error) {
	d, cached, err := s.loadDirectory(source, id)
	if err != nil {
		return ChapterSummary{}, err
	}
	if !cached {
		// 仅旧端首次直读可在没有目录、也没有已发布副本时保留无键请求。
		if off.ID == "" && selected.EditionKey == "" && selected.ChapterKey == "" {
			return selected, nil
		}
		d.Chapters = []ChapterSummary{off}
	}
	var match ChapterSummary
	for _, ch := range d.Chapters {
		if ch.ID != selected.ID || (ch.Missing && (off.ID != ch.ID || !sameOfflineEdition(ch, off))) {
			continue
		}
		if selected.ChapterKey != "" {
			if ch.ChapterKey != selected.ChapterKey || ch.EditionKey != selected.EditionKey {
				continue
			}
		} else if selected.Title != "" && editionLabel(ch.ID, selected.Title) != editionLabel(ch.ID, ch.Title) {
			continue
		}
		if match.ID != "" {
			return ChapterSummary{}, errLibraryConflict
		}
		match = ch
	}
	if match.ID == "" {
		return ChapterSummary{}, errLibraryConflict
	}
	return match, nil
}

func (m *offlineChapterManifest) matchesAnchor(a *ReadingAnchor) bool {
	return (a.SchemaVersion == 1 || a.SchemaVersion == 2 && validStoredAnchor(m.BookKey, *a) && a.ManifestRevision == m.Revision) &&
		a.BookKey == m.BookKey && a.SourceID == m.SourceID && a.BookID == m.BookID &&
		a.ChapterID == m.ChapterID && a.ImageIndex >= 0 && a.ImageIndex < len(m.Pages) &&
		a.ImageID == m.Pages[a.ImageIndex].ImageID && (a.TotalInChapter == 0 || a.TotalInChapter == len(m.Pages)) &&
		a.RelativeOffset >= 0 && a.RelativeOffset <= 1
}

// OfflineDetail 只用本机数据打开续读目标。目标不可读时交给调用方回退，不换章、不回源。
func (s *Service) OfflineDetail(sourceID, bookID, chapterID string) (MangaDetail, bool) {
	if !validCatalogBook(sourceID, bookID) {
		return MangaDetail{}, false
	}
	key := BookKey(sourceID, bookID)
	book := s.catalog.book(key)
	book.Lock()
	defer book.Unlock()

	local, err := s.loadCatalog(sourceID, bookID, chapterID)
	if err != nil {
		return MangaDetail{}, false
	}
	// 历史和书架只是投影，不能覆盖按书保存的最新位置。
	anchor := local.anchor
	if anchor != nil {
		if !local.target.matchesAnchor(anchor) {
			return MangaDetail{}, false
		}
		chapterID = anchor.ChapterID
	} else if chapterID == "" && local.complete {
		chapterID = local.detail.Chapters[0].ID
	}
	if strings.TrimSpace(chapterID) == "" || local.target.ChapterID != chapterID {
		return MangaDetail{}, false
	}

	detail := s.projectCatalog(local, false)
	// 只按可读行定位，不能让失效的旧书签遮住唯一正文，也不能拿另一版的下载续读。
	var match *ChapterSummary
	for i := range detail.Chapters {
		ch := &detail.Chapters[i]
		if ch.ID != chapterID || (ch.Missing && !ch.Downloaded) {
			continue
		}
		// 有证据的旧锚点已由 catalogStateFor 补键，其余无键位置不能套用到同址新版。
		if anchor != nil && (anchor.EditionKey != ch.EditionKey || anchor.ChapterKey != ch.ChapterKey) {
			continue
		}
		if match != nil {
			return MangaDetail{}, false
		}
		match = ch
	}
	if match == nil || !match.Downloaded {
		return MangaDetail{}, false
	}
	return detail, true
}

// 只遍历这本书已发布的清单，不扫全库，也不对目录中每个未下载的章节试读文件。
func (d *OfflineDownloader) offlineReadCatalog(sourceID, bookID, chapterID string) (
	offlineChapterManifest,
	map[string]ChapterSummary,
	map[string]ChapterSummary,
	offlineChapterManifest,
) {
	key := BookKey(sourceID, bookID)
	bookDir := filepath.Join(d.root, StableHash(key))
	entries, err := os.ReadDir(bookDir)
	if err != nil {
		return offlineChapterManifest{}, nil, nil, offlineChapterManifest{}
	}
	var target, fallback offlineChapterManifest
	available := make(map[string]ChapterSummary, len(entries))
	damaged := make(map[string]ChapterSummary)
	for _, entry := range entries {
		if !entry.IsDir() {
			continue
		}
		dir := filepath.Join(bookDir, entry.Name())
		var m offlineChapterManifest
		if readJSONFile(filepath.Join(dir, "manifest.json"), &m) != nil || m.SchemaVersion != 1 ||
			m.BookKey != key || m.SourceID != sourceID || m.BookID != bookID ||
			m.ChapterID == "" || StableHash(m.ChapterID) != entry.Name() || len(m.Pages) == 0 {
			continue
		}
		if strings.TrimSpace(m.ChapterTitle) == "" {
			m.ChapterTitle = "本机章节"
		}
		ch := m.chapterIdentity()
		if !validChapterIdentity(key, ch) {
			continue
		}
		if fallback.ChapterID == "" {
			fallback = m
		}
		if healthy, _ := inspectOfflineChapterHealth(dir, &m); !healthy {
			ch.Damaged = true
			damaged[m.ChapterID] = ch
			continue
		}
		ch.Downloaded, ch.OfflinePages = true, len(m.Pages)
		available[m.ChapterID] = ch
		// 缺少详情缓存时可从一份有效清单取得书名和封面；续读仍须核对原目标。
		if m.ChapterID == chapterID || (chapterID == "" && target.ChapterID == "") {
			target = m
		}
	}
	return target, available, damaged, fallback
}

// 清单修订可能跨版本重复。绑定完整发布记录（含双键、发布时间和页表），不对正文重算摘要。
func (m *offlineChapterManifest) publicationKey() string {
	data, _ := json.Marshal(m)
	return StableHash(string(data))
}

func (d *OfflineDownloader) readPublishedImage(target imageTokenTarget) ([]byte, error) {
	// 不允许复核完成后、读文件前发布或删除同名章节。
	d.indexMu.Lock()
	defer d.indexMu.Unlock()
	m, ok := d.LoadOfflineChapter(target.bookKey, target.chapterID)
	if !ok || m.publicationKey() != target.publication {
		return nil, errLibraryConflict
	}
	return d.ReadOfflineImage(target.bookKey, target.chapterID, target.fileName)
}

// 续读只核对页身份和文件状态，不读取、解码或计算整章图片摘要。
func offlinePagesPresent(dir string, pages []offlinePageRecord) bool {
	images, files := make(map[string]bool, len(pages)), make(map[string]bool, len(pages))
	for i, p := range pages {
		if p.Index != i || p.ImageID == "" || images[p.ImageID] || files[p.FileName] ||
			!filepath.IsLocal(p.FileName) || filepath.Base(p.FileName) != p.FileName || p.FileName == "manifest.json" {
			return false
		}
		images[p.ImageID], files[p.FileName] = true, true
		info, err := os.Lstat(filepath.Join(dir, p.FileName))
		if err != nil || !info.Mode().IsRegular() || info.Size() == 0 || p.Bytes > 0 && info.Size() != p.Bytes {
			return false
		}
	}
	return len(pages) > 0
}
