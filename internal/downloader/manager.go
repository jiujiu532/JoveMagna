package downloader

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"

	"jovecomic/internal/httpclient"
)

type TaskStatus string

const (
	StatusWaiting     TaskStatus = "Waiting"
	StatusDownloading TaskStatus = "Downloading"
	StatusPaused      TaskStatus = "Paused"
	StatusCompleted   TaskStatus = "Completed"
	StatusFailed      TaskStatus = "Failed"
	StatusCancelled   TaskStatus = "Cancelled"
)

type ChapterInput struct {
	Title string `json:"title"`
	URL   string `json:"url"`
}

type SourceAdapter interface {
	Name() string
	BaseURL() string
	GetChapterImages(ctx context.Context, chapterURL string) ([]string, error)
}

// 只复用已由传输层核验过的同来源原图；普通适配器和冷页仍走原下载流程。
func cachedPage(src SourceAdapter, raw string) ([]byte, string, bool) {
	if cache, ok := src.(interface {
		CachedPage(string) ([]byte, string, bool)
	}); ok {
		return cache.CachedPage(raw)
	}
	return nil, "", false
}

type TaskSnapshot struct {
	ID         int        `json:"id"`
	Title      string     `json:"title"`
	ChapterURL string     `json:"chapter_url"`
	Manga      string     `json:"manga"`
	MangaURL   string     `json:"manga_url"`
	Source     string     `json:"source"`
	Status     TaskStatus `json:"status"`
	Progress   int        `json:"progress"`
	Total      int        `json:"total"`
	SpeedKBps  float64    `json:"speed"`
	Bytes      int64      `json:"bytes"`
	Error      string     `json:"error,omitempty"`
	ChapterNum string     `json:"chapter_num"`
	IsRaw      bool       `json:"is_raw"`
}

type StatusPayload struct {
	Tasks        []TaskSnapshot `json:"tasks"`
	Done         int            `json:"done"`
	Failed       int            `json:"failed"`
	Downloading  int            `json:"downloading"`
	Total        int            `json:"total"`
	SpeedKBps    float64        `json:"speed_kbps"`
	SpeedHistory []float64      `json:"speed_history"`
	Running      bool           `json:"running"`
}

type chapterTask struct {
	id         int
	title      string
	chapterURL string
	mangaTitle string
	mangaURL   string
	source     SourceAdapter
	saveDir    string
	isRaw      bool
	chapterNum string

	sourceName string
	ctx        context.Context
	cancel     context.CancelFunc
	queue      context.Context
	stopQueue  context.CancelFunc

	// 状态、进度及章/图名额都由 Manager.mu 保护。
	status    TaskStatus
	finished  bool // 工作协程已退出，目标目录可重新使用
	progress  int
	total     int
	speedKBps float64
	bytes     int64
	errMsg    string
}

func (t *chapterTask) snapshot() TaskSnapshot {
	return TaskSnapshot{
		ID:         t.id,
		Title:      t.title,
		ChapterURL: t.chapterURL,
		Manga:      t.mangaTitle,
		MangaURL:   t.mangaURL,
		Source:     t.sourceName,
		Status:     t.status,
		Progress:   t.progress,
		Total:      t.total,
		SpeedKBps:  round1(t.speedKBps),
		Bytes:      t.bytes,
		Error:      t.errMsg,
		ChapterNum: t.chapterNum,
		IsRaw:      t.isRaw,
	}
}

type OnChapterComplete func(mangaURL, chapterNum string, isRaw bool)

type Manager struct {
	engine *httpclient.Engine

	mu            sync.Mutex
	tasks         []*chapterTask
	nextID        int
	logs          []string
	speedHistory  []float64
	liveSpeedKBps float64

	chapterConcurrency int
	imageConcurrency   int
	activeChapters     int
	activeImages       int
	changed            *sync.Cond
	imageReady         *sync.Cond
	prefetch           chan struct{}
	runningCount       int
	globalBytes        int64

	subsMu sync.Mutex
	subs   map[chan []byte]struct{}

	onComplete func(source, mangaURL, chapterNum string, isRaw bool)
	stopTicker chan struct{}
}

func NewManager(engine *httpclient.Engine, chConc, imgConc int) *Manager {
	m := &Manager{
		engine:       engine,
		prefetch:     make(chan struct{}, 24),
		subs:         make(map[chan []byte]struct{}),
		speedHistory: make([]float64, 0, 60),
		stopTicker:   make(chan struct{}),
	}
	m.changed = sync.NewCond(&m.mu)
	m.imageReady = sync.NewCond(&m.mu)
	m.UpdateConcurrency(chConc, imgConc)
	go m.speedSampler()
	return m
}

