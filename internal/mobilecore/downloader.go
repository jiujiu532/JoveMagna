package mobilecore

import (
	"bytes"
	"cmp"
	"context"
	"crypto/rand"
	"fmt"
	"image"
	_ "image/gif"
	_ "image/jpeg"
	_ "image/png"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strings"
	"sync"
	"time"

	_ "golang.org/x/image/webp"
)

type offlinePageRecord struct {
	ImageID  string `json:"imageId"`
	Index    int    `json:"index"`
	FileName string `json:"fileName"`
	Width    int    `json:"width"`
	Height   int    `json:"height"`
	Bytes    int64  `json:"bytes"`
}

type offlineChapterManifest struct {
	SchemaVersion int                 `json:"schemaVersion"`
	BookKey       string              `json:"bookKey"`
	SourceID      string              `json:"sourceId"`
	BookID        string              `json:"bookId"`
	BookTitle     string              `json:"bookTitle"`
	CoverURL      string              `json:"coverUrl"`
	DefaultMode   string              `json:"defaultMode"`
	ChapterID     string              `json:"chapterId"`
	ChapterTitle  string              `json:"chapterTitle"`
	ChapterIndex  int                 `json:"chapterIndex"`
	EditionKey    string              `json:"editionKey,omitempty"`
	ChapterKey    string              `json:"chapterKey,omitempty"`
	Revision      string              `json:"revision"`
	CompletedAtMs int64               `json:"completedAtMs"`
	Pages         []offlinePageRecord `json:"pages"`
}

type EnqueueDownloadRequest struct {
	SourceID    string           `json:"sourceId"`
	BookID      string           `json:"bookId"`
	BookTitle   string           `json:"bookTitle"`
	CoverURL    string           `json:"coverUrl"`
	DefaultMode string           `json:"defaultMode"`
	Chapters    []ChapterSummary `json:"chapters"`
}

type activeJob struct {
	task          DownloadTask
	meta          EnqueueDownloadRequest
	chSpec        ChapterSummary
	cancel        context.CancelFunc
	paused        bool
	requeueOnGate bool
}

// OfflineDownloader 负责并发下载章节到应用私有目录，逐图校验图像头与像素宽高，
// 写入隔离候选目录（.staging）并在全部页校验通过后原子切换发布，确保离线章节完整无残页。
type OfflineDownloader struct {
	svc  *Service
	root string

	mu         sync.Mutex
	jobs       map[string]*activeJob
	order      []string
	signal     chan struct{}
	closed     bool
	ctx        context.Context
	cancel     context.CancelFunc
	workerDone chan struct{}
	queueSeq   uint64

	// 队列落盘叶子锁：在释放 mu 后串行执行原子写盘，按序号跳过过期快照。
	persistMu    sync.Mutex
	persistedSeq uint64

	// 与任务共用 mu，保证游标、任务和离线修订来自同一时刻。
	epoch             string
	cursor            uint64
	offlineRevision   uint64
	changed           chan struct{}
	wifiInitialized   bool
	unmeteredWifi     bool
	allowCellularOnce bool

	// 首次索引、总览缓存、清单发布与删除串行；需要同时持锁时先取 indexMu，再取 mu。
	indexMu        sync.Mutex
	offlineIndex   map[string]map[string]struct{}
	overviewValid  bool
	overviewRev    uint64
	overviewBooks  []OfflineBookSummary
	overviewBytes  int64
	overviewChecks map[string]overviewChapterCheck
}

func NewOfflineDownloader(svc *Service, dataRoot string) *OfflineDownloader {
	ctx, cancel := context.WithCancel(context.Background())
	d := &OfflineDownloader{
		svc:             svc,
		root:            filepath.Join(dataRoot, "downloads"),
		jobs:            map[string]*activeJob{},
		signal:          make(chan struct{}, 1),
		epoch:           rand.Text(),
		ctx:             ctx,
		cancel:          cancel,
		workerDone:      make(chan struct{}),
		wifiInitialized: true,
		unmeteredWifi:   true,
	}
	// 启动仅按需恢复 download-queue.json 并把未完成任务挂起为 paused，严禁扫描 downloads/ 目录或联网。
	d.loadPersistedQueue()
	go d.workerLoop()
	return d
}

func (d *OfflineDownloader) Close() {
	d.mu.Lock()
	if d.closed {
		workerDone := d.workerDone
		d.mu.Unlock()
		if workerDone != nil {
			<-workerDone
		}
		return
	}
	d.closed = true
	d.notifySummaryLocked()
	for _, j := range d.jobs {
		if j.cancel != nil {
			j.cancel()
		}
	}
	workerDone := d.workerDone
	d.mu.Unlock()
	if d.cancel != nil {
		d.cancel()
	}
	if workerDone != nil {
		<-workerDone
	}
}

