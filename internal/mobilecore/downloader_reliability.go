package mobilecore

import (
	"cmp"
	"context"
	"fmt"
	"image"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"
)

type persistedQueueItem struct {
	Task   DownloadTask           `json:"task"`
	Meta   EnqueueDownloadRequest `json:"meta"`
	ChSpec ChapterSummary         `json:"chSpec"`
}

type persistedDownloadQueue struct {
	SchemaVersion int                  `json:"schemaVersion"`
	Order         []string             `json:"order"`
	Items         []persistedQueueItem `json:"items"`
}

type stagingCandidate struct {
	SchemaVersion int                 `json:"schemaVersion"`
	BookKey       string              `json:"bookKey"`
	SourceID      string              `json:"sourceId"`
	BookID        string              `json:"bookId"`
	ChapterID     string              `json:"chapterId"`
	EditionKey    string              `json:"editionKey,omitempty"`
	ChapterKey    string              `json:"chapterKey,omitempty"`
	Revision      string              `json:"revision"`
	TotalPages    int                 `json:"totalPages"`
	Pages         []offlinePageRecord `json:"pages"`
}

type overviewChapterCheck struct {
	dir      string
	manifest offlineChapterManifest
	modTimes []int64
}

func (d *OfflineDownloader) queuePath() string {
	if d.root == "" {
		return ""
	}
	return filepath.Join(filepath.Dir(d.root), "download-queue.json")
}

// snapshotQueueLocked 在持有 d.mu 时拷贝队列内存快照并分配递增序号，不在锁内执行磁盘 I/O。
func (d *OfflineDownloader) snapshotQueueLocked() (uint64, persistedDownloadQueue) {
	d.queueSeq++
	snap := persistedDownloadQueue{
		SchemaVersion: 1,
		Order:         make([]string, 0, len(d.order)),
		Items:         make([]persistedQueueItem, 0, len(d.order)),
	}
	for _, id := range d.order {
		j := d.jobs[id]
		if j == nil {
			continue
		}
		meta := j.meta
		meta.Chapters = nil
		snap.Order = append(snap.Order, id)
		snap.Items = append(snap.Items, persistedQueueItem{
			Task:   j.task,
			Meta:   meta,
			ChSpec: j.chSpec,
		})
	}
	return d.queueSeq, snap
}

// writeQueueSnapshot 使用叶子锁串行落盘最新队列快照，旧序号自动让路，杜绝并发重命名冲突与锁反转。
func (d *OfflineDownloader) writeQueueSnapshot(seq uint64, snap persistedDownloadQueue) {
	path := d.queuePath()
	if path == "" || seq == 0 {
		return
	}
	d.persistMu.Lock()
	defer d.persistMu.Unlock()
	if seq <= d.persistedSeq {
		return
	}
	if writeJSONAtomic(path, snap) == nil {
		d.persistedSeq = seq
	}
}