func (m *Manager) SetOnChapterComplete(fn OnChapterComplete) {
	if fn == nil {
		m.SetOnSourceComplete(nil)
		return
	}
	m.SetOnSourceComplete(func(_ string, raw, number string, isRaw bool) { fn(raw, number, isRaw) })
}

func (m *Manager) SetOnSourceComplete(fn func(source, mangaURL, chapterNum string, isRaw bool)) {
	m.mu.Lock()
	m.onComplete = fn
	m.mu.Unlock()
}

func (m *Manager) UpdateConcurrency(chConc, imgConc int) {
	if chConc < 1 {
		chConc = 16
	}
	if imgConc < 8 {
		imgConc = 128
	}
	m.mu.Lock()
	// 缩容时不撤销在途请求，只限制下一次分配；扩容立即唤醒等待中的任务。
	m.chapterConcurrency = chConc
	m.imageConcurrency = imgConc
	m.changed.Broadcast()
	m.imageReady.Broadcast()
	m.mu.Unlock()
}

func (m *Manager) Subscribe() chan []byte {
	ch := make(chan []byte, 16)
	m.subsMu.Lock()
	m.subs[ch] = struct{}{}
	m.subsMu.Unlock()
	return ch
}

func (m *Manager) Unsubscribe(ch chan []byte) {
	m.subsMu.Lock()
	delete(m.subs, ch)
	m.subsMu.Unlock()
}

func (m *Manager) broadcastStatus() {
	m.subsMu.Lock()
	defer m.subsMu.Unlock()
	if len(m.subs) == 0 {
		return
	}
	raw, err := json.Marshal(m.Status())
	if err != nil {
		return
	}
	for ch := range m.subs {
		// 慢订阅者丢最旧的一帧，不能丢掉最后一次终态。
		select {
		case ch <- raw:
		default:
			select {
			case <-ch:
			default:
			}
			ch <- raw
		}
	}
}

func (m *Manager) addLog(line string) {
	ts := time.Now().Format("15:04:05")
	msg := fmt.Sprintf("[%s] %s", ts, line)
	m.mu.Lock()
	m.logs = append(m.logs, msg)
	if len(m.logs) > 300 {
		m.logs = m.logs[len(m.logs)-300:]
	}
	m.mu.Unlock()
}

func (m *Manager) Logs() []string {
	m.mu.Lock()
	defer m.mu.Unlock()
	return append([]string{}, m.logs...)
}

func (m *Manager) speedSampler() {
	ticker := time.NewTicker(1 * time.Second)
	defer ticker.Stop()
	var prevBytes int64
	for {
		select {
		case <-ticker.C:
			m.mu.Lock()
			kbps := float64(m.globalBytes-prevBytes) / 1024.0
			prevBytes = m.globalBytes
			active := m.runningCount > 0
			m.liveSpeedKBps = kbps
			if active || kbps > 0 {
				m.speedHistory = append(m.speedHistory, round1(kbps))
				if len(m.speedHistory) > 60 {
					m.speedHistory = m.speedHistory[len(m.speedHistory)-60:]
				}
			}
			m.mu.Unlock()

			if active || kbps > 0 {
				m.broadcastStatus()
			}
		case <-m.stopTicker:
			return
		}
	}
}

func (m *Manager) Enqueue(chapters []ChapterInput, mangaTitle, mangaURL string, src SourceAdapter, saveDir string) int {
	if len(chapters) == 0 || src == nil || CheckChapterPaths(chapters) != nil {
		return 0
	}
	added := make([]*chapterTask, 0, len(chapters))
	name := src.Name()
	m.mu.Lock()
	if m.hasConflict(chapters, mangaTitle, mangaURL, name, saveDir) {
		m.mu.Unlock()
		return 0
	}
	for _, ch := range chapters {
		id := m.nextID
		m.nextID++
		isRaw := strings.Contains(strings.ToLower(ch.Title), "raw")
		t := &chapterTask{
			id:         id,
			title:      ch.Title,
			chapterURL: ch.URL,
			mangaTitle: mangaTitle,
			mangaURL:   mangaURL,
			source:     src,
			saveDir:    saveDir,
			isRaw:      isRaw,
			chapterNum: ExtractChapterNumber(ch.Title),
			status:     StatusWaiting,
			sourceName: name,
		}
		t.ctx, t.cancel = context.WithCancel(context.Background())
		t.queue, t.stopQueue = context.WithCancel(t.ctx)
		m.tasks = append(m.tasks, t)
		added = append(added, t)
	}
	// 对外可见的第一帧就必须能取消且处于运行中，包括尚未启动的协程。
	m.runningCount += len(added)
	m.mu.Unlock()

	m.addLog(fmt.Sprintf("已加入队列: %s (%d 章) [%s]", mangaTitle, len(added), name))
	m.broadcastStatus()
	for _, task := range added {
		go m.runTask(task)
	}
	return len(added)
}

