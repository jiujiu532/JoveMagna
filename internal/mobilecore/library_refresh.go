package mobilecore

import (
	"cmp"
	"context"
	"crypto/rand"
	"encoding/json"
	"maps"
	"reflect"
	"slices"
	"strings"
	"sync"
	"time"
)

type libraryRefreshRequest struct {
	OperationID string   `json:"operationId"`
	BookKeys    []string `json:"bookKeys"`
	Smart       bool     `json:"smart,omitempty"`
	Force       bool     `json:"force,omitempty"`
}

type libraryRefreshReport struct {
	TaskID       string            `json:"taskId"`
	Done         bool              `json:"done"`
	Checked      int               `json:"checked"`
	Added        int               `json:"added"`
	Failures     map[string]string `json:"failures"`
	Skipped      map[string]string `json:"skipped,omitempty"`
	AutoEnqueued int               `json:"autoEnqueued,omitempty"`
}

type libraryRefresh struct {
	receipt libraryReceipt
	report  libraryRefreshReport
	groups  map[string][]*libraryTarget
}

type libraryTarget struct {
	key, sourceID, bookID string
	ctx                   context.Context
	cancel                context.CancelFunc
	next                  libraryEditions
	added                 int
	detail                MangaDetail
	newChapters           []ChapterSummary
	checkedAtMs           int64
}

func (l *libraryState) stop() {
	l.mu.Lock()
	l.closed = true
	for _, task := range l.tasks {
		for _, group := range task.groups {
			for _, target := range group {
				target.cancel()
			}
		}
	}
	l.mu.Unlock()
	l.worker.Wait()
}

func (l *libraryState) report(id string) (libraryRefreshReport, bool) {
	l.mu.Lock()
	defer l.mu.Unlock()
	for _, task := range l.tasks {
		if task.report.TaskID == id {
			out := task.report
			out.Failures = maps.Clone(out.Failures)
			out.Skipped = maps.Clone(out.Skipped)
			return out, true
		}
	}
	return libraryRefreshReport{}, false
}

func (s *Service) startLibraryRefresh(req libraryRefreshRequest) (string, error) {
	if strings.TrimSpace(req.OperationID) == "" || !validLibraryTargets(req.BookKeys) {
		return "", errLibraryInvalid
	}
	raw, _ := json.Marshal(struct {
		BookKeys []string `json:"bookKeys"`
		Smart    bool     `json:"smart,omitempty"`
		Force    bool     `json:"force,omitempty"`
	}{
		BookKeys: req.BookKeys,
		Smart:    req.Smart,
		Force:    req.Force,
	})
	receipt := libraryReceipt{req.OperationID, StableHash(string(raw))}
	var knownUnread map[string]int
	if req.Smart && !req.Force {
		knownUnread = s.knownUnreadForBooks(req.BookKeys)
	}
	l := &s.library
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.closed {
		return "", errLibraryConflict
	}
	for _, prior := range l.tasks {
		if prior.receipt.id == receipt.id {
			if prior.receipt != receipt {
				return "", errLibraryConflict
			}
			return prior.report.TaskID, nil
		}
	}
	// 保留最近的轮询结果，不挤掉尚未完成的任务。
	if len(l.tasks) >= 32 {
		if !l.tasks[0].report.Done {
			return "", errLibraryConflict
		}
		l.tasks = l.tasks[1:]
	}
	task := &libraryRefresh{
		receipt: receipt,
		report:  libraryRefreshReport{TaskID: rand.Text(), Failures: make(map[string]string)},
		groups:  make(map[string][]*libraryTarget),
	}
	if err := s.store.prepareRefresh(task, req, knownUnread); err != nil {
		return "", err
	}
	idle := len(l.tasks) == 0 || l.tasks[len(l.tasks)-1].report.Done
	l.tasks = append(l.tasks, task)
	if idle {
		l.worker.Go(func() { s.runLibraryRefresh(task) })
	}
	return task.report.TaskID, nil
}

