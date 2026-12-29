package mobilecore

import (
	"context"
	"crypto/rand"
	"time"
)

// DownloadSummary 只包含内存中的任务与修订，不读取离线目录或统计磁盘占用。
type DownloadSummary struct {
	Epoch             string         `json:"epoch"`
	Cursor            uint64         `json:"cursor"`
	Active            int            `json:"active"`
	OfflineRevision   uint64         `json:"offlineRevision"`
	Tasks             []DownloadTask `json:"tasks"`
	WaitingForWifi    bool           `json:"waitingForWifi"`
	UnmeteredWifi     bool           `json:"unmeteredWifi"`
	AllowCellularOnce bool           `json:"allowCellularOnce"`
}

func (d *OfflineDownloader) Summary() DownloadSummary {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.summaryLocked()
}

func (d *OfflineDownloader) summaryLocked() DownloadSummary {
	if d.epoch == "" {
		d.epoch = rand.Text() // 仅区分下载器实例，与回环服务的鉴权令牌无关。
	}
	s := DownloadSummary{
		Epoch:           d.epoch,
		Cursor:          d.cursor,
		OfflineRevision: d.offlineRevision,
		Tasks:           make([]DownloadTask, 0, len(d.order)),
	}
	for i := len(d.order) - 1; i >= 0; i-- {
		if j := d.jobs[d.order[i]]; j != nil {
			s.Tasks = append(s.Tasks, j.task)
			if j.task.Status == "queued" || j.task.Status == "downloading" {
				s.Active++
			}
		}
	}
	unmetered := d.effectiveUnmeteredWifiLocked()
	s.UnmeteredWifi = unmetered
	s.AllowCellularOnce = d.allowCellularOnce
	s.WaitingForWifi = s.Active > 0 && d.isWifiOnly() && !unmetered && !d.allowCellularOnce
	return s
}

// WaitSummary 仅在客户端已有当前快照时等待；重连、超时或取消都返回最新快照。
func (d *OfflineDownloader) WaitSummary(ctx context.Context, epoch string, after uint64) DownloadSummary {
	d.mu.Lock()
	if d.closed || epoch == "" || epoch != d.epoch || after != d.cursor {
		defer d.mu.Unlock()
		return d.summaryLocked()
	}
	// 在检查游标的同一临界区订阅，避免判定无变化后错过唤醒。
	if d.changed == nil {
		d.changed = make(chan struct{})
	}
	changed := d.changed
	d.mu.Unlock()

	timer := time.NewTimer(20 * time.Second)
	defer timer.Stop()
	select {
	case <-ctx.Done():
	case <-changed:
	case <-timer.C:
	}
	return d.Summary()
}

// 同一游标的等待者共享一次广播；无人等待时只推进游标，不积压事件。
func (d *OfflineDownloader) notifySummaryLocked() {
	d.cursor++
	if d.changed != nil {
		close(d.changed)
		d.changed = nil
	}
}

// DownloadCounts 在首次书架统计时读取已有清单，之后只复制每本书的章节数。
func (d *OfflineDownloader) DownloadCounts() map[string]int {
	d.indexMu.Lock()
	defer d.indexMu.Unlock()
	if d.offlineIndex == nil {
		d.offlineIndex = make(map[string]map[string]struct{})
		d.walkOfflineChapters(func(_ string, m *offlineChapterManifest) {
			d.indexChapterLocked(m.BookKey, m.ChapterID)
		})
	}
	counts := make(map[string]int, len(d.offlineIndex))
	for key, chapters := range d.offlineIndex {
		counts[key] = len(chapters)
	}
	return counts
}

func (d *OfflineDownloader) indexChapterLocked(bookKey, chapterID string) {
	if d.offlineIndex == nil {
		return // 首次扫描前不建立不完整的索引。
	}
	chapters := d.offlineIndex[bookKey]
	if chapters == nil {
		chapters = make(map[string]struct{})
		d.offlineIndex[bookKey] = chapters
	}
	chapters[chapterID] = struct{}{}
}