func (d *OfflineDownloader) chapterDir(bookKey, chapterID string) string {
	return filepath.Join(d.root, StableHash(bookKey), StableHash(chapterID))
}

func (d *OfflineDownloader) manifestPath(bookKey, chapterID string) string {
	return filepath.Join(d.chapterDir(bookKey, chapterID), "manifest.json")
}

func (d *OfflineDownloader) stagingDir(bookKey, chapterID string) string {
	return d.chapterDir(bookKey, chapterID) + ".staging"
}

func (d *OfflineDownloader) stagingCandidatePath(bookKey, chapterID string) string {
	return filepath.Join(d.stagingDir(bookKey, chapterID), "candidate.json")
}

func isTempChapterDirName(name string) bool {
	return strings.HasSuffix(name, ".staging") || strings.Contains(name, ".old-")
}

// 只允许文件不存在时回源。损坏、未知版本与错放的清单不能当作没有下载过。
func (d *OfflineDownloader) readOfflineChapter(bookKey, chapterID string) (offlineChapterManifest, bool, error) {
	var m offlineChapterManifest
	err := readJSONFile(d.manifestPath(bookKey, chapterID), &m)
	if os.IsNotExist(err) {
		return offlineChapterManifest{}, false, nil
	}
	if err != nil || m.SchemaVersion != 1 || len(m.Pages) == 0 || m.BookKey != bookKey || m.ChapterID != chapterID ||
		!validCatalogBook(m.SourceID, m.BookID) || BookKey(m.SourceID, m.BookID) != bookKey || !validChapterIdentity(bookKey, m.chapterIdentity()) {
		return offlineChapterManifest{}, false, errLibraryStorage
	}
	return m, true, nil
}

func (d *OfflineDownloader) LoadOfflineChapter(bookKey, chapterID string) (offlineChapterManifest, bool) {
	m, ok, _ := d.readOfflineChapter(bookKey, chapterID)
	return m, ok
}

func (d *OfflineDownloader) ReadOfflineImage(bookKey, chapterID, fileName string) ([]byte, error) {
	clean := filepath.Base(fileName)
	p := filepath.Join(d.chapterDir(bookKey, chapterID), clean)
	return os.ReadFile(p)
}

func (d *OfflineDownloader) DownloadedMap(bookKey string) map[string]int {
	result := map[string]int{}
	bookDir := filepath.Join(d.root, StableHash(bookKey))
	entries, err := os.ReadDir(bookDir)
	if err != nil {
		return result
	}
	for _, e := range entries {
		if !e.IsDir() || isTempChapterDirName(e.Name()) {
			continue
		}
		var m offlineChapterManifest
		if readJSONFile(filepath.Join(bookDir, e.Name(), "manifest.json"), &m) == nil && m.SchemaVersion == 1 && len(m.Pages) > 0 {
			result[m.ChapterID] = len(m.Pages)
		}
	}
	return result
}

func (d *OfflineDownloader) DeleteChapter(bookKey, chapterID string) error {
	// 本地书的离线文件是唯一原件，不能作为可重新下载的缓存删除。
	if strings.HasPrefix(bookKey, LocalSourceID+"::") {
		return errLibraryInvalid
	}
	d.indexMu.Lock()
	defer d.indexMu.Unlock()
	if err := os.RemoveAll(d.chapterDir(bookKey, chapterID)); err != nil {
		return err
	}
	chapters := d.offlineIndex[bookKey]
	delete(chapters, chapterID)
	if len(chapters) == 0 {
		delete(d.offlineIndex, bookKey)
	}
	d.overviewValid = false
	d.overviewBooks = nil
	d.overviewBytes = 0
	d.overviewChecks = nil
	d.mu.Lock()
	d.offlineRevision++
	d.notifySummaryLocked()
	d.mu.Unlock()
	return nil
}

func (d *OfflineDownloader) Enqueue(req EnqueueDownloadRequest) []DownloadTask {
	tasks, _ := d.enqueue(req)
	return tasks
}

// 在途任务不能把有键、无键的请求相互替换；两边都无键时仍须区分明示的版本。
func sameDownloadTarget(a, b ChapterSummary) bool {
	return a.ID == b.ID && a.ChapterKey == b.ChapterKey && sameOfflineEdition(a, b)
}

