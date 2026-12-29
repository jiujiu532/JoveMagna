package mobilecore

import (
	"archive/zip"
	"cmp"
	"context"
	"fmt"
	"image"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"unicode"
)

type exportableComic struct {
	BookKey  string              `json:"bookKey"`
	BookID   string              `json:"bookId"`
	SourceID string              `json:"sourceId"`
	Title    string              `json:"title"`
	Chapters []exportableChapter `json:"chapters"`
}

type exportableChapter struct {
	ID    string `json:"id"`
	Title string `json:"title"`
}

func (s *Service) exportableComics() []exportableComic {
	out := []exportableComic{}
	for _, book := range s.downloader.Overview(0).OfflineBooks {
		if !validCatalogBook(book.SourceID, book.BookID) || book.BookKey != BookKey(book.SourceID, book.BookID) {
			continue
		}
		item := exportableComic{BookKey: book.BookKey, BookID: book.BookID, SourceID: book.SourceID, Title: cmp.Or(book.Title, book.BookID)}
		slices.SortFunc(book.Chapters, compareLocalChapters)
		for _, ch := range book.Chapters {
			if !ch.Damaged && ch.Downloaded && validChapterIdentity(book.BookKey, ch) {
				item.Chapters = append(item.Chapters, exportableChapter{ID: ch.ID, Title: cmp.Or(ch.Title, "本机章节")})
			}
		}
		if len(item.Chapters) > 0 {
			out = append(out, item)
		}
	}
	return out
}

func (s *Service) exportLocalComic(ctx context.Context, req localComicExport) (localComicExported, error) {
	var empty localComicExported
	source, id, ok := splitValidBookKey(req.BookKey)
	if !ok || strings.TrimSpace(req.ChapterID) != req.ChapterID || strings.ContainsAny(req.ChapterID, "\x00\r\n") {
		return empty, errLibraryInvalid
	}
	s.comicMu.Lock()
	defer s.comicMu.Unlock()
	if err := ctx.Err(); err != nil {
		return empty, err
	}
	d := s.downloader
	_, available, damaged, fallback := d.offlineReadCatalog(source, id, req.ChapterID)
	if req.ChapterID == "" && source == LocalSourceID {
		// 本地整书必须覆盖最初导入的完整目录，不能把缺清单的章节默默跳过。
		detail, cached, err := s.loadDirectory(source, id)
		if err != nil || !cached || len(damaged) != 0 || len(available) != len(detail.Chapters) {
			return empty, errLibraryConflict
		}
		for _, ch := range detail.Chapters {
			if off, found := available[ch.ID]; !found || !sameOfflineEdition(ch, off) {
				return empty, errLibraryConflict
			}
		}
	}
	var chapters []ChapterSummary
	for _, ch := range available {
		if req.ChapterID == "" || req.ChapterID == ch.ID {
			chapters = append(chapters, ch)
		}
	}
	if len(chapters) == 0 {
		return empty, errLibraryInvalid
	}
	slices.SortFunc(chapters, compareLocalChapters)
	if req.ChapterIDs != nil && (req.ChapterID != "" || !slices.EqualFunc(req.ChapterIDs, chapters, func(id string, ch ChapterSummary) bool {
		return id == ch.ID
	})) {
		return empty, errLibraryConflict
	}
	res := localComicExported{FileID: newComicFileID(), Title: cmp.Or(fallback.BookTitle, id), ChapterCount: len(chapters)}
	dir, err := s.comicExchange()
	if err != nil {
		return empty, err
	}
	defer dir.Close()
	out, err := dir.OpenFile(res.FileID, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o600)
	if err != nil {
		return empty, errLibraryStorage
	}
	complete := false
	defer func() {
		if !complete {
			out.Close()
			_ = dir.Remove(res.FileID)
		}
	}()
	zw := zip.NewWriter(out)
	remaining := int64(comicMaxArchive)
	for i, ch := range chapters {
		if res.PageCount+ch.OfflinePages > comicMaxPages {
			return empty, errComicLimit
		}
		if err := d.writeComicChapter(ctx, zw, req.BookKey, i, ch, &remaining); err != nil {
			return empty, err
		}
		res.PageCount += ch.OfflinePages
	}
	if zw.Close() != nil || out.Sync() != nil {
		return empty, errLibraryStorage
	}
	info, err := out.Stat()
	if out.Close() != nil || err != nil {
		return empty, errLibraryStorage
	}
	if info.Size() > comicMaxArchive {
		return empty, errComicLimit
	}
	if err := ctx.Err(); err != nil {
		return empty, err
	}
	complete = true
	return res, nil
}