// loadPersistedQueue 仅在服务冷启动时按需读取 download-queue.json，不扫描 downloads/ 目录，也不唤醒联网工作协程。
func (d *OfflineDownloader) loadPersistedQueue() {
	path := d.queuePath()
	if path == "" {
		return
	}
	var q persistedDownloadQueue
	err := readJSONFile(path, &q)
	if os.IsNotExist(err) || err != nil || q.SchemaVersion != 1 {
		return
	}

	byID := make(map[string]persistedQueueItem, len(q.Items))
	for _, item := range q.Items {
		id := item.Task.TaskID
		if id == "" || item.Task.BookKey == "" || item.Task.ChapterID == "" {
			continue
		}
		byID[id] = item
	}
	if len(byID) == 0 {
		return
	}

	orderedIDs := make([]string, 0, len(byID))
	seen := make(map[string]bool, len(byID))
	for _, id := range q.Order {
		if _, ok := byID[id]; ok && !seen[id] {
			orderedIDs = append(orderedIDs, id)
			seen[id] = true
		}
	}
	for _, item := range q.Items {
		id := item.Task.TaskID
		if _, ok := byID[id]; ok && !seen[id] {
			orderedIDs = append(orderedIDs, id)
			seen[id] = true
		}
	}

	if d.jobs == nil {
		d.jobs = make(map[string]*activeJob, len(orderedIDs))
	}
	mutated := false
	for _, id := range orderedIDs {
		item := byID[id]
		task := item.Task
		meta := item.Meta
		meta.Chapters = nil
		meta.SourceID = cmp.Or(meta.SourceID, task.SourceID)
		meta.BookID = cmp.Or(meta.BookID, task.BookID)
		meta.BookTitle = cmp.Or(meta.BookTitle, task.BookTitle)
		meta.CoverURL = cmp.Or(meta.CoverURL, task.CoverURL)
		if meta.DefaultMode == "" && meta.SourceID != "" {
			meta.DefaultMode = DefaultReadingModeForSource(meta.SourceID)
		}
		chSpec := item.ChSpec
		if chSpec.ID == "" {
			chSpec.ID = task.ChapterID
		}
		if chSpec.Title == "" {
			chSpec.Title = task.ChapterTitle
		}
		if chSpec.EditionKey == "" && task.EditionKey != "" {
			chSpec.EditionKey = task.EditionKey
		}
		if chSpec.ChapterKey == "" && task.ChapterKey != "" {
			chSpec.ChapterKey = task.ChapterKey
		}
		task.EditionKey = cmp.Or(task.EditionKey, chSpec.EditionKey)
		task.ChapterKey = cmp.Or(task.ChapterKey, chSpec.ChapterKey)

		paused := false
		switch task.Status {
		case "queued", "downloading":
			// 决策 1：退出前在途或排队任务冷开统一挂起保进度，严格 0 上游请求。
			task.Status = "paused"
			task.PendingResume = true
			paused = true
			mutated = true
		case "paused":
			paused = true
		case "failed":
			if task.PendingResume {
				task.PendingResume = false
				mutated = true
			}
		case "completed":
			if task.PendingResume {
				task.PendingResume = false
				mutated = true
			}
		case "cancelled":
			paused = true
			if task.PendingResume {
				task.PendingResume = false
				mutated = true
			}
		default:
			continue
		}

		if task.Status != "completed" && task.Status != "cancelled" {
			if d.reconcileTaskStagingProgress(&task, chSpec) {
				mutated = true
			}
		}

		d.order = append(d.order, id)
		d.jobs[id] = &activeJob{
			task:   task,
			meta:   meta,
			chSpec: chSpec,
			paused: paused,
		}
	}

	if mutated {
		seq, snap := d.snapshotQueueLocked()
		d.writeQueueSnapshot(seq, snap)
	}
}

// reconcileTaskStagingProgress 仅按需核对单个未完成任务的 .staging/candidate.json，修正已完成页数与字节数。
func (d *OfflineDownloader) reconcileTaskStagingProgress(task *DownloadTask, chSpec ChapterSummary) bool {
	candPath := d.stagingCandidatePath(task.BookKey, task.ChapterID)
	var cand stagingCandidate
	err := readJSONFile(candPath, &cand)
	if err != nil || cand.SchemaVersion != 1 || cand.BookKey != task.BookKey || cand.ChapterID != task.ChapterID ||
		cand.EditionKey != chSpec.EditionKey || cand.ChapterKey != chSpec.ChapterKey ||
		cand.TotalPages <= 0 || len(cand.Pages) != cand.TotalPages {
		if task.CompletedPages != 0 || task.BytesWritten != 0 {
			task.CompletedPages = 0
			task.BytesWritten = 0
			return true
		}
		return false
	}

	stagingDir := d.stagingDir(task.BookKey, task.ChapterID)
	completed := 0
	var written int64
	for i, rec := range cand.Pages {
		if validCandidatePageOnDisk(stagingDir, i, rec) {
			completed++
			written += rec.Bytes
		}
	}
	if task.TotalPages != cand.TotalPages || task.CompletedPages != completed || task.BytesWritten != written {
		task.TotalPages = cand.TotalPages
		task.CompletedPages = completed
		task.BytesWritten = written
		return true
	}
	return false
}

func validCandidatePageOnDisk(dir string, idx int, rec offlinePageRecord) bool {
	if rec.Index != idx || rec.ImageID == "" || rec.FileName == "" || rec.Bytes <= 0 ||
		!filepath.IsLocal(rec.FileName) || filepath.Base(rec.FileName) != rec.FileName ||
		rec.FileName == "manifest.json" || rec.FileName == "candidate.json" {
		return false
	}
	pagePath := filepath.Join(dir, rec.FileName)
	info, err := os.Lstat(pagePath)
	if err != nil || !info.Mode().IsRegular() || info.Size() != rec.Bytes {
		return false
	}
	w, h, ext, err := inspectImageFileHeader(pagePath)
	if err != nil || w != rec.Width || h != rec.Height {
		return false
	}
	return rec.FileName == fmt.Sprintf("%04d%s", idx+1, ext)
}