// 批量命令已持有书锁、索引锁；旧入口也只读原子替换的目录快照，不重入这两把锁。
func (d *OfflineDownloader) resolveDownloads(source, id string, chapters []ChapterSummary) error {
	key := BookKey(source, id)
	var online map[string]*ChapterSummary
	if d.svc != nil {
		if !validCatalogBook(source, id) {
			return errLibraryInvalid
		}
		detail, cached, err := d.svc.loadDirectory(source, id)
		if err != nil {
			return err
		}
		if cached {
			// loadDirectory 已校验在线 ID 唯一，保留的旧版缺失行不能用于下载。
			online = make(map[string]*ChapterSummary, len(detail.Chapters))
			for i := range detail.Chapters {
				ch := &detail.Chapters[i]
				if !ch.Missing {
					online[ch.ID] = ch
				}
			}
		}
	}
	seen := make(map[string]int, len(chapters))
	for i, ch := range chapters {
		keyed := ch.EditionKey != "" || ch.ChapterKey != ""
		if ch.ID == "" || ch.Missing || (keyed && !validChapterIdentity(key, ch)) {
			return errLibraryInvalid
		}
		if keyed && online == nil && d.svc != nil {
			// 哈希自洽不代表旧键仍有效；失去目录证据后禁止联网写入该身份。
			return errLibraryConflict
		}
		if online != nil {
			current := online[ch.ID]
			if current == nil || ((keyed || ch.Title != "") && !sameOfflineEdition(*current, ch)) {
				return errLibraryConflict
			}
			ch = *current
		}
		if prev, ok := seen[ch.ID]; ok && !sameDownloadTarget(chapters[prev], ch) {
			return errLibraryConflict
		}
		seen[ch.ID], chapters[i] = i, ch
	}
	return nil
}

func (d *OfflineDownloader) checkDownloadCopy(key string, ch ChapterSummary) error {
	// 普通下载、坏页修复与恢复任务共用这道检查，均不允许替换本地原件。
	if strings.HasPrefix(key, LocalSourceID+"::") {
		return errLibraryInvalid
	}
	if d.root == "" {
		return nil
	}
	m, exists, err := d.readOfflineChapter(key, ch.ID)
	if err != nil || !exists {
		return err
	}
	off := m.chapterIdentity()
	if ch.ChapterKey == "" && m.ChapterKey == "" && m.EditionKey == "" {
		// 无目录时仅允许同一旧版本重下；正式版不能覆盖旧副本。
		bindChapter(key, "legacy", &ch)
	}
	if !sameOfflineEdition(ch, off) {
		return errLibraryConflict
	}
	return nil
}

func (d *OfflineDownloader) enqueue(req EnqueueDownloadRequest) ([]DownloadTask, error) {
	bookKey := BookKey(req.SourceID, req.BookID)
	req.Chapters = slices.Clone(req.Chapters)
	if err := d.resolveDownloads(req.SourceID, req.BookID, req.Chapters); err != nil {
		return nil, err
	}
	// 大批量选章时不持任务锁读盘；检查期间若恰好有副本发布或删除，入队前再复核。
	d.mu.Lock()
	revision := d.offlineRevision
	d.mu.Unlock()
	for _, ch := range req.Chapters {
		if err := d.checkDownloadCopy(bookKey, ch); err != nil {
			return nil, err
		}
	}
	if d.svc != nil {
		d.svc.store.settingsMu.RLock()
		if d.svc.store.settings.DisabledSources[req.SourceID] {
			d.svc.store.settingsMu.RUnlock()
			return nil, errLibraryInvalid
		}
	}
	if req.DefaultMode == "" {
		req.DefaultMode = DefaultReadingModeForSource(req.SourceID)
	}
	jobMeta := EnqueueDownloadRequest{
		SourceID:    req.SourceID,
		BookID:      req.BookID,
		BookTitle:   req.BookTitle,
		CoverURL:    req.CoverURL,
		DefaultMode: req.DefaultMode,
	}
	now := time.Now().UnixMilli()

	d.mu.Lock()
	if d.jobs == nil {
		d.jobs = make(map[string]*activeJob)
	}
	// 一个章节 ID 只有一个落盘目录。先整批检查，再创建任何任务，避免跨版复用在途任务。
	if d.closed {
		d.mu.Unlock()
		if d.svc != nil {
			d.svc.store.settingsMu.RUnlock()
		}
		return nil, errLibraryConflict
	}
	for _, ch := range req.Chapters {
		if revision != d.offlineRevision {
			if err := d.checkDownloadCopy(bookKey, ch); err != nil {
				d.mu.Unlock()
				if d.svc != nil {
					d.svc.store.settingsMu.RUnlock()
				}
				return nil, err
			}
		}
		job := d.jobs[StableHash(bookKey+"::"+ch.ID)]
		if job != nil && (job.task.BookKey != bookKey || !sameDownloadTarget(job.chSpec, ch)) &&
			(job.task.Status == "queued" || job.task.Status == "downloading" || job.task.Status == "paused") {
			d.mu.Unlock()
			if d.svc != nil {
				d.svc.store.settingsMu.RUnlock()
			}
			return nil, errLibraryConflict
		}
	}
	changed := false
	created := make([]DownloadTask, 0, len(req.Chapters))
	for _, ch := range req.Chapters {
		taskID := StableHash(bookKey + "::" + ch.ID)
		if existing, ok := d.jobs[taskID]; ok && (existing.task.Status == "queued" || existing.task.Status == "downloading") {
			created = append(created, existing.task)
			continue
		}
		task := DownloadTask{
			TaskID:       taskID,
			BookKey:      bookKey,
			SourceID:     req.SourceID,
			BookID:       req.BookID,
			BookTitle:    req.BookTitle,
			CoverURL:     req.CoverURL,
			ChapterID:    ch.ID,
			ChapterTitle: ch.Title,
			EditionKey:   ch.EditionKey,
			ChapterKey:   ch.ChapterKey,
			Status:       "queued",
			UpdatedAtMs:  now,
		}
		if _, exists := d.jobs[taskID]; !exists {
			d.order = append(d.order, taskID)
		}
		d.jobs[taskID] = &activeJob{
			task:   task,
			meta:   jobMeta,
			chSpec: ch,
		}
		created = append(created, task)
		changed = true
	}
	var seq uint64
	var snap persistedDownloadQueue
	if changed {
		d.notifySummaryLocked()
		seq, snap = d.snapshotQueueLocked()
	}
	d.mu.Unlock()
	if d.svc != nil {
		d.svc.store.settingsMu.RUnlock()
	}
	if changed {
		d.writeQueueSnapshot(seq, snap)
	}
	d.poke()
	return created, nil
}