// 暂停时撤回尚在排队的解析，不占用其他章节的预取名额。已启动的解析仍由任务上下文控制。
func (m *Manager) takePrefetchSlot(t *chapterTask) bool {
	for t.ctx.Err() == nil {
		m.mu.Lock()
		for t.status == StatusPaused {
			m.changed.Wait()
		}
		queue := t.queue
		m.mu.Unlock()
		select {
		case m.prefetch <- struct{}{}:
			if queue.Err() == nil {
				return true
			}
			<-m.prefetch
		case <-queue.Done():
		}
	}
	return false
}

// 地址预取独立于章节落盘名额，追加的批次共用同一个解析上限。
func (m *Manager) chapterImages(t *chapterTask) ([]string, error) {
	if !m.takePrefetchSlot(t) {
		return nil, t.ctx.Err()
	}
	ctx, cancel := context.WithTimeout(t.ctx, 15*time.Second)
	defer cancel()
	type result struct {
		images []string
		err    error
	}
	ready := make(chan result, 1)
	go func() {
		defer func() { <-m.prefetch }()
		if ctx.Err() == nil {
			images, err := t.source.GetChapterImages(ctx, t.chapterURL)
			ready <- result{images, err}
		}
	}()
	select {
	case r := <-ready:
		if r.err != nil {
			return nil, fmt.Errorf("章节解析失败: %s", queueError(r.err))
		}
		if len(r.images) == 0 {
			return nil, errors.New("未找到图片")
		}
		return r.images, nil
	case <-ctx.Done():
		return nil, errors.New("章节解析超时或已取消")
	}
}

// 先取得名额再启动图片协程，避免长章节为每一页都创建等待者。
// 暂停释放章节名额；恢复后的下一页（含重试）重新排队。
func (m *Manager) takeSlot(t *chapterTask, image bool) bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	for t.status != StatusCancelled {
		if t.status == StatusWaiting && m.activeChapters < m.chapterConcurrency {
			t.status = StatusDownloading
			m.activeChapters++
		}
		if t.status != StatusDownloading {
			m.changed.Wait()
			continue
		}
		if !image {
			return true
		}
		if m.activeImages < m.imageConcurrency {
			m.activeImages++
			return true
		}
		// 单页完成只唤醒另一个等图的任务，不唤醒所有待下载章节。
		m.imageReady.Wait()
	}
	return false
}

func (m *Manager) runTask(t *chapterTask) {
	defer func() {
		t.cancel()
		m.mu.Lock()
		t.finished = true
		m.runningCount--
		m.mu.Unlock()
		m.broadcastStatus()
	}()
	images, err := m.chapterImages(t)
	if err == nil && m.takeSlot(t, false) {
		m.mu.Lock()
		t.total = len(images)
		m.mu.Unlock()
		m.broadcastStatus()
		err = m.downloadChapter(t, images)
	}
	m.finishTask(t, err)
}

