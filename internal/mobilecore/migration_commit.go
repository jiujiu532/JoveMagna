package mobilecore

import (
	"cmp"
	"maps"
	"math"
	"os"
	"path/filepath"
	"slices"
	"time"
)

// 已在架的目标只追加分类，保留其封面、排序、追更与自动下载；新目标的书目仅取自本机目录。
func migrationShelfEntry(target migrationCatalog, categories []string) ShelfEntry {
	entry := target.Entry
	if entry.BookKey == "" {
		d := target.Detail
		entry = ShelfEntry{BookKey: d.BookKey, SourceID: d.SourceID, BookID: d.BookID,
			Title: d.Title, CoverURL: d.CoverURL, AltCoverURL: d.AltCoverURL,
			Authors: d.Authors, Tags: d.Tags, AddedAtMs: time.Now().UnixMilli(),
			DefaultMode: cmp.Or(d.DefaultMode, DefaultReadingModeForSource(d.SourceID))}
	} else {
		entry.Categories = normalizeShelfCategories(entry.Categories, entry.Category)
	}
	entry.Categories = normalizeShelfCategories(append(entry.Categories, categories...), entry.Category)
	entry.Category = entry.Categories[0]
	return entry
}

// 在同一组书锁和设置、书架锁内保留前件。后续文件替换失败时，只撤销本次已成功的写入。
func migrationUndo(path string) (func() error, error) {
	old, err := os.ReadFile(path)
	if os.IsNotExist(err) {
		return func() error { return os.Remove(path) }, nil
	}
	if err != nil {
		return nil, errLibraryStorage
	}
	return func() error { return writeBytesAtomic(path, old) }, nil
}

func (s *Service) commitMigrationLocked(target migrationCatalog, categories []string, marksChanged bool) error {
	store := s.store
	entry := migrationShelfEntry(target, categories)
	shelfChanged := !shelfEntryEqualPersisted(target.Entry, entry)
	nextSettings := store.settings.clone()
	for _, name := range entry.Categories {
		if !slices.Contains(nextSettings.ShelfCategories, name) {
			nextSettings.ShelfCategories = append(nextSettings.ShelfCategories, name)
		}
	}
	settingsChanged := len(nextSettings.ShelfCategories) != len(store.settings.ShelfCategories)
	if settingsChanged {
		if store.settingsReadOnly || store.settings.Revision == math.MaxInt {
			return errLibraryStorage
		}
		nextSettings.Revision++
		if !nextSettings.valid() {
			return errLibraryStorage
		}
	}
	var undoMarks, undoSettings func() error
	var err error
	if marksChanged {
		undoMarks, err = migrationUndo(s.marksPath(entry.BookKey))
		if err != nil {
			return err
		}
	}
	if settingsChanged {
		undoSettings, err = migrationUndo(filepath.Join(store.root, "settings.json"))
		if err != nil {
			return err
		}
	}
	if marksChanged && writeJSONAtomic(s.marksPath(entry.BookKey), target.Marks) != nil {
		return errLibraryStorage
	}
	if settingsChanged {
		err = store.persistSettings(nextSettings)
	}
	if err == nil && shelfChanged {
		next := maps.Clone(store.shelf)
		next[entry.BookKey] = entry
		err = store.commitShelfLocked(next)
		if err != nil && undoSettings != nil && undoSettings() != nil {
			store.settingsReadOnly = true
		}
	}
	if err != nil {
		if undoMarks != nil && undoMarks() != nil {
			s.refreshUnreadAfterBackup(entry.BookKey)
			store.shelfView = nil
		}
		return errLibraryStorage
	}
	if settingsChanged {
		store.settings = nextSettings
	}
	if marksChanged {
		d := target.Detail
		for i, ch := range d.Chapters {
			d.Chapters[i].ReadState = cmp.Or(target.Marks.Entries[ch.ChapterKey].ReadState, "unread")
		}
		s.indexUnread(d, true)
		store.shelfView = nil
	}
	return nil
}