func (d *OfflineDownloader) Pause(taskID string) bool {
	d.mu.Lock()
	j, ok := d.jobs[taskID]
	if !ok {
		d.mu.Unlock()
		return false
	}
	changed := d.pauseLocked(j)
	var seq uint64
	var snap persistedDownloadQueue
	if changed {
		seq, snap = d.snapshotQueueLocked()
	}
	d.mu.Unlock()
	if changed {
		d.writeQueueSnapshot(seq, snap)
	}
	return true
}

func (d *OfflineDownloader) pauseSource(id string) {
	d.mu.Lock()
	changed := false
	for _, job := range d.jobs {
		if job.task.SourceID == id && d.pauseLocked(job) {
			changed = true
		}
	}
	var seq uint64
	var snap persistedDownloadQueue
	if changed {
		seq, snap = d.snapshotQueueLocked()
	}
	d.mu.Unlock()
	if changed {
		d.writeQueueSnapshot(seq, snap)
	}
}

func (d *OfflineDownloader) pauseLocked(j *activeJob) bool {
	if j.task.Status != "queued" && j.task.Status != "downloading" {
		if j.task.Status == "paused" && j.task.PendingResume {
			j.task.PendingResume = false
			j.task.UpdatedAtMs = time.Now().UnixMilli()
			d.notifySummaryLocked()
			return true
		}
		return false
	}
	j.paused = true
	j.requeueOnGate = false
	if j.cancel != nil {
		j.cancel()
		j.cancel = nil
	}
	j.task.Status = "paused"
	j.task.PendingResume = false
	j.task.UpdatedAtMs = time.Now().UnixMilli()
	d.resetCellularOnceIfIdleLocked()
	d.notifySummaryLocked()
	return true
}

func (d *OfflineDownloader) Resume(taskID string) bool {
	if d.svc != nil {
		d.svc.store.settingsMu.RLock()
	}
	d.mu.Lock()
	j, ok := d.jobs[taskID]
	if !ok || d.closed || (d.svc != nil && d.svc.store.settings.DisabledSources[j.task.SourceID]) {
		d.mu.Unlock()
		if d.svc != nil {
			d.svc.store.settingsMu.RUnlock()
		}
		return false
	}
	j.paused = false
	j.requeueOnGate = false
	changed := false
	if j.task.Status == "paused" || j.task.Status == "failed" || j.task.Status == "cancelled" {
		j.task.Status = "queued"
		j.task.PendingResume = false
		j.task.Error = ""
		j.task.UpdatedAtMs = time.Now().UnixMilli()
		d.notifySummaryLocked()
		changed = true
	}
	var seq uint64
	var snap persistedDownloadQueue
	if changed {
		seq, snap = d.snapshotQueueLocked()
	}
	d.mu.Unlock()
	if d.svc != nil {
		d.svc.store.settingsMu.RUnlock()
	}
	if changed {
		d.writeQueueSnapshot(seq, snap)
	}
	d.poke()
	return true
}

func (d *OfflineDownloader) Cancel(taskID string) bool {
	d.mu.Lock()
	j, ok := d.jobs[taskID]
	if !ok {
		d.mu.Unlock()
		return false
	}
	j.paused = true
	j.requeueOnGate = false
	if j.cancel != nil {
		j.cancel()
		j.cancel = nil
	}
	bookKey := j.task.BookKey
	chapterID := j.task.ChapterID
	j.task.Status = "cancelled"
	j.task.PendingResume = false
	j.task.UpdatedAtMs = time.Now().UnixMilli()
	d.resetCellularOnceIfIdleLocked()
	d.notifySummaryLocked()
	seq, snap := d.snapshotQueueLocked()
	d.mu.Unlock()
	d.writeQueueSnapshot(seq, snap)
	d.removeStagingIfIdle(bookKey, chapterID)
	return true
}