func (m *Manager) downloadChapter(t *chapterTask, images []string) error {
	safeManga := SanitizeFilename(t.mangaTitle)
	chDirName := FormatChapterDir(t.chapterNum, t.isRaw)
	// 原生 JM 资源键绑定完整清单。不同版本分目录保留，避免已通过格式检查的旧页混入新章。
	if t.sourceName == "JMComic" && len(images) != 0 && strings.HasPrefix(images[0], "https://jmcomic.invalid/v1/media/np-") {
		version := sha256.Sum256([]byte(strings.Join(images, "\x00")))
		chDirName += fmt.Sprintf("-jm-%x", version[:8])
	}
	chDir := filepath.Join(t.saveDir, safeManga, chDirName)
	if err := os.MkdirAll(chDir, 0o755); err != nil {
		return fmt.Errorf("创建目录失败: %s", queueError(err))
	}

	referer := strings.TrimRight(t.source.BaseURL(), "/") + "/"
	started := time.Now()
	// 每一轮仅处理可重试的失败页；退避不占图片名额，进度只计一次。
	failures := make([]error, len(images))
	for attempt := 0; ; attempt++ {
		var wg sync.WaitGroup
		for i, rawURL := range images {
			if attempt != 0 && !httpclient.RetryableImageError(failures[i]) {
				continue
			}
			if !m.takeSlot(t, true) {
				break
			}
			wg.Go(func() {
				dest := filepath.Join(chDir, fmt.Sprintf("%04d%s", i+1, extFromURL(rawURL)))
				n, err := m.downloadPage(t, rawURL, referer, dest)
				failures[i] = err
				m.mu.Lock()
				if err == nil && t.status != StatusCancelled {
					t.progress++
					t.bytes += n
					m.globalBytes += n
					if elapsed := time.Since(started).Seconds(); elapsed > 0.1 && t.status == StatusDownloading {
						t.speedKBps = float64(t.bytes) / 1024 / elapsed
					}
				}
				m.mu.Unlock()
			})
		}
		wg.Wait()
		if t.ctx.Err() != nil {
			return t.ctx.Err()
		}
		var first error
		retry := false
		for i, err := range failures {
			if err == nil {
				continue
			}
			if first == nil {
				first = fmt.Errorf("第 %d 页: %s", i+1, queueError(err))
			}
			retry = retry || httpclient.RetryableImageError(err)
		}
		if !retry || attempt == 2 {
			return first
		}
		select {
		case <-time.After(time.Duration(150*(attempt+1)) * time.Millisecond):
		case <-t.ctx.Done():
			return t.ctx.Err()
		}
	}
}

// 状态通过 SSE 和日志对外发送，不把带参数的图片地址或本机文件名带入错误信息。
func queueError(err error) string {
	var req *url.Error
	var path *os.PathError
	var rename *os.LinkError
	switch {
	case errors.As(err, &req):
		return req.Err.Error()
	case errors.As(err, &path):
		return path.Err.Error()
	case errors.As(err, &rename):
		return rename.Err.Error()
	default:
		return err.Error()
	}
}

// 进入时已占一张图片的名额。暂停撤回仍排在主机队列中的页，恢复后重新排队，不消耗重试次数。
func (m *Manager) downloadPage(t *chapterTask, rawURL, referer, dest string) (int64, error) {
	for {
		m.mu.Lock()
		queue := t.queue
		m.mu.Unlock()
		n, err := m.fetchPage(t.ctx, queue, t.source, rawURL, referer, dest)
		m.mu.Lock()
		m.activeImages--
		m.imageReady.Signal()
		m.mu.Unlock()
		if !errors.Is(err, context.Canceled) || queue.Err() == nil || t.ctx.Err() != nil || !m.takeSlot(t, true) {
			return n, err
		}
	}
}

func (m *Manager) fetchPage(ctx, queue context.Context, src SourceAdapter, rawURL, referer, dest string) (int64, error) {
	if strings.TrimSpace(rawURL) == "" {
		return 0, errors.New("图片地址为空")
	}
	if err := queue.Err(); err != nil {
		return 0, err
	}
	if ok, err := httpclient.ReusableImage(dest); ok || err != nil {
		return 0, err
	}
	if data, _, hit := cachedPage(src, rawURL); hit {
		return 0, httpclient.SaveCachedPage(ctx, dest, data)
	}
	return m.engine.DownloadQueued(ctx, queue, rawURL, referer, dest)
}

func (m *Manager) finishTask(t *chapterTask, err error) {
	m.mu.Lock()
	// 即使暂停时最后一张在途图片已写完，也只在恢复后确认完成。
	for t.status == StatusPaused {
		m.changed.Wait()
	}
	if t.status == StatusDownloading {
		m.activeChapters--
		m.changed.Broadcast()
	}
	t.speedKBps = 0
	if t.status == StatusCancelled {
		m.mu.Unlock()
		m.addLog(fmt.Sprintf("[取消] %s (%d/%d)", t.title, t.progress, t.total))
		return
	}
	if err != nil || t.total == 0 || t.progress != t.total {
		t.status = StatusFailed
		t.errMsg = fmt.Sprintf("下载失败: %d/%d", t.progress, t.total)
		if err != nil {
			t.errMsg += "，" + err.Error()
		}
		m.mu.Unlock()
		m.addLog(fmt.Sprintf("[失败] %s: %s", t.title, t.errMsg))
		return
	}
	t.status = StatusCompleted
	cb := m.onComplete
	m.mu.Unlock()
	m.addLog(fmt.Sprintf("[完成] %s — %s (%d 张)", t.mangaTitle, t.title, t.progress))
	if cb != nil && t.mangaURL != "" {
		cb(t.sourceName, t.mangaURL, t.chapterNum, t.isRaw)
	}
}