// 从排队起监听失效。移出再入架、关停再开启也不能让旧任务恢复资格。
func (s *LocalStore) prepareRefresh(task *libraryRefresh, req libraryRefreshRequest, knownUnread map[string]int) error {
	s.settingsMu.RLock()
	defer s.settingsMu.RUnlock()
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.loadLibraryChecksLocked(); err != nil {
		return err
	}
	if s.checking == nil {
		s.checking = make(map[*libraryTarget]struct{})
	}
	nowMs := time.Now().UnixMilli()
	cooldownMs := int64(s.settings.SmartUpdateCooldownHours) * int64(time.Hour/time.Millisecond)
	for _, key := range req.BookKeys {
		entry := s.shelf[key]
		target := &libraryTarget{key: key, sourceID: entry.SourceID, bookID: entry.BookID}
		target.ctx, target.cancel = context.WithCancel(context.Background())
		if reason := s.refreshIneligibleLocked(target); reason != "" {
			task.report.Failures[key] = reason
			target.cancel()
			continue
		}
		if req.Smart && !req.Force {
			if s.settings.SmartUpdateSkipUnread && knownUnread[key] > 0 {
				if task.report.Skipped == nil {
					task.report.Skipped = make(map[string]string)
				}
				task.report.Skipped[key] = "尚有未读章节"
				target.cancel()
				continue
			}
			if cooldownMs > 0 {
				if lastMs := s.checks.LastCheckedAtMs[key]; lastMs > 0 && nowMs-lastMs < cooldownMs {
					if task.report.Skipped == nil {
						task.report.Skipped = make(map[string]string)
					}
					task.report.Skipped[key] = "冷却期内已检查"
					target.cancel()
					continue
				}
			}
		}
		s.checking[target] = struct{}{}
		task.groups[entry.SourceID] = append(task.groups[entry.SourceID], target)
	}
	return nil
}

func (s *LocalStore) refreshIneligibleLocked(t *libraryTarget) string {
	entry, ok := s.shelf[t.key]
	switch {
	case !ok || entry.SourceID != t.sourceID || entry.BookID != t.bookID:
		return "作品已移出书架"
	case !entry.Following:
		return "作品未开启追更"
	case s.settings.DisabledSources[t.sourceID]:
		return "来源已停用"
	case t.ctx.Err() != nil:
		return "检查已取消"
	}
	return ""
}

// 手动任务先进先出；同源串行，不同源最多三路。等待来源时不持有书架或轮询锁。
func (s *Service) runLibraryRefresh(task *libraryRefresh) {
	l := &s.library
	for task != nil {
		var wg sync.WaitGroup
		slots := make(chan struct{}, 3)
		for _, group := range task.groups {
			slots <- struct{}{}
			wg.Go(func() {
				defer func() { <-slots }()
				for _, target := range group {
					reason := s.checkLibraryBook(target)
					l.mu.Lock()
					if reason != "" {
						task.report.Failures[target.key] = reason
					} else {
						task.report.Checked++
					}
					l.mu.Unlock()
				}
			})
		}
		wg.Wait()
		l.mu.Lock()
		autoReqs := s.store.publishRefresh(task)
		l.mu.Unlock()

		autoEnqueued := 0
		for _, req := range autoReqs {
			tasks := s.downloader.Enqueue(req)
			autoEnqueued += len(tasks)
		}

		l.mu.Lock()
		task.report.AutoEnqueued = autoEnqueued
		task.groups = nil
		task.report.Done = true
		task = nil
		for _, next := range l.tasks {
			if !next.report.Done {
				task = next
				break
			}
		}
		l.mu.Unlock()
	}
}

func (s *Service) checkLibraryBook(t *libraryTarget) string {
	store := s.store
	store.settingsMu.RLock()
	store.mu.RLock()
	reason := store.refreshIneligibleLocked(t)
	previous := store.checks.Books[t.key]
	minAddedAtMs := store.checks.LastViewedAtMs
	store.mu.RUnlock()
	store.settingsMu.RUnlock()
	if reason != "" {
		return reason
	}
	ctx, cancel := context.WithTimeout(t.ctx, 30*time.Second)
	defer cancel()
	detail, err := s.GetDetail(ctx, t.sourceID, t.bookID)
	if err != nil || ctx.Err() != nil || detail.FromOffline {
		return "未能取得在线目录，请重试"
	}
	if detail.SourceID != t.sourceID || detail.BookID != t.bookID || detail.BookKey != t.key {
		return "目录与书架作品不符"
	}
	t.next, t.added, t.newChapters, err = previous.compareWithNewChapters(detail, minAddedAtMs)
	if err != nil {
		return "来源目录不完整，已保留上次检查结果"
	}
	t.detail = detail
	t.checkedAtMs = time.Now().UnixMilli()
	return ""
}

