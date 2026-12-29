package mobilecore

import (
	"context"
	"net/http"
	"slices"
	"strings"
	"sync"
	"time"

	"jovecomic/internal/httpclient"
)

type imagePriority int

const (
	imageVisible imagePriority = iota // 当前屏、手动重试
	imagePrefetch
	imageDownload
	imageCover
	imagePriorityCount
)

// 复用原下载器的并发上限；后台不能占满，持续阅读中每四次分配至少一次按到达顺序。
const (
	imageSlots           = 6
	imageBackgroundSlots = imageSlots - 2
	imagePriorityBurst   = 3
)

type imagePriorityKey struct{}

func withImagePrefetch(ctx context.Context) context.Context {
	return context.WithValue(ctx, imagePriorityKey{}, imagePrefetch)
}

func withImageDownload(ctx context.Context) context.Context {
	return context.WithValue(ctx, imagePriorityKey{}, imageDownload)
}

type imageKey struct{ source, resource string }
type imageLoad func(context.Context) ([]byte, string, error)

type imageJob struct {
	key     imageKey
	ctx     context.Context
	cancel  context.CancelFunc
	load    imageLoad
	waiters [imagePriorityCount]int
	promote chan struct{}
	done    chan struct{}
	result  memCachedImage
	err     error
}

func (j *imageJob) priority() imagePriority {
	for p, n := range j.waiters {
		if n > 0 {
			return imagePriority(p)
		}
	}
	return imagePriorityCount
}

// 只在调度锁内发布一次。取消立即唤醒调用者，额度仍由真正结束的传输归还。
func (j *imageJob) finish(result memCachedImage, err error) {
	if j.ctx.Err() == nil {
		j.result, j.err = result, err
		j.cancel()
		close(j.done)
	}
}

type imageScheduler struct {
	mu            sync.Mutex
	active        map[imageKey]*imageJob
	queue         []*imageJob
	burst         int
	throttleUntil map[string]time.Time
	closed        bool
}

// 只有获准联网的句柄才进队。离线句柄始终走发布记录复核，不能借在线共享任务读图。
func (s *Service) scheduledImage(ctx context.Context, source, resource string, priority imagePriority, load imageLoad) ([]byte, string, error) {
	if err := ctx.Err(); err != nil {
		return nil, "", err
	}
	// 登记和禁源互斥，避免关停后立即重开时旧排队任务重新获得许可。网络等待不持锁。
	s.store.settingsMu.RLock()
	if s.store.settings.DisabledSources[source] {
		s.store.settingsMu.RUnlock()
		// 书架仍可复用本机封面；正文只能走已发布的离线句柄。
		if priority == imageCover {
			if hit, ok := s.cachedCover(resource); ok {
				return hit.data, hit.contentType, nil
			}
		}
		return nil, "", context.Canceled
	}
	if hit, ok := s.readMemCache(resource); ok {
		s.store.settingsMu.RUnlock()
		return hit.data, hit.contentType, nil
	}
	q := &s.images
	q.mu.Lock()
	s.store.settingsMu.RUnlock()
	if q.closed || ctx.Err() != nil {
		q.mu.Unlock()
		return nil, "", context.Canceled
	}
	j := q.joinLocked(imageKey{source, resource}, priority, load)
	s.dispatchImagesLocked()
	q.mu.Unlock()

	select {
	case <-ctx.Done():
		q.mu.Lock()
		j.waiters[priority]--
		if j.priority() == imagePriorityCount && j.ctx.Err() == nil {
			j.finish(memCachedImage{}, context.Canceled)
			if i := slices.Index(q.queue, j); i >= 0 {
				q.queue = slices.Delete(q.queue, i, i+1)
			}
		}
		s.dispatchImagesLocked()
		q.mu.Unlock()
		return nil, "", ctx.Err()
	case <-j.done:
		if err := ctx.Err(); err != nil {
			return nil, "", err
		}
		return j.result.data, j.result.contentType, j.err
	}
}

func (q *imageScheduler) joinLocked(key imageKey, p imagePriority, load imageLoad) *imageJob {
	if j := q.active[key]; j != nil && j.ctx.Err() == nil {
		j.waiters[p]++
		if p == imageVisible && j.promote != nil {
			close(j.promote) // 同步提升仍在主机额度队列中的同页请求。
			j.promote = nil
		}
		return j
	}
	for _, j := range q.queue {
		if j.key == key {
			j.waiters[p]++
			return j
		}
	}
	ctx, cancel := context.WithCancel(context.Background())
	j := &imageJob{key: key, ctx: ctx, cancel: cancel, load: load, done: make(chan struct{})}
	j.waiters[p]++
	q.queue = append(q.queue, j)
	return j
}

