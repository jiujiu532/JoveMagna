package mobilecore

import (
	"archive/zip"
	"cmp"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"
	"unicode"
)

func (s *Service) importLocalComic(ctx context.Context, req localComicImport) (localComicImported, error) {
	var empty localComicImported
	if !validComicFileID(req.FileID) || (req.Format != "zip" && req.Format != "cbz" && req.Format != "epub") ||
		len(req.Title) > 1024 || strings.IndexFunc(req.Title, unicode.IsControl) >= 0 {
		return empty, errLibraryInvalid
	}
	s.comicMu.Lock()
	defer s.comicMu.Unlock()
	if err := ctx.Err(); err != nil {
		return empty, err
	}
	dir, err := s.comicExchange()
	if err != nil {
		return empty, err
	}
	defer dir.Close()
	file, size, err := openComicInput(dir, req.FileID)
	if err != nil {
		return empty, err
	}
	defer file.Close()
	chapters, title, err := comicArchive(file, size, req.Format)
	if err != nil {
		return empty, err
	}
	if err := validateComicChapters(chapters); err != nil {
		return empty, err
	}
	title = cmp.Or(strings.TrimSpace(req.Title), title, "本地漫画")
	if len(title) > 1024 || strings.IndexFunc(title, unicode.IsControl) >= 0 {
		return empty, errComicArchive
	}
	if info, err := os.Lstat(s.downloader.root); err != nil || !info.IsDir() {
		return empty, errLibraryStorage
	}
	stage, err := os.MkdirTemp(s.downloader.root, ".local-*.staging")
	if err != nil {
		return empty, errLibraryStorage
	}
	defer os.RemoveAll(stage)
	detail, err := stageLocalComic(ctx, stage, title, chapters)
	if err != nil {
		return empty, err
	}
	return s.publishLocalComic(ctx, stage, detail)
}

// 固定长度的原图摘要按页、章两级顺序汇总。文件改名、重新压缩不会丢失读标或位置。
func stageLocalComic(ctx context.Context, stage, title string, chapters []comicChapter) (MangaDetail, error) {
	detail := MangaDetail{SourceID: LocalSourceID, Title: title, DefaultMode: "paged"}
	bookHash := sha256.New()
	manifests := make([]offlineChapterManifest, len(chapters))
	for i, input := range chapters {
		ch := ChapterSummary{ID: fmt.Sprintf("c%05d", i+1), Index: i, Title: input.title}
		dir := filepath.Join(stage, StableHash(ch.ID))
		if err := os.Mkdir(dir, 0o700); err != nil {
			return MangaDetail{}, errLibraryStorage
		}
		chapterHash := sha256.New()
		m := &manifests[i]
		for j, file := range input.pages {
			if err := ctx.Err(); err != nil {
				return MangaDetail{}, err
			}
			page, digest, err := stageComicPage(dir, j, file)
			if err != nil {
				return MangaDetail{}, err
			}
			chapterHash.Write(digest)
			m.Pages = append(m.Pages, page)
		}
		bookHash.Write(chapterHash.Sum(nil))
		m.Revision = hex.EncodeToString(chapterHash.Sum(nil))
		detail.Chapters = append(detail.Chapters, ch)
		detail.PageCount += len(m.Pages)
	}
	detail.BookID = hex.EncodeToString(bookHash.Sum(nil))
	detail.BookKey = BookKey(LocalSourceID, detail.BookID)
	detail.CoverURL = "local-cover://" + detail.BookID
	bindChapters(detail.BookKey, LocalSourceID, detail.Chapters)
	now := time.Now().UnixMilli()
	for i, ch := range detail.Chapters {
		if err := ctx.Err(); err != nil {
			return MangaDetail{}, err
		}
		m := &manifests[i]
		m.SchemaVersion, m.CompletedAtMs = 1, now
		m.SourceID, m.BookID, m.BookKey = detail.SourceID, detail.BookID, detail.BookKey
		m.BookTitle, m.DefaultMode, m.CoverURL = title, detail.DefaultMode, detail.CoverURL
		m.ChapterID, m.ChapterIndex, m.ChapterTitle = ch.ID, ch.Index, ch.Title
		m.EditionKey, m.ChapterKey = ch.EditionKey, ch.ChapterKey
		if err := writeJSONAtomic(filepath.Join(stage, StableHash(ch.ID), "manifest.json"), m); err != nil {
			return MangaDetail{}, errLibraryStorage
		}
	}
	return detail, nil
}