// 整批只写一次检查索引，不写书架、进度或详情；发布和失效检查处于同一临界区。
func (s *LocalStore) publishRefresh(task *libraryRefresh) []EnqueueDownloadRequest {
	s.settingsMu.RLock()
	defer s.settingsMu.RUnlock()
	s.mu.Lock()
	defer s.mu.Unlock()
	next := *s.checks
	next.Books = maps.Clone(s.checks.Books)
	next.LastCheckedAtMs = maps.Clone(s.checks.LastCheckedAtMs)
	if next.LastCheckedAtMs == nil {
		next.LastCheckedAtMs = make(map[string]int64)
	}
	var succeeded []*libraryTarget
	report := &task.report
	nowMs := time.Now().UnixMilli()
	for _, group := range task.groups {
		for _, t := range group {
			if reason := s.refreshIneligibleLocked(t); reason != "" {
				if report.Failures[t.key] == "" {
					report.Checked--
				}
				report.Failures[t.key] = reason
			}
			delete(s.checking, t)
			t.cancel()
			if report.Failures[t.key] != "" {
				continue
			}
			next.LastCheckedAtMs[t.key] = cmp.Or(t.checkedAtMs, nowMs)
			if next.LastViewedAtMs > 0 && t.added > 0 {
				liftedAtMs := max(nowMs, next.LastViewedAtMs+1)
				oldEditions := s.checks.Books[t.key]
				var clonedEditions libraryEditions
				for editionKey, edition := range t.next {
					if len(edition.Updates) == 0 {
						continue
					}
					oldUpdates := oldEditions[editionKey].Updates
					oldReported := make(map[string]bool, len(oldUpdates))
					for _, ou := range oldUpdates {
						oldReported[ou.ChapterKey] = true
					}
					var clonedUpdates []libraryUpdate
					for i := range edition.Updates {
						if !oldReported[edition.Updates[i].ChapterKey] && edition.Updates[i].AddedAtMs <= next.LastViewedAtMs {
							if clonedUpdates == nil {
								clonedUpdates = slices.Clone(edition.Updates)
							}
							clonedUpdates[i].AddedAtMs = liftedAtMs
						}
					}
					if clonedUpdates != nil {
						if clonedEditions == nil {
							clonedEditions = maps.Clone(t.next)
						}
						edition.Updates = clonedUpdates
						clonedEditions[editionKey] = edition
					}
				}
				if clonedEditions != nil {
					t.next = clonedEditions
				}
			}
			if !reflect.DeepEqual(next.Books[t.key], t.next) {
				next.Books[t.key] = t.next
			}
			succeeded = append(succeeded, t)
		}
	}
	if len(succeeded) == 0 {
		return nil
	}
	if err := writeJSONAtomic(s.libraryChecksPath(), &next); err != nil {
		for _, t := range succeeded {
			report.Failures[t.key] = errLibraryStorage.Error()
			report.Checked--
		}
		return nil
	}
	s.checks = &next
	var autoReqs []EnqueueDownloadRequest
	for _, t := range succeeded {
		report.Added += t.added
		if t.added > 0 {
			s.shelfView = nil
			entry := s.shelf[t.key]
			if (entry.AutoDownload || s.settings.AutoDownloadFollowing) && len(t.newChapters) > 0 {
				coverURL := t.detail.CoverURL
				if isCustomCoverURL(coverURL) {
					if !isCustomCoverURL(entry.CoverURL) {
						coverURL = entry.CoverURL
					} else {
						coverURL = ""
					}
				}
				autoReqs = append(autoReqs, EnqueueDownloadRequest{
					SourceID:    t.sourceID,
					BookID:      t.bookID,
					BookTitle:   cmp.Or(t.detail.Title, entry.Title),
					CoverURL:    coverURL,
					DefaultMode: cmp.Or(t.detail.DefaultMode, entry.DefaultMode),
					Chapters:    slices.Clone(t.newChapters),
				})
			}
		}
	}
	return autoReqs
}