func (d *OfflineDownloader) Overview(cacheBytes int64) DownloadsOverview {
	d.indexMu.Lock()
	d.mu.Lock()
	sum := d.summaryLocked()
	rev := d.offlineRevision
	d.mu.Unlock()

	if !d.overviewValid || d.overviewRev != rev {
		d.cleanupOldChapterDirsLocked()
		books, totalBytes, checks := d.scanOfflineBooksWithChecks()
		d.overviewBooks = books
		d.overviewBytes = totalBytes
		d.overviewChecks = checks
		d.overviewRev = rev
		d.overviewValid = true
	} else {
		d.refreshCachedOverviewHealthLocked()
	}
	offlineBooks := cloneOfflineBooks(d.overviewBooks)
	offlineBytes := d.overviewBytes
	d.indexMu.Unlock()

	return DownloadsOverview{
		Tasks:             sum.Tasks,
		OfflineBooks:      offlineBooks,
		WaitingForWifi:    sum.WaitingForWifi,
		UnmeteredWifi:     sum.UnmeteredWifi,
		AllowCellularOnce: sum.AllowCellularOnce,
		Storage: StorageStats{
			OfflineBytes: offlineBytes,
			CacheBytes:   cacheBytes,
			OfflineBooks: len(offlineBooks),
		},
	}
}

func (d *OfflineDownloader) walkOfflineChapters(visit func(string, *offlineChapterManifest)) {
	bookDirs, err := os.ReadDir(d.root)
	if err != nil {
		return
	}
	for _, bd := range bookDirs {
		if !bd.IsDir() || isTempChapterDirName(bd.Name()) {
			continue
		}
		chDirs, err := os.ReadDir(filepath.Join(d.root, bd.Name()))
		if err != nil {
			continue
		}
		for _, cd := range chDirs {
			if !cd.IsDir() || isTempChapterDirName(cd.Name()) {
				continue
			}
			chPath := filepath.Join(d.root, bd.Name(), cd.Name())
			var m offlineChapterManifest
			if readJSONFile(filepath.Join(chPath, "manifest.json"), &m) != nil || m.SchemaVersion != 1 || len(m.Pages) == 0 {
				continue
			}
			visit(chPath, &m)
		}
	}
}

func (d *OfflineDownloader) scanOfflineBooks() ([]OfflineBookSummary, int64) {
	books, total, _ := d.scanOfflineBooksWithChecks()
	return books, total
}

func (d *OfflineDownloader) scanOfflineBooksWithChecks() ([]OfflineBookSummary, int64, map[string]overviewChapterCheck) {
	byBook := map[string]*OfflineBookSummary{}
	checks := map[string]overviewChapterCheck{}
	var grandTotal int64
	d.walkOfflineChapters(func(chPath string, m *offlineChapterManifest) {
		chBytes := dirSize(chPath)
		grandTotal += chBytes
		book, ok := byBook[m.BookKey]
		if !ok {
			book = &OfflineBookSummary{
				BookKey:     m.BookKey,
				SourceID:    m.SourceID,
				BookID:      m.BookID,
				Title:       m.BookTitle,
				CoverURL:    m.CoverURL,
				DefaultMode: m.DefaultMode,
			}
			byBook[m.BookKey] = book
		} else {
			book.SourceID = cmp.Or(book.SourceID, m.SourceID)
			book.BookID = cmp.Or(book.BookID, m.BookID)
			book.Title = cmp.Or(book.Title, m.BookTitle)
			book.CoverURL = cmp.Or(book.CoverURL, m.CoverURL)
			book.DefaultMode = cmp.Or(book.DefaultMode, m.DefaultMode)
		}
		book.TotalBytes += chBytes
		ch := m.chapterIdentity()
		ch.Downloaded, ch.OfflinePages = true, len(m.Pages)
		healthy, modTimes := inspectOfflineChapterHealth(chPath, m)
		ch.Damaged = !healthy
		checks[m.BookKey+"\x00"+m.ChapterID] = overviewChapterCheck{
			dir:      chPath,
			manifest: *m,
			modTimes: modTimes,
		}
		book.Chapters = append(book.Chapters, ch)
	})

	out := make([]OfflineBookSummary, 0, len(byBook))
	for _, b := range byBook {
		sort.Slice(b.Chapters, func(i, j int) bool {
			return b.Chapters[i].Index < b.Chapters[j].Index
		})
		b.ChapterCount = len(b.Chapters)
		out = append(out, *b)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Title < out[j].Title })
	return out, grandTotal, checks
}

func (d *OfflineDownloader) poke() {
	select {
	case d.signal <- struct{}{}:
	default:
	}
}