func stageComicPage(dir string, index int, f *zip.File) (offlinePageRecord, []byte, error) {
	var empty offlinePageRecord
	r, err := f.Open()
	if err != nil {
		return empty, nil, errComicArchive
	}
	defer r.Close()
	id := fmt.Sprintf("p%05d", index+1)
	filePath := filepath.Join(dir, id)
	out, err := os.OpenFile(filePath, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o600)
	if err != nil {
		return empty, nil, errLibraryStorage
	}
	h := sha256.New()
	// 多读一字节以触发 ZIP 的 EOF、长度及 CRC 校验。整书只流式处理一页。
	n, copyErr := io.Copy(io.MultiWriter(out, h), io.LimitReader(r, int64(f.UncompressedSize64)+1))
	closeErr := out.Close()
	var pathErr *os.PathError
	if closeErr != nil || errors.As(copyErr, &pathErr) {
		return empty, nil, errLibraryStorage
	}
	if copyErr != nil || n != int64(f.UncompressedSize64) {
		return empty, nil, errComicArchive
	}
	w, height, ext, err := inspectImageFileHeader(filePath)
	if err != nil || w > 100_000_000/height {
		return empty, nil, errComicArchive
	}
	if err := os.Rename(filePath, filePath+ext); err != nil {
		return empty, nil, errLibraryStorage
	}
	return offlinePageRecord{ImageID: id, Index: index, FileName: id + ext, Width: w, Height: height, Bytes: n}, h.Sum(nil), nil
}