func inspectImageFileHeader(path string) (int, int, string, error) {
	f, err := os.Open(path)
	if err != nil {
		return 0, 0, "", err
	}
	defer f.Close()
	cfg, format, err := image.DecodeConfig(f)
	if err != nil || cfg.Width <= 0 || cfg.Height <= 0 {
		return 0, 0, "", fmt.Errorf("invalid image header")
	}
	ext := ".jpg"
	switch format {
	case "png":
		ext = ".png"
	case "webp":
		ext = ".webp"
	case "gif":
		ext = ".gif"
	}
	return cfg.Width, cfg.Height, ext, nil
}

// prepareStagingCandidate 在拉取在线清单后复用同修订 .staging 已落盘有效页，
// 并在同版本同修订重下或按页修复时从正式目录复制完好页到 .staging，仅把缺失/损坏页留给网络拉取。
func (d *OfflineDownloader) prepareStagingCandidate(
	ctx context.Context,
	job *activeJob,
	manifest ChapterManifest,
	stagingDir, candPath string,
) (stagingCandidate, []offlinePageRecord, []bool, int, int64, error) {
	bookKey := job.task.BookKey
	chapterID := job.task.ChapterID
	total := len(manifest.Pages)
	records := make([]offlinePageRecord, total)
	reused := make([]bool, total)

	var cand stagingCandidate
	err := readJSONFile(candPath, &cand)
	sameCand := err == nil &&
		cand.SchemaVersion == 1 &&
		cand.BookKey == bookKey &&
		cand.ChapterID == chapterID &&
		cand.EditionKey == job.chSpec.EditionKey &&
		cand.ChapterKey == job.chSpec.ChapterKey &&
		cand.Revision == manifest.Revision &&
		cand.TotalPages == total &&
		len(cand.Pages) == total

	if sameCand {
		for i, p := range manifest.Pages {
			if err := ctx.Err(); err != nil {
				return stagingCandidate{}, nil, nil, 0, 0, err
			}
			rec := cand.Pages[i]
			if rec.Index == i && rec.ImageID == p.ImageID && rec.FileName != "" && rec.Bytes > 0 &&
				filepath.IsLocal(rec.FileName) && filepath.Base(rec.FileName) == rec.FileName &&
				rec.FileName != "manifest.json" && rec.FileName != "candidate.json" {
				pagePath := filepath.Join(stagingDir, rec.FileName)
				if info, statErr := os.Lstat(pagePath); statErr == nil && info.Mode().IsRegular() && info.Size() == rec.Bytes {
					if data, readErr := os.ReadFile(pagePath); readErr == nil && int64(len(data)) == rec.Bytes {
						if w, h, ext, imgErr := inspectImage(data); imgErr == nil &&
							w == rec.Width && h == rec.Height && rec.FileName == fmt.Sprintf("%04d%s", i+1, ext) {
							records[i] = rec
							reused[i] = true
							continue
						}
					}
				}
			}
			if rec.FileName != "" && filepath.IsLocal(rec.FileName) && filepath.Base(rec.FileName) == rec.FileName &&
				rec.FileName != "candidate.json" {
				_ = os.Remove(filepath.Join(stagingDir, rec.FileName))
			}
			cand.Pages[i] = offlinePageRecord{}
		}
	} else {
		_ = os.RemoveAll(stagingDir)
		cand = stagingCandidate{
			SchemaVersion: 1,
			BookKey:       bookKey,
			SourceID:      job.task.SourceID,
			BookID:        job.task.BookID,
			ChapterID:     chapterID,
			EditionKey:    job.chSpec.EditionKey,
			ChapterKey:    job.chSpec.ChapterKey,
			Revision:      manifest.Revision,
			TotalPages:    total,
			Pages:         make([]offlinePageRecord, total),
		}
	}

	if err := os.MkdirAll(stagingDir, 0o755); err != nil {
		return stagingCandidate{}, nil, nil, 0, 0, err
	}

	// 若正式目录存在同身份且同 Revision 的旧副本（含按页修复或同版重下），复制完好旧页到 .staging 复用。
	if oldManifest, exists, readErr := d.readOfflineChapter(bookKey, chapterID); readErr == nil && exists &&
		oldManifest.Revision == manifest.Revision && len(oldManifest.Pages) == total && d.matchesJobEdition(job, oldManifest) {
		destDir := d.chapterDir(bookKey, chapterID)
		for i, p := range manifest.Pages {
			if reused[i] {
				continue
			}
			if err := ctx.Err(); err != nil {
				return stagingCandidate{}, nil, nil, 0, 0, err
			}
			oldRec := oldManifest.Pages[i]
			if oldRec.Index != i || oldRec.ImageID != p.ImageID || oldRec.FileName == "" ||
				!filepath.IsLocal(oldRec.FileName) || filepath.Base(oldRec.FileName) != oldRec.FileName ||
				oldRec.FileName == "manifest.json" || oldRec.FileName == "candidate.json" {
				continue
			}
			oldPath := filepath.Join(destDir, oldRec.FileName)
			info, statErr := os.Lstat(oldPath)
			if statErr != nil || !info.Mode().IsRegular() || info.Size() == 0 || (oldRec.Bytes > 0 && info.Size() != oldRec.Bytes) {
				continue
			}
			data, readErr := os.ReadFile(oldPath)
			if readErr != nil || int64(len(data)) != info.Size() {
				continue
			}
			w, h, ext, imgErr := inspectImage(data)
			if imgErr != nil || (oldRec.Width > 0 && w != oldRec.Width) || (oldRec.Height > 0 && h != oldRec.Height) {
				continue
			}
			fileName := fmt.Sprintf("%04d%s", i+1, ext)
			if err := writeBytesAtomic(filepath.Join(stagingDir, fileName), data); err != nil {
				return stagingCandidate{}, nil, nil, 0, 0, err
			}
			rec := offlinePageRecord{
				ImageID:  p.ImageID,
				Index:    i,
				FileName: fileName,
				Width:    w,
				Height:   h,
				Bytes:    int64(len(data)),
			}
			records[i] = rec
			cand.Pages[i] = rec
			reused[i] = true
		}
	}

	if err := ctx.Err(); err != nil {
		return stagingCandidate{}, nil, nil, 0, 0, err
	}
	if err := writeJSONAtomic(candPath, cand); err != nil {
		return stagingCandidate{}, nil, nil, 0, 0, err
	}

	completed := 0
	var bytesWritten int64
	for i, ok := range reused {
		if ok {
			completed++
			bytesWritten += records[i].Bytes
		}
	}
	return cand, records, reused, completed, bytesWritten, nil
}