func (d *OfflineDownloader) workerLoop() {
	if d.workerDone != nil {
		defer close(d.workerDone)
	}
	for {
		job := d.nextQueuedJob()
		if job == nil {
			select {
			case <-d.ctx.Done():
				return
			case <-d.signal:
				continue
			}
		}
		d.runJob(job)
	}
}

func (d *OfflineDownloader) nextQueuedJob() *activeJob {
	d.mu.Lock()
	if d.closed || d.isWifiGatedLocked() {
		d.mu.Unlock()
		return nil
	}
	var picked *activeJob
	var seq uint64
	var snap persistedDownloadQueue
	for _, id := range d.order {
		j := d.jobs[id]
		if j != nil && j.task.Status == "queued" && !j.paused {
			j.requeueOnGate = false
			j.task.Status = "downloading"
			j.task.PendingResume = false
			j.task.Error = ""
			j.task.UpdatedAtMs = time.Now().UnixMilli()
			d.notifySummaryLocked()
			seq, snap = d.snapshotQueueLocked()
			picked = j
			break
		}
	}
	d.mu.Unlock()
	if picked != nil {
		d.writeQueueSnapshot(seq, snap)
	}
	return picked
}

// 排队、暂停或网络等待期间，来源可能把同一地址改给另一版。执行时只核对，不重新绑定。
func (d *OfflineDownloader) checkJobTarget(job *activeJob) error {
	ch := job.chSpec
	if ch.ID == "" {
		ch.ID, ch.Title = job.task.ChapterID, job.task.ChapterTitle
	}
	if job.task.RepairOnly {
		return d.checkRepairJobTarget(job, ch)
	}
	if d.svc != nil && job.chSpec.ID != "" {
		current := []ChapterSummary{ch}
		if err := d.resolveDownloads(job.task.SourceID, job.task.BookID, current); err != nil {
			return err
		}
		if !sameDownloadTarget(ch, current[0]) {
			return errLibraryConflict
		}
	}
	return d.checkDownloadCopy(job.task.BookKey, ch)
}

