package mobilecore

import (
	"cmp"
	"errors"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"
)

// 与详情缓存分离。按书、版本直接索引，只保留检查所需的章键和新增事件。
// 已发布的索引不可变；一次手动检查的成功项一起换入，失败项沿用原记录。
type libraryCheckIndex struct {
	SchemaVersion   int                        `json:"schemaVersion"`
	LastViewedAtMs  int64                      `json:"lastViewedAtMs,omitempty"`
	LastCheckedAtMs map[string]int64           `json:"lastCheckedAtMs,omitempty"`
	Books           map[string]libraryEditions `json:"books"`
}

type libraryEditions map[string]libraryEdition

type libraryEdition struct {
	Keys    []string        `json:"keys"`
	Updates []libraryUpdate `json:"updates,omitempty"`
}

type libraryUpdate struct {
	BookKey    string `json:"bookKey"`
	ChapterKey string `json:"chapterKey"`
	ChapterID  string `json:"chapterId"`
	Title      string `json:"title"`
	AddedAtMs  int64  `json:"addedAtMs"`
	EditionKey string `json:"editionKey,omitempty"`
	ReadState  string `json:"readState,omitempty"`
	Downloaded bool   `json:"downloaded,omitempty"`
	Unviewed   bool   `json:"unviewed,omitempty"`
}

func (s *LocalStore) libraryChecksPath() string {
	return filepath.Join(s.root, "library-checks.json")
}

func (s *LocalStore) loadLibraryChecksLocked() error {
	if s.shelfReadOnly {
		return errLibraryStorage
	}
	if s.checks != nil {
		return nil
	}
	var index libraryCheckIndex
	err := readJSONFile(s.libraryChecksPath(), &index)
	if errors.Is(err, os.ErrNotExist) {
		index = libraryCheckIndex{SchemaVersion: 1, Books: make(map[string]libraryEditions)}
	} else if err != nil || index.SchemaVersion != 1 || index.Books == nil || index.LastViewedAtMs < 0 {
		return errLibraryStorage
	}
	for k, ts := range index.LastCheckedAtMs {
		if strings.TrimSpace(k) == "" || ts < 0 {
			return errLibraryStorage
		}
	}
	for key, editions := range index.Books {
		if key == "" || len(editions) == 0 {
			return errLibraryStorage
		}
		for edition, record := range editions {
			if edition == "" || len(record.Keys) == 0 {
				return errLibraryStorage
			}
			for i, k := range record.Keys {
				if k == "" || (i > 0 && k <= record.Keys[i-1]) {
					return errLibraryStorage
				}
			}
			for _, u := range record.Updates {
				if u.BookKey != key || u.ChapterKey == "" || u.ChapterID == "" || u.Title == "" || u.AddedAtMs <= 0 {
					return errLibraryStorage
				}
			}
		}
	}
	s.checks = &index
	return nil
}

func (s *LocalStore) libraryUpdates() ([]libraryUpdate, error) {
	items, _, err := s.libraryUpdatesRaw()
	return items, err
}

func (s *LocalStore) libraryUpdatesRaw() ([]libraryUpdate, int64, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.loadLibraryChecksLocked(); err != nil {
		return nil, 0, err
	}
	items := make([]libraryUpdate, 0)
	for key := range s.shelf {
		for editionKey, edition := range s.checks.Books[key] {
			for _, u := range edition.Updates {
				u.EditionKey = cmp.Or(u.EditionKey, editionKey)
				items = append(items, u)
			}
		}
	}
	slices.SortFunc(items, func(a, b libraryUpdate) int {
		return cmp.Or(cmp.Compare(b.AddedAtMs, a.AddedAtMs), cmp.Compare(a.BookKey, b.BookKey), cmp.Compare(a.ChapterKey, b.ChapterKey))
	})
	return items, s.checks.LastViewedAtMs, nil
}