func (d *OfflineDownloader) matchesJobEdition(job *activeJob, m offlineChapterManifest) bool {
	ch := job.chSpec
	if ch.ID == "" {
		ch.ID, ch.Title = job.task.ChapterID, job.task.ChapterTitle
	}
	off := m.chapterIdentity()
	if ch.ChapterKey == "" && m.ChapterKey == "" && m.EditionKey == "" {
		bindChapter(job.task.BookKey, "legacy", &ch)
	}
	return sameOfflineEdition(ch, off)
}

func (d *OfflineDownloader) removeStagingIfIdle(bookKey, chapterID string) {
	if d.root == "" || bookKey == "" || chapterID == "" {
		return
	}
	d.indexMu.Lock()
	defer d.indexMu.Unlock()
	d.mu.Lock()
	defer d.mu.Unlock()
	for _, j := range d.jobs {
		if j != nil && j.task.BookKey == bookKey && j.task.ChapterID == chapterID &&
			(j.task.Status == "queued" || j.task.Status == "downloading" || j.task.Status == "paused") {
			return
		}
	}
	_ = os.RemoveAll(d.stagingDir(bookKey, chapterID))
}

func (d *OfflineDownloader) cleanupCancelledStaging(job *activeJob, stagingDir string) {
	if d.root == "" || stagingDir == "" {
		return
	}
	d.mu.Lock()
	cancelled := job.task.Status == "cancelled"
	bookKey := job.task.BookKey
	chapterID := job.task.ChapterID
	d.mu.Unlock()
	if cancelled {
		d.removeStagingIfIdle(bookKey, chapterID)
	}
}