func (d *OfflineDownloader) runJob(job *activeJob) {
	jobCtx, cancel := context.WithCancel(d.ctx)
	d.mu.Lock()
	if d.closed || job.paused || job.task.Status != "downloading" {
		d.mu.Unlock()
		cancel()
		return
	}
	if d.isWifiGatedLocked() || job.requeueOnGate {
		job.requeueOnGate = true
		d.finishJobLocked(job, context.Canceled)
		seq, snap := d.snapshotQueueLocked()
		d.mu.Unlock()
		cancel()
		d.writeQueueSnapshot(seq, snap)
		return
	}
	job.cancel = cancel
	bookKey := job.task.BookKey
	sourceID := job.task.SourceID
	bookID := job.task.BookID
	chapterID := job.task.ChapterID
	chapterTitle := job.task.ChapterTitle
	repairOnly := job.task.RepairOnly
	d.mu.Unlock()
	defer cancel()

	if err := d.checkJobTarget(job); err != nil {
		d.finishJob(job, err)
		return
	}
	// 先将封面落入磁盘缓存，保证断网书架封面可读。
	if job.meta.CoverURL != "" {
		_, _, _ = d.svc.FetchCover(jobCtx, sourceID, bookID, job.meta.CoverURL, "")
	}

	// 取图缓存与在线阅读共享版本、章节和清单作用域，不能在此降级为无键请求。
	selected := job.chSpec
	selected.ID, selected.Title = chapterID, chapterTitle
	manifest, err := d.svc.liveChapterManifest(jobCtx, sourceID, bookID, selected)
	if err != nil {
		d.finishJob(job, err)
		return
	}
	if len(manifest.Pages) == 0 {
		d.finishJob(job, fmt.Errorf("章节无可用图片"))
		return
	}

	if err := d.checkJobTarget(job); err != nil {
		d.finishJob(job, err)
		return
	}

	stagingDir := d.stagingDir(bookKey, chapterID)
	candPath := d.stagingCandidatePath(bookKey, chapterID)
	cand, records, reused, initialCompleted, initialBytes, err := d.prepareStagingCandidate(jobCtx, job, manifest, stagingDir, candPath)
	if err != nil {
		if jobCtx.Err() != nil {
			d.finishJob(job, jobCtx.Err())
			d.cleanupCancelledStaging(job, stagingDir)
			return
		}
		d.finishJob(job, err)
		return
	}

	d.mu.Lock()
	if jobCtx.Err() != nil {
		d.mu.Unlock()
		d.finishJob(job, jobCtx.Err())
		d.cleanupCancelledStaging(job, stagingDir)
		return
	}
	job.task.TotalPages = len(manifest.Pages)
	job.task.CompletedPages = initialCompleted
	job.task.BytesWritten = initialBytes
	job.task.UpdatedAtMs = time.Now().UnixMilli()
	d.notifySummaryLocked()
	initSeq, initSnap := d.snapshotQueueLocked()
	d.mu.Unlock()
	d.writeQueueSnapshot(initSeq, initSnap)

	stopDispatch := make(chan struct{})
	var firstErr error
	var errMu sync.Mutex
	setErr := func(e error) {
		errMu.Lock()
		if firstErr == nil {
			firstErr = e
			close(stopDispatch)
		}
		errMu.Unlock()
	}

	// 本章最多保留一批待取/验图/写盘任务；实际回源额度与阅读、预热共享。
	// 已通过校验的候选页或完好旧页直接跳过 FetchImageByToken（0 网络请求）；
	// 单页报错仅停止继续派发后续页，允许已在途的完好页落入 .staging 供后续断点续传。
	var candMu sync.Mutex
	imageCtx := withImageDownload(jobCtx)
	sem := make(chan struct{}, imageSlots)
	var wg sync.WaitGroup
pages:
	for i, page := range manifest.Pages {
		if reused[i] {
			continue
		}
		select {
		case <-stopDispatch:
			break pages
		case <-jobCtx.Done():
			break pages
		default:
		}
		select {
		case sem <- struct{}{}:
		case <-stopDispatch:
			break pages
		case <-jobCtx.Done():
			break pages
		}
		wg.Add(1)
		go func(idx int, p PageEntry) {
			defer wg.Done()
			defer func() { <-sem }()
			if jobCtx.Err() != nil {
				return
			}
			if repairOnly {
				d.evictTokenCache(p.ImageToken)
			}
			data, _, err := d.svc.FetchImageByToken(imageCtx, p.ImageToken)
			if err != nil {
				if jobCtx.Err() == nil {
					setErr(err)
				}
				return
			}
			if jobCtx.Err() != nil {
				return
			}
			w, h, ext, err := inspectImage(data)
			if err != nil {
				d.evictTokenCache(p.ImageToken)
				setErr(fmt.Errorf("第 %d 页图片损坏: %w", idx+1, err))
				return
			}
			fileName := fmt.Sprintf("%04d%s", idx+1, ext)
			rec := offlinePageRecord{
				ImageID:  p.ImageID,
				Index:    idx,
				FileName: fileName,
				Width:    w,
				Height:   h,
				Bytes:    int64(len(data)),
			}

			candMu.Lock()
			if jobCtx.Err() != nil {
				candMu.Unlock()
				return
			}
			if err := writeBytesAtomic(filepath.Join(stagingDir, fileName), data); err != nil {
				candMu.Unlock()
				setErr(err)
				return
			}
			records[idx] = rec
			cand.Pages[idx] = rec
			if err := writeJSONAtomic(candPath, cand); err != nil {
				candMu.Unlock()
				setErr(err)
				return
			}
			candMu.Unlock()

			d.mu.Lock()
			if jobCtx.Err() != nil || d.closed || job.paused || job.task.Status != "downloading" {
				d.mu.Unlock()
				return
			}
			job.task.CompletedPages++
			job.task.BytesWritten += int64(len(data))
			job.task.UpdatedAtMs = time.Now().UnixMilli()
			d.notifySummaryLocked()
			seq, snap := d.snapshotQueueLocked()
			d.mu.Unlock()
			d.writeQueueSnapshot(seq, snap)
		}(i, page)
	}
	wg.Wait()

	if jobCtx.Err() != nil {
		d.finishJob(job, jobCtx.Err())
		d.cleanupCancelledStaging(job, stagingDir)
		return
	}
	if firstErr != nil {
		d.finishJob(job, firstErr)
		return
	}

	offManifest := offlineChapterManifest{
		SchemaVersion: 1,
		BookKey:       bookKey,
		SourceID:      sourceID,
		BookID:        bookID,
		BookTitle:     job.meta.BookTitle,
		CoverURL:      job.meta.CoverURL,
		DefaultMode:   job.meta.DefaultMode,
		ChapterID:     chapterID,
		ChapterTitle:  chapterTitle,
		ChapterIndex:  job.chSpec.Index,
		EditionKey:    job.chSpec.EditionKey,
		ChapterKey:    job.chSpec.ChapterKey,
		Revision:      manifest.Revision,
		CompletedAtMs: time.Now().UnixMilli(),
		Pages:         records,
	}
	d.publishChapter(job, offManifest)
}