func (q *imageScheduler) nextLocked(pressure bool) int {
	background := 0
	var speculative [imageSlots]string
	n := 0
	for _, j := range q.active {
		// 共享提升不能腾出另一份后台额度，否则读者离开时后台会挤占前台保留位。
		if j.waiters[imageDownload]+j.waiters[imagePrefetch]+j.waiters[imageCover] > 0 {
			background++
		}
		if j.waiters[imagePrefetch]+j.waiters[imageCover] > 0 {
			speculative[n] = j.key.source
			n++
		}
	}
	now := time.Now()
	first, best := -1, -1
	for i, j := range q.queue {
		p := j.priority()
		// 最后一个消费者刚离开时，旧传输可能仍在退出，不能并行重发同一资源。
		if q.active[j.key] != nil || p != imageVisible && background >= imageBackgroundSlots {
			continue
		}
		// 压缩图接近预算时只留一路预热；限流退让只约束受影响的来源。
		if n > 0 && (p == imagePrefetch || p == imageCover) {
			if pressure || now.Before(q.throttleUntil[j.key.source]) && slices.Contains(speculative[:n], j.key.source) {
				continue
			}
		}
		if first < 0 {
			first = i
		}
		if best < 0 || p < q.queue[best].priority() {
			best = i
		}
		if p == imageVisible || q.burst >= imagePriorityBurst {
			break
		}
	}
	if best != first {
		q.burst++
	} else if best >= 0 {
		q.burst = 0
	}
	return best
}

func (s *Service) dispatchImagesLocked() {
	q := &s.images
	for !q.closed && len(q.queue) > 0 && len(q.active) < imageSlots {
		s.memCacheMu.Lock()
		pressure := s.memCacheBytes >= maxMemCacheBytes*3/4
		s.memCacheMu.Unlock()
		i := q.nextLocked(pressure)
		if i < 0 {
			return
		}
		j := q.queue[i]
		q.queue = slices.Delete(q.queue, i, i+1)
		if q.active == nil {
			q.active = make(map[imageKey]*imageJob)
		}
		q.active[j.key] = j
		promote := make(chan struct{})
		if j.priority() == imageVisible {
			close(promote)
		} else {
			j.promote = promote
		}
		go s.runImage(j, httpclient.WithReaderPriority(j.ctx, promote))
	}
}

func (s *Service) runImage(j *imageJob, ctx context.Context) {
	result, err := s.loadImage(ctx, j)
	q := &s.images
	q.mu.Lock()
	defer q.mu.Unlock()
	delete(q.active, j.key)
	// 纯下载只写磁盘，不用整章冷图挤掉当前屏；加入正文或预取的同页仍可复用。
	if j.ctx.Err() == nil && err == nil && j.priority() != imageDownload {
		s.writeMemCache(j.key.resource, result.data, result.contentType)
	}
	if httpclient.RetryableImageError(err) && j.ctx.Err() == nil {
		if q.throttleUntil == nil {
			q.throttleUntil = make(map[string]time.Time)
		}
		q.throttleUntil[j.key.source] = time.Now().Add(5 * time.Second)
	}
	j.finish(result, err)
	s.dispatchImagesLocked()
}

func (s *Service) loadImage(ctx context.Context, j *imageJob) (memCachedImage, error) {
	key := j.key.resource
	// 排队期间可能已有传输填好缓存；磁盘只由一个消费者读取，不受网络时限影响。
	if hit, ok := s.readMemCache(key); ok {
		return hit, nil
	}
	if disk, ok := s.store.ReadDiskCache(key); ok {
		return memCachedImage{data: disk, contentType: http.DetectContentType(disk)}, nil
	}
	if s.store.IsSourceDisabled(j.key.source) || ctx.Err() != nil {
		return memCachedImage{}, context.Canceled
	}
	timeout := 25 * time.Second
	if strings.HasPrefix(key, "cover::") {
		timeout = 15 * time.Second
	}
	ctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	data, ct, err := j.load(ctx)
	if err != nil {
		return memCachedImage{}, err
	}
	if s.store.IsSourceDisabled(j.key.source) {
		return memCachedImage{}, context.Canceled
	}
	if err := ctx.Err(); err != nil {
		return memCachedImage{}, err
	}
	if ct == "" {
		ct = http.DetectContentType(data)
	}
	s.store.WriteDiskCache(key, data)
	return memCachedImage{data: data, contentType: ct}, nil
}

func (q *imageScheduler) cancelSource(source string) {
	q.mu.Lock()
	defer q.mu.Unlock()
	delete(q.throttleUntil, source)
	q.cancelLocked(source)
}

func (q *imageScheduler) cancelLocked(source string) {
	cancel := func(j *imageJob) bool {
		if q.closed || j.key.source == source {
			j.finish(memCachedImage{}, context.Canceled)
			return true
		}
		return false
	}
	q.queue = slices.DeleteFunc(q.queue, cancel)
	for _, j := range q.active {
		cancel(j)
	}
}

func (q *imageScheduler) close() {
	q.mu.Lock()
	defer q.mu.Unlock()
	q.closed = true
	q.cancelLocked("")
}