func (d *OfflineDownloader) evictTokenCache(token string) {
	if d.svc == nil || token == "" {
		return
	}
	d.svc.tokenMu.RLock()
	target, ok := d.svc.imageTokens[token]
	d.svc.tokenMu.RUnlock()
	if !ok || target.cacheKey == "" {
		return
	}
	d.svc.memCacheMu.Lock()
	if old, exists := d.svc.memCache[target.cacheKey]; exists {
		d.svc.memCacheBytes -= cap(old.data)
		delete(d.svc.memCache, target.cacheKey)
		if i := slices.Index(d.svc.memCacheKeys, target.cacheKey); i >= 0 {
			d.svc.memCacheKeys = slices.Delete(d.svc.memCacheKeys, i, i+1)
		}
	}
	d.svc.memCacheMu.Unlock()
	if d.svc.store != nil && d.svc.store.root != "" {
		_ = os.Remove(filepath.Join(d.svc.store.root, "cache", StableHash(target.cacheKey)+".bin"))
	}
}

// cleanupOldChapterDirsLocked 在持有 indexMu 时清扫异常中断残留的 .old-* 目录。
func (d *OfflineDownloader) cleanupOldChapterDirsLocked() {
	if d.root == "" {
		return
	}
	bookDirs, err := os.ReadDir(d.root)
	if err != nil {
		return
	}
	for _, bd := range bookDirs {
		if !bd.IsDir() {
			continue
		}
		bookPath := filepath.Join(d.root, bd.Name())
		if strings.Contains(bd.Name(), ".old-") {
			_ = os.RemoveAll(bookPath)
			continue
		}
		chDirs, err := os.ReadDir(bookPath)
		if err != nil {
			continue
		}
		for _, cd := range chDirs {
			if strings.Contains(cd.Name(), ".old-") {
				_ = os.RemoveAll(filepath.Join(bookPath, cd.Name()))
			}
		}
	}
}

func inspectOfflineChapterHealth(chPath string, m *offlineChapterManifest) (bool, []int64) {
	if m.BookKey == "" || m.ChapterID == "" || StableHash(m.ChapterID) != filepath.Base(chPath) {
		return false, nil
	}
	return inspectOfflineDirPages(chPath, m)
}

func inspectStagingChapterHealth(stagingDir string, m *offlineChapterManifest) bool {
	if m.BookKey == "" || m.ChapterID == "" || StableHash(m.ChapterID)+".staging" != filepath.Base(stagingDir) {
		return false
	}
	ok, _ := inspectOfflineDirPages(stagingDir, m)
	return ok
}

func inspectOfflineDirPages(chPath string, m *offlineChapterManifest) (bool, []int64) {
	if !offlinePagesPresent(chPath, m.Pages) {
		return false, nil
	}
	modTimes := make([]int64, len(m.Pages))
	for i, p := range m.Pages {
		pagePath := filepath.Join(chPath, p.FileName)
		info, err := os.Lstat(pagePath)
		if err != nil || !info.Mode().IsRegular() || info.Size() == 0 || (p.Bytes > 0 && info.Size() != p.Bytes) {
			return false, nil
		}
		w, h, _, err := inspectImageFileHeader(pagePath)
		if err != nil || (p.Width > 0 && w != p.Width) || (p.Height > 0 && h != p.Height) {
			return false, nil
		}
		modTimes[i] = info.ModTime().UnixNano()
	}
	return true, modTimes
}

// refreshCachedOverviewHealthLocked 在命中 offlineRevision 总览缓存时不重扫目录与 JSON，
// 仅按缓存清单对页文件做轻量 Lstat（仅时间戳变化时复验图像头），兼顾零目录重扫与外部坏页即时检出。
func (d *OfflineDownloader) refreshCachedOverviewHealthLocked() {
	for bi := range d.overviewBooks {
		book := &d.overviewBooks[bi]
		for ci := range book.Chapters {
			ch := &book.Chapters[ci]
			key := book.BookKey + "\x00" + ch.ID
			chk, ok := d.overviewChecks[key]
			if !ok {
				ch.Damaged = true
				continue
			}
			ch.Damaged = !verifyCachedChapterHealth(&chk)
			d.overviewChecks[key] = chk
		}
	}
}