// 整书在同一文件系统一次发布。只回滚本次创建的目录和元数据，绝不替换已有副本。
func (s *Service) publishLocalComic(ctx context.Context, stage string, detail MangaDetail) (localComicImported, error) {
	var empty localComicImported
	book := s.catalog.book(detail.BookKey)
	book.Lock()
	defer book.Unlock()
	d := s.downloader
	key := detail.BookKey
	final := filepath.Join(d.root, StableHash(key))
	info, statErr := os.Lstat(final)
	duplicate := statErr == nil
	if duplicate && !info.IsDir() || !duplicate && !os.IsNotExist(statErr) {
		return empty, errLibraryStorage
	}
	previous, cached, err := s.loadDirectory(LocalSourceID, detail.BookID)
	if err != nil {
		return empty, errLibraryStorage
	}
	// bookID 已按原图字节、页序和分章计算。只允许同一原件补回缺失或损坏的内容。
	var repairs []offlineChapterManifest
	if cached && (len(previous.Chapters) != len(detail.Chapters) || previous.PageCount != detail.PageCount) {
		return empty, errLibraryConflict
	}
	if duplicate || cached {
		for i, ch := range detail.Chapters {
			// 未知版本、错误身份和读取错误不能当作清单缺失，始终保留原文件。
			m, ok, readErr := d.readOfflineChapter(key, ch.ID)
			if readErr != nil || ok && (m.ChapterIndex != i || !sameOfflineEdition(ch, m.chapterIdentity())) {
				return empty, errLibraryConflict
			}
			if !cached {
				if !ok {
					return empty, errLibraryConflict
				}
				detail.Title, detail.Chapters[i] = m.BookTitle, m.chapterIdentity()
			}
			if good, _ := inspectOfflineChapterHealth(d.chapterDir(key, ch.ID), &m); ok && good {
				continue
			}
			if !cached || !sameOfflineEdition(ch, previous.Chapters[i]) || ch.ID != previous.Chapters[i].ID {
				return empty, errLibraryConflict
			}
			if r := s.readers.get(book.readerID); r != nil && r.ctx.Err() == nil {
				return empty, errLibraryConflict
			}
			path := filepath.Join(stage, StableHash(ch.ID), "manifest.json")
			var fresh offlineChapterManifest
			if readJSONFile(path, &fresh) != nil || (ok && m.Revision != fresh.Revision) {
				return empty, errLibraryConflict
			}
			fresh.BookTitle, fresh.ChapterTitle = previous.Title, previous.Chapters[i].Title
			if writeJSONAtomic(path, fresh) != nil {
				return empty, errLibraryStorage
			}
			repairs = append(repairs, fresh)
		}
	}
	if cached {
		detail = previous
	}
	if err := ctx.Err(); err != nil {
		return empty, err
	}
	d.indexMu.Lock()
	defer d.indexMu.Unlock()
	if !duplicate && os.Rename(stage, final) != nil {
		return empty, errLibraryStorage
	}
	if !cached && s.store.SaveBookMeta(detail) != nil {
		if !duplicate {
			_ = os.Rename(final, stage)
		}
		return empty, errLibraryStorage
	}
	if _, present := s.store.GetShelfEntry(key); !present {
		err = s.store.UpsertShelf(ShelfEntry{BookKey: key, SourceID: LocalSourceID, BookID: detail.BookID,
			Title: detail.Title, DefaultMode: detail.DefaultMode, CoverURL: detail.CoverURL})
		if err != nil {
			if !cached {
				_ = os.Remove(filepath.Join(s.store.Root(), "meta", StableHash(key)+".json"))
			}
			if !duplicate {
				_ = os.Rename(final, stage)
			}
			return empty, errLibraryStorage
		}
	}
	if duplicate && len(repairs) > 0 {
		if err := restoreComicChapters(stage, final, repairs); err != nil {
			return empty, err
		}
	}
	if !duplicate || len(repairs) > 0 {
		for _, ch := range detail.Chapters {
			d.indexChapterLocked(key, ch.ID)
		}
		d.overviewValid = false
		d.mu.Lock()
		d.offlineRevision++
		d.notifySummaryLocked()
		d.mu.Unlock()
	}
	return localComicImported{BookKey: key, BookID: detail.BookID, Title: detail.Title,
		ChapterCount: len(detail.Chapters), PageCount: detail.PageCount, Duplicate: duplicate, Repaired: len(repairs) > 0}, nil
}

// 只替换损坏章节的已验证文件，最后发布清单。中断时保留其他章节，重导可继续补齐。
func restoreComicChapters(stage, final string, repairs []offlineChapterManifest) error {
	for _, m := range repairs {
		name := StableHash(m.ChapterID)
		src, dst := filepath.Join(stage, name), filepath.Join(final, name)
		if err := os.Mkdir(dst, 0o700); err != nil && !os.IsExist(err) {
			return errLibraryStorage
		}
		if info, err := os.Lstat(dst); err != nil || !info.IsDir() {
			return errLibraryStorage
		}
		for _, page := range m.Pages {
			if err := os.Rename(filepath.Join(src, page.FileName), filepath.Join(dst, page.FileName)); err != nil {
				return errLibraryStorage
			}
		}
		if err := os.Rename(filepath.Join(src, "manifest.json"), filepath.Join(dst, "manifest.json")); err != nil {
			return errLibraryStorage
		}
	}
	return nil
}

func (s *Service) localComicCover(bookID string) ([]byte, string, error) {
	key := BookKey(LocalSourceID, bookID)
	m, ok := s.downloader.LoadOfflineChapter(key, "c00001")
	if !ok || !offlinePagesPresent(s.downloader.chapterDir(key, m.ChapterID), m.Pages[:1]) {
		return nil, "", errLibraryStorage
	}
	raw, err := s.downloader.ReadOfflineImage(key, m.ChapterID, m.Pages[0].FileName)
	if err != nil {
		return nil, "", errLibraryStorage
	}
	return raw, http.DetectContentType(raw), nil
}