// 读取期间不持全库下载锁。以打开的目录句柄固定这一版，结束时复核发布记录。
func (d *OfflineDownloader) writeComicChapter(ctx context.Context, zw *zip.Writer, key string, index int, ch ChapterSummary, remaining *int64) error {
	m, exists, err := d.readerCopy(key, ch)
	if err != nil || !exists || len(m.Pages) != ch.OfflinePages {
		return errLibraryConflict
	}
	path := d.chapterDir(key, ch.ID)
	for _, name := range []string{d.root, filepath.Dir(path), path} {
		if st, err := os.Lstat(name); err != nil || !st.IsDir() {
			return errLibraryStorage
		}
	}
	dir, err := os.OpenRoot(path)
	if err != nil {
		return errLibraryStorage
	}
	defer dir.Close()
	folder := fmt.Sprintf("%04d %s", index+1, comicExportTitle(ch.Title))
	for i, page := range m.Pages {
		if err := ctx.Err(); err != nil {
			return err
		}
		if err := writeComicPage(zw, dir, page, fmt.Sprintf("%s/%05d", folder, i+1), remaining); err != nil {
			return err
		}
	}
	d.indexMu.Lock()
	current, ok := d.LoadOfflineChapter(key, ch.ID)
	d.indexMu.Unlock()
	if !ok || current.publicationKey() != m.publicationKey() {
		return errLibraryConflict
	}
	return nil
}

func comicExportTitle(title string) string {
	var clean strings.Builder
	for _, r := range title {
		if clean.Len() >= 160 {
			break
		}
		if unicode.IsControl(r) || strings.ContainsRune(`<>:"/\|?*`, r) {
			r = '_'
		}
		clean.WriteRune(r)
	}
	return cmp.Or(strings.Trim(clean.String(), " ."), "正文")
}

func writeComicPage(zw *zip.Writer, dir *os.Root, page offlinePageRecord, base string, remaining *int64) error {
	info, err := dir.Lstat(page.FileName)
	if err != nil || !info.Mode().IsRegular() || info.Size() <= 0 || page.Bytes > 0 && info.Size() != page.Bytes {
		return errLibraryStorage
	}
	if info.Size() > comicMaxPage || info.Size() > *remaining {
		return errComicLimit
	}
	file, err := dir.Open(page.FileName)
	if err != nil {
		return errLibraryStorage
	}
	defer file.Close()
	if actual, err := file.Stat(); err != nil || !os.SameFile(info, actual) || !singleComicLink(file, actual) {
		return errLibraryStorage
	}
	cfg, kind, err := image.DecodeConfig(file)
	if err != nil || cfg.Width <= 0 || cfg.Height <= 0 || page.Width > 0 && cfg.Width != page.Width || page.Height > 0 && cfg.Height != page.Height {
		return errLibraryStorage
	}
	switch kind {
	case "jpeg":
		kind = "jpg"
	case "png", "gif", "webp":
	default:
		return errLibraryStorage
	}
	if _, err := file.Seek(0, io.SeekStart); err != nil {
		return errLibraryStorage
	}
	entry, err := zw.CreateHeader(&zip.FileHeader{Name: base + "." + kind, Method: zip.Store})
	if err != nil {
		return errLibraryStorage
	}
	n, err := io.Copy(entry, io.LimitReader(file, info.Size()+1))
	if err != nil || n != info.Size() {
		return errLibraryStorage
	}
	*remaining -= n
	return nil
}