func verifyCachedChapterHealth(chk *overviewChapterCheck) bool {
	m := &chk.manifest
	if m.BookKey == "" || m.ChapterID == "" || StableHash(m.ChapterID) != filepath.Base(chk.dir) || len(m.Pages) == 0 {
		return false
	}
	if len(chk.modTimes) != len(m.Pages) {
		healthy, modTimes := inspectOfflineChapterHealth(chk.dir, m)
		chk.modTimes = modTimes
		return healthy
	}
	for i, p := range m.Pages {
		if p.Index != i || p.ImageID == "" || !filepath.IsLocal(p.FileName) ||
			filepath.Base(p.FileName) != p.FileName || p.FileName == "manifest.json" {
			return false
		}
		pagePath := filepath.Join(chk.dir, p.FileName)
		info, err := os.Lstat(pagePath)
		if err != nil || !info.Mode().IsRegular() || info.Size() == 0 || (p.Bytes > 0 && info.Size() != p.Bytes) {
			return false
		}
		if mod := info.ModTime().UnixNano(); mod != chk.modTimes[i] {
			w, h, _, err := inspectImageFileHeader(pagePath)
			if err != nil || (p.Width > 0 && w != p.Width) || (p.Height > 0 && h != p.Height) {
				return false
			}
			chk.modTimes[i] = mod
		}
	}
	return true
}

func cloneOfflineBooks(src []OfflineBookSummary) []OfflineBookSummary {
	out := make([]OfflineBookSummary, len(src))
	for i := range src {
		out[i] = src[i]
		out[i].Chapters = slices.Clone(src[i].Chapters)
	}
	return out
}

func (d *OfflineDownloader) ResumePending() int {
	if d.svc != nil {
		d.svc.store.settingsMu.RLock()
	}
	d.mu.Lock()
	if d.closed {
		d.mu.Unlock()
		if d.svc != nil {
			d.svc.store.settingsMu.RUnlock()
		}
		return 0
	}
	now := time.Now().UnixMilli()
	resumed := 0
	for _, id := range d.order {
		j := d.jobs[id]
		if j == nil || j.task.Status != "paused" || !j.task.PendingResume {
			continue
		}
		if d.svc != nil && d.svc.store.settings.DisabledSources[j.task.SourceID] {
			continue
		}
		j.paused = false
		j.task.Status = "queued"
		j.task.PendingResume = false
		j.task.Error = ""
		j.task.UpdatedAtMs = now
		resumed++
	}
	var seq uint64
	var snap persistedDownloadQueue
	if resumed > 0 {
		d.notifySummaryLocked()
		seq, snap = d.snapshotQueueLocked()
	}
	d.mu.Unlock()
	if d.svc != nil {
		d.svc.store.settingsMu.RUnlock()
	}
	if resumed > 0 {
		d.writeQueueSnapshot(seq, snap)
		d.poke()
	}
	return resumed
}

func (d *OfflineDownloader) ResumeAll() int {
	if d.svc != nil {
		d.svc.store.settingsMu.RLock()
	}
	d.mu.Lock()
	if d.closed {
		d.mu.Unlock()
		if d.svc != nil {
			d.svc.store.settingsMu.RUnlock()
		}
		return 0
	}
	now := time.Now().UnixMilli()
	resumed := 0
	for _, id := range d.order {
		j := d.jobs[id]
		if j == nil || j.task.Status != "paused" {
			continue
		}
		if d.svc != nil && d.svc.store.settings.DisabledSources[j.task.SourceID] {
			continue
		}
		j.paused = false
		j.task.Status = "queued"
		j.task.PendingResume = false
		j.task.Error = ""
		j.task.UpdatedAtMs = now
		resumed++
	}
	var seq uint64
	var snap persistedDownloadQueue
	if resumed > 0 {
		d.notifySummaryLocked()
		seq, snap = d.snapshotQueueLocked()
	}
	d.mu.Unlock()
	if d.svc != nil {
		d.svc.store.settingsMu.RUnlock()
	}
	if resumed > 0 {
		d.writeQueueSnapshot(seq, snap)
		d.poke()
	}
	return resumed
}