func (m *Manager) PauseTask(id int)  { m.setTaskStatus(id, StatusPaused) }
func (m *Manager) ResumeTask(id int) { m.setTaskStatus(id, StatusWaiting) }
func (m *Manager) CancelTask(id int) { m.setTaskStatus(id, StatusCancelled) }

func (m *Manager) setTaskStatus(id int, next TaskStatus) {
	m.mu.Lock()
	for _, t := range m.tasks {
		if t.id == id {
			m.transitionLocked(t, next)
			break
		}
	}
	m.changed.Broadcast()
	m.imageReady.Broadcast()
	m.mu.Unlock()
	m.broadcastStatus()
}

func (m *Manager) transitionLocked(t *chapterTask, next TaskStatus) {
	switch t.status {
	case StatusDownloading, StatusWaiting:
		if next == StatusWaiting {
			return
		}
		if t.status == StatusDownloading {
			m.activeChapters--
		}
	case StatusPaused:
	default:
		// 终态不能被晚到的取消请求覆盖，否则与已写入的历史不一致。
		return
	}
	t.status = next
	t.speedKBps = 0
	switch next {
	case StatusCancelled:
		t.cancel()
	case StatusPaused:
		t.stopQueue()
	case StatusWaiting:
		t.queue, t.stopQueue = context.WithCancel(t.ctx)
	}
}

func (m *Manager) CancelAll() {
	m.mu.Lock()
	for _, t := range m.tasks {
		m.transitionLocked(t, StatusCancelled)
	}
	m.changed.Broadcast()
	m.imageReady.Broadcast()
	m.mu.Unlock()
	m.broadcastStatus()
}

func (m *Manager) ClearFinished() {
	m.mu.Lock()
	next := make([]*chapterTask, 0, len(m.tasks))
	for _, t := range m.tasks {
		if !t.finished {
			next = append(next, t)
		}
	}
	m.tasks = next
	m.mu.Unlock()
	m.broadcastStatus()
}

func (m *Manager) Status() StatusPayload {
	m.mu.Lock()
	defer m.mu.Unlock()
	live := m.liveSpeedKBps
	hist := append([]float64{}, m.speedHistory...)
	snaps := make([]TaskSnapshot, 0, len(m.tasks))
	done, failed, downloading := 0, 0, 0
	for _, t := range m.tasks {
		s := t.snapshot()
		snaps = append(snaps, s)
		switch s.Status {
		case StatusCompleted:
			done++
		case StatusFailed:
			failed++
		case StatusDownloading:
			downloading++
		}
	}
	return StatusPayload{
		Tasks:        snaps,
		Done:         done,
		Failed:       failed,
		Downloading:  downloading,
		Total:        len(snaps),
		SpeedKBps:    round1(live),
		SpeedHistory: hist,
		Running:      m.runningCount > 0,
	}
}

var (
	chNumRe   = regexp.MustCompile(`(\d+(?:\.\d+)?)`)
	badFileRe = regexp.MustCompile(`[<>:"/\\|?*\x00-\x1f]`)
)

func ExtractChapterNumber(title string) string {
	m := chNumRe.FindStringSubmatch(title)
	if len(m) > 1 {
		return m[1]
	}
	return title
}

func FormatChapterDir(chapterNum string, isRaw bool) string {
	var formatted string
	if f, err := strconv.ParseFloat(chapterNum, 64); err == nil {
		if f == float64(int(f)) {
			formatted = fmt.Sprintf("%02d", int(f))
		} else {
			formatted = chapterNum
		}
	} else {
		formatted = SanitizeFilename(chapterNum)
	}
	name := "第" + formatted + "话"
	if isRaw {
		name += "_raw"
	}
	return name
}

func SanitizeFilename(name string) string {
	s := strings.TrimSpace(badFileRe.ReplaceAllString(name, "_"))
	if len(s) > 120 {
		// 字节上限可能截在中文字符中间，磁盘目录和 ZIP 条目必须使用同一有效名称。
		s = strings.ToValidUTF8(s[:120], "")
	}
	s = strings.TrimRight(s, ". ")
	if s == "" {
		return "manga"
	}
	return s
}

func extFromURL(rawURL string) string {
	u, err := url.Parse(rawURL)
	if err != nil {
		return ".jpg"
	}
	ext := strings.ToLower(filepath.Ext(u.Path))
	switch ext {
	case ".jpg", ".jpeg", ".png", ".webp", ".avif", ".gif":
		return ext
	default:
		return ".jpg"
	}
}

func round1(v float64) float64 {
	return float64(int(v*10+0.5)) / 10
}