func (d *OfflineDownloader) publishChapter(job *activeJob, manifest offlineChapterManifest) {
	// 与目录命令保持相同锁序：书 → 索引 → 设置 → 任务。最后的版本核对与发布之间不能换版。
	if d.svc != nil {
		book := d.svc.catalog.book(manifest.BookKey)
		book.Lock()
		defer book.Unlock()
	}
	d.indexMu.Lock()
	if err := d.checkJobTarget(job); err != nil {
		d.indexMu.Unlock()
		d.finishJob(job, err)
		return
	}
	if d.svc != nil {
		d.svc.store.settingsMu.RLock()
	}
	d.mu.Lock()
	if d.closed || job.task.Status != "downloading" || job.paused ||
		(d.svc != nil && d.svc.store.settings.DisabledSources[manifest.SourceID]) {
		d.mu.Unlock()
		if d.svc != nil {
			d.svc.store.settingsMu.RUnlock()
		}
		d.indexMu.Unlock()
		return
	}

	stagingDir := d.stagingDir(manifest.BookKey, manifest.ChapterID)
	destDir := d.chapterDir(manifest.BookKey, manifest.ChapterID)
	err := writeJSONAtomic(filepath.Join(stagingDir, "manifest.json"), manifest)
	if err == nil && !inspectStagingChapterHealth(stagingDir, &manifest) {
		err = fmt.Errorf("候选页落盘校验未通过")
	}
	if err == nil {
		_ = os.Remove(filepath.Join(stagingDir, "candidate.json"))
		var oldDir string
		if _, statErr := os.Lstat(destDir); statErr == nil {
			oldDir = destDir + ".old-" + rand.Text()
			if err = os.Rename(destDir, oldDir); err != nil {
				oldDir = ""
			}
		} else if !os.IsNotExist(statErr) {
			err = statErr
		}
		if err == nil {
			if err = os.MkdirAll(filepath.Dir(destDir), 0o755); err == nil {
				err = os.Rename(stagingDir, destDir)
			}
			if err != nil && oldDir != "" {
				// 候选目录切换失败时立即回滚旧正式目录，保证原有离线副本毫发无损。
				_ = os.Rename(oldDir, destDir)
				oldDir = ""
			}
		}
		if err == nil && oldDir != "" {
			_ = os.RemoveAll(oldDir)
		}
	}
	if err == nil {
		d.indexChapterLocked(manifest.BookKey, manifest.ChapterID)
		d.overviewValid = false
		d.overviewBooks = nil
		d.overviewBytes = 0
		d.overviewChecks = nil
		d.offlineRevision++
	}
	d.finishJobLocked(job, err)
	seq, snap := d.snapshotQueueLocked()
	d.mu.Unlock()
	if d.svc != nil {
		d.svc.store.settingsMu.RUnlock()
	}
	d.indexMu.Unlock()
	d.writeQueueSnapshot(seq, snap)
}

func (d *OfflineDownloader) finishJob(job *activeJob, err error) {
	// 禁源先取消共享请求再暂停任务；取消错误不能抢在暂停回调前将任务置为失败。
	if d.svc != nil {
		d.svc.store.settingsMu.RLock()
	}
	d.mu.Lock()
	prevStatus := job.task.Status
	d.finishJobLocked(job, err)
	changed := prevStatus == "downloading"
	var seq uint64
	var snap persistedDownloadQueue
	if changed {
		seq, snap = d.snapshotQueueLocked()
	}
	d.mu.Unlock()
	if d.svc != nil {
		d.svc.store.settingsMu.RUnlock()
	}
	if changed {
		d.writeQueueSnapshot(seq, snap)
	}
}

func (d *OfflineDownloader) finishJobLocked(job *activeJob, err error) {
	// 暂停后立即恢复会重新排队，旧执行不能再把新队列改成失败。
	if job.task.Status != "downloading" {
		return
	}
	defer d.notifySummaryLocked()
	job.cancel = nil
	job.task.UpdatedAtMs = time.Now().UnixMilli()
	if err != nil {
		if d.closed {
			// 服务关闭中断在途任务时转为待继续挂起态，保证下次冷启动零请求保留队列与已验页进度。
			job.paused = true
			job.requeueOnGate = false
			job.task.Status = "paused"
			job.task.PendingResume = true
			job.task.Error = ""
			d.resetCellularOnceIfIdleLocked()
			return
		}
		if job.requeueOnGate && !job.paused {
			// Wi-Fi 门控生效中断在途拉取时安全退回 queued 等待网络恢复或单次放行，不标为失败。
			job.requeueOnGate = false
			job.task.Status = "queued"
			job.task.PendingResume = false
			job.task.Error = ""
			return
		}
		job.requeueOnGate = false
		job.task.PendingResume = false
		if job.paused {
			job.task.Status = "paused"
		} else {
			job.task.Status = "failed"
			job.task.Error = err.Error()
		}
		d.resetCellularOnceIfIdleLocked()
		return
	}
	job.requeueOnGate = false
	job.task.PendingResume = false
	job.task.Status = "completed"
	job.task.Error = ""
	d.resetCellularOnceIfIdleLocked()
}

func inspectImage(data []byte) (int, int, string, error) {
	if len(data) < 12 {
		return 0, 0, "", fmt.Errorf("image too small")
	}
	cfg, format, err := image.DecodeConfig(bytes.NewReader(data))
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