func (d *OfflineDownloader) PauseAll() int {
	d.mu.Lock()
	now := time.Now().UnixMilli()
	pausedCount := 0
	for _, id := range d.order {
		j := d.jobs[id]
		if j == nil || (j.task.Status != "queued" && j.task.Status != "downloading") {
			continue
		}
		j.paused = true
		j.requeueOnGate = false
		if j.cancel != nil {
			j.cancel()
			j.cancel = nil
		}
		j.task.Status = "paused"
		j.task.PendingResume = false
		j.task.UpdatedAtMs = now
		pausedCount++
	}
	var seq uint64
	var snap persistedDownloadQueue
	if pausedCount > 0 {
		d.resetCellularOnceIfIdleLocked()
		d.notifySummaryLocked()
		seq, snap = d.snapshotQueueLocked()
	}
	d.mu.Unlock()
	if pausedCount > 0 {
		d.writeQueueSnapshot(seq, snap)
	}
	return pausedCount
}

func (d *OfflineDownloader) RetryFailed() int {
	if d.svc != nil {
		d.svc.store.settingsMu.RLock()
	}
	d.mu.Lock()
	if d.closed {
		d.mu.Unlock()
		if d.svc != nil {
			d.svc.store.settingsMu.RUnlock()
		}
		return 0
	}
	now := time.Now().UnixMilli()
	retried := 0
	for _, id := range d.order {
		j := d.jobs[id]
		if j == nil || j.task.Status != "failed" {
			continue
		}
		if d.svc != nil && d.svc.store.settings.DisabledSources[j.task.SourceID] {
			continue
		}
		j.paused = false
		j.task.Status = "queued"
		j.task.PendingResume = false
		j.task.Error = ""
		j.task.UpdatedAtMs = now
		retried++
	}
	var seq uint64
	var snap persistedDownloadQueue
	if retried > 0 {
		d.notifySummaryLocked()
		seq, snap = d.snapshotQueueLocked()
	}
	d.mu.Unlock()
	if d.svc != nil {
		d.svc.store.settingsMu.RUnlock()
	}
	if retried > 0 {
		d.writeQueueSnapshot(seq, snap)
		d.poke()
	}
	return retried
}

func (d *OfflineDownloader) ClearFinished() int {
	d.mu.Lock()
	removed := 0
	nextOrder := make([]string, 0, len(d.order))
	var cancelledTargets [][2]string
	for _, id := range d.order {
		j := d.jobs[id]
		if j == nil {
			continue
		}
		if j.task.Status == "completed" || j.task.Status == "cancelled" {
			if j.task.Status == "cancelled" && d.root != "" && j.task.BookKey != "" && j.task.ChapterID != "" {
				cancelledTargets = append(cancelledTargets, [2]string{j.task.BookKey, j.task.ChapterID})
			}
			delete(d.jobs, id)
			removed++
			continue
		}
		nextOrder = append(nextOrder, id)
	}
	d.order = nextOrder
	var seq uint64
	var snap persistedDownloadQueue
	if removed > 0 {
		d.notifySummaryLocked()
		seq, snap = d.snapshotQueueLocked()
	}
	d.mu.Unlock()
	if removed > 0 {
		d.writeQueueSnapshot(seq, snap)
	}
	for _, pair := range cancelledTargets {
		d.removeStagingIfIdle(pair[0], pair[1])
	}
	return removed
}

func (d *OfflineDownloader) resolveRepairTarget(source, id string, m offlineChapterManifest, ch *ChapterSummary) error {
	if d.svc == nil {
		return nil
	}
	if !validCatalogBook(source, id) {
		return errLibraryInvalid
	}
	detail, cached, err := d.svc.loadDirectory(source, id)
	if err != nil {
		return err
	}
	if !cached {
		return nil
	}
	var current *ChapterSummary
	for i := range detail.Chapters {
		c := &detail.Chapters[i]
		if !c.Missing && c.ID == ch.ID {
			current = c
			break
		}
	}
	if current == nil || !sameOfflineEdition(*current, m.chapterIdentity()) {
		return errLibraryConflict
	}
	if m.EditionKey != "" || m.ChapterKey != "" {
		*ch = *current
	}
	return nil
}

func (d *OfflineDownloader) checkRepairJobTarget(job *activeJob, ch ChapterSummary) error {
	m, exists, err := d.readOfflineChapter(job.task.BookKey, ch.ID)
	if err != nil {
		return err
	}
	if !exists {
		return errLibraryConflict
	}
	if err := d.checkDownloadCopy(job.task.BookKey, ch); err != nil {
		return err
	}
	resolved := ch
	if err := d.resolveRepairTarget(job.task.SourceID, job.task.BookID, m, &resolved); err != nil {
		return err
	}
	if !sameDownloadTarget(ch, resolved) {
		return errLibraryConflict
	}
	return nil
}