// ackLibraryUpdates 单调推进已查看更新水位线并失效书架摘要缓存，绝不修改任何章节读标。
func (s *LocalStore) ackLibraryUpdates(seenThroughMs int64) (int64, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.loadLibraryChecksLocked(); err != nil {
		return 0, err
	}
	target := seenThroughMs
	if target <= 0 {
		var maxAdded int64
		for key := range s.shelf {
			for _, edition := range s.checks.Books[key] {
				for _, u := range edition.Updates {
					if u.AddedAtMs > maxAdded {
						maxAdded = u.AddedAtMs
					}
				}
			}
		}
		if maxAdded > 0 {
			target = maxAdded
		} else {
			target = time.Now().UnixMilli()
		}
	}
	nextVal := max(s.checks.LastViewedAtMs, target)
	next := *s.checks
	next.Books = maps.Clone(s.checks.Books)
	if len(s.checks.LastCheckedAtMs) > 0 {
		next.LastCheckedAtMs = maps.Clone(s.checks.LastCheckedAtMs)
	}
	next.LastViewedAtMs = nextVal
	if err := writeJSONAtomic(s.libraryChecksPath(), &next); err != nil {
		return 0, errLibraryStorage
	}
	s.checks = &next
	s.shelfView = nil
	return nextVal, nil
}

// 仅比较本次在线完整目录。同一键重现不重复报；没有出现的版本保留旧基线。
func (previous libraryEditions) compare(detail MangaDetail) (libraryEditions, int, error) {
	next, added, _, err := previous.compareWithNewChapters(detail, 0)
	return next, added, err
}

func (previous libraryEditions) compareWithNewChapters(detail MangaDetail, minAddedAtMs int64) (libraryEditions, int, []ChapterSummary, error) {
	if detail.FromOffline || detail.Warning != "" || detail.CatalogRevision == "" {
		return nil, 0, nil, errLibraryInvalid
	}
	groups := make(map[string][]ChapterSummary)
	for _, ch := range detail.Chapters {
		if ch.Missing {
			continue
		}
		if strings.TrimSpace(ch.EditionKey) == "" || strings.TrimSpace(ch.ChapterKey) == "" ||
			strings.TrimSpace(ch.ID) == "" || strings.TrimSpace(ch.Title) == "" {
			return nil, 0, nil, errLibraryInvalid
		}
		groups[ch.EditionKey] = append(groups[ch.EditionKey], ch)
	}
	if len(groups) == 0 {
		return nil, 0, nil, errLibraryInvalid
	}
	next := make(libraryEditions, len(groups))
	maps.Copy(next, previous)
	added, now := 0, max(time.Now().UnixMilli(), minAddedAtMs+1)
	var newChapters []ChapterSummary
	for edition, chapters := range groups {
		old, known := previous[edition]
		record := libraryEdition{Keys: old.Keys, Updates: slices.Clone(old.Updates)}
		// 键存在表示历史已见；值为 true 表示本次在线目录已出现，不能重复。
		seen := make(map[string]bool, max(len(old.Keys), len(chapters)))
		for _, key := range old.Keys {
			seen[key] = false
		}
		reported := make(map[string]int, len(old.Updates))
		for i, update := range old.Updates {
			reported[update.ChapterKey] = i
			seen[update.ChapterKey] = false // 旧索引的 Keys 可能只含上次在线目录，已报章仍算已见。
		}
		for _, ch := range chapters {
			duplicate, exists := seen[ch.ChapterKey]
			if duplicate {
				return nil, 0, nil, errLibraryInvalid
			}
			seen[ch.ChapterKey] = true
			if !known {
				continue // 该版本首次成功检查只建立基线。
			}
			if i, ok := reported[ch.ChapterKey]; ok {
				// 已确认同一章的换链更新入口，但不改变原事件时间。
				record.Updates[i].ChapterID, record.Updates[i].Title = ch.ID, ch.Title
			} else if !exists {
				record.Updates = append(record.Updates, libraryUpdate{
					BookKey: detail.BookKey, ChapterKey: ch.ChapterKey, ChapterID: ch.ID, Title: ch.Title, AddedAtMs: now,
				})
				newChapters = append(newChapters, ch)
				added++
			}
		}
		// 只增不减；没有新键时直接复用不可变的有序切片。
		if len(seen) != len(old.Keys) {
			record.Keys = slices.Sorted(maps.Keys(seen))
		}
		next[edition] = record
	}
	return next, added, newChapters, nil
}