func (d *OfflineDownloader) RepairChapter(bookKey, chapterID string) error {
	bookKey, chapterID = strings.TrimSpace(bookKey), strings.TrimSpace(chapterID)
	if bookKey == "" || chapterID == "" || d.root == "" {
		return errLibraryInvalid
	}
	m, exists, err := d.readOfflineChapter(bookKey, chapterID)
	if err != nil {
		return err
	}
	if !exists {
		return errLibraryInvalid
	}

	chSpec := ChapterSummary{
		ID:         m.ChapterID,
		Index:      m.ChapterIndex,
		Title:      m.ChapterTitle,
		EditionKey: m.EditionKey,
		ChapterKey: m.ChapterKey,
	}
	if err := d.resolveRepairTarget(m.SourceID, m.BookID, m, &chSpec); err != nil {
		return err
	}

	if d.svc != nil {
		d.svc.store.settingsMu.RLock()
		if d.svc.store.settings.DisabledSources[m.SourceID] {
			d.svc.store.settingsMu.RUnlock()
			return errLibraryInvalid
		}
	}

	meta := EnqueueDownloadRequest{
		SourceID:    m.SourceID,
		BookID:      m.BookID,
		BookTitle:   m.BookTitle,
		CoverURL:    m.CoverURL,
		DefaultMode: cmp.Or(m.DefaultMode, DefaultReadingModeForSource(m.SourceID)),
	}
	taskID := StableHash(bookKey + "::" + chapterID)
	now := time.Now().UnixMilli()

	d.mu.Lock()
	if d.jobs == nil {
		d.jobs = make(map[string]*activeJob)
	}
	if d.closed {
		d.mu.Unlock()
		if d.svc != nil {
			d.svc.store.settingsMu.RUnlock()
		}
		return errLibraryConflict
	}
	if err := d.checkDownloadCopy(bookKey, chSpec); err != nil {
		d.mu.Unlock()
		if d.svc != nil {
			d.svc.store.settingsMu.RUnlock()
		}
		return err
	}
	if existing, ok := d.jobs[taskID]; ok {
		if (existing.task.BookKey != bookKey || !sameDownloadTarget(existing.chSpec, chSpec)) &&
			(existing.task.Status == "queued" || existing.task.Status == "downloading" || existing.task.Status == "paused") {
			d.mu.Unlock()
			if d.svc != nil {
				d.svc.store.settingsMu.RUnlock()
			}
			return errLibraryConflict
		}
		if existing.task.Status == "queued" || existing.task.Status == "downloading" {
			existing.task.RepairOnly = true
			d.mu.Unlock()
			if d.svc != nil {
				d.svc.store.settingsMu.RUnlock()
			}
			return nil
		}
	}

	task := DownloadTask{
		TaskID:       taskID,
		BookKey:      bookKey,
		SourceID:     meta.SourceID,
		BookID:       meta.BookID,
		BookTitle:    meta.BookTitle,
		CoverURL:     meta.CoverURL,
		ChapterID:    chSpec.ID,
		ChapterTitle: chSpec.Title,
		EditionKey:   chSpec.EditionKey,
		ChapterKey:   chSpec.ChapterKey,
		Status:       "queued",
		TotalPages:   len(m.Pages),
		RepairOnly:   true,
		UpdatedAtMs:  now,
	}
	if _, exists := d.jobs[taskID]; !exists {
		d.order = append(d.order, taskID)
	}
	d.jobs[taskID] = &activeJob{
		task:   task,
		meta:   meta,
		chSpec: chSpec,
	}
	d.notifySummaryLocked()
	seq, snap := d.snapshotQueueLocked()
	d.mu.Unlock()
	if d.svc != nil {
		d.svc.store.settingsMu.RUnlock()
	}
	d.writeQueueSnapshot(seq, snap)
	d.poke()
	return nil
}

func (d *OfflineDownloader) ReverifyOfflineIndex() {
	d.indexMu.Lock()
	d.offlineIndex = nil
	d.overviewValid = false
	d.overviewBooks = nil
	d.overviewBytes = 0
	d.overviewChecks = nil
	d.mu.Lock()
	d.offlineRevision++
	d.notifySummaryLocked()
	d.mu.Unlock()
	d.indexMu.Unlock()
}
