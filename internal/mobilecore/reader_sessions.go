package mobilecore

import (
	"context"
	"crypto/rand"
	"slices"
	"strings"
	"sync"
	"time"
)

// 注册表只负责查找与关闭。会话内状态、同书换代、提交及自动读标共用目录书锁；
// 不持注册表锁等书锁，也不持书锁等来源或图片。
type readerSessions struct {
	mu     sync.Mutex
	active map[string]*readerSession
	closed bool
}

type readerSession struct {
	id      string
	book    *catalogBook
	bookKey string
	ctx     context.Context
	cancel  context.CancelFunc
	idle    *time.Timer
	expires time.Time

	detail       MangaDetail
	directory    string // 原始目录修订，不含书签、下载等投影；空表示仅从副本重建。
	localOnly    bool
	anchorStatus string
	windowSeq    uint64
	cancelWindow context.CancelFunc
	lastCommit   readerCommit
	chapters     map[string]*readerChapter
	revisions    map[string]readerRevision
	order        []string
}

// 裁撤逐页句柄后仍须记住原清单和离线发布记录；相同修订不能证明是同一份副本。
type readerRevision struct {
	manifest    string
	publication string
}

type readerChapter struct {
	chapter     ChapterSummary
	manifest    ChapterManifest
	publication string
	served      map[string]bool // 仅登记本窗口令牌，值为本会话是否已成功取回。
	renewed     map[string]bool
	renewing    *readerRenewal
}

type readerRenewal struct {
	done chan struct{}
	err  error
}

func (rs *readerSessions) get(id string) *readerSession {
	rs.mu.Lock()
	defer rs.mu.Unlock()
	return rs.active[id]
}

// 调用方持有书锁。只保留一个同书写者，连尚在等待清单的旧打开也要撤销。
func (s *Service) beginReader(book *catalogBook, key string, seq uint64) (*readerSession, error) {
	rs := &s.readers
	rs.mu.Lock()
	defer rs.mu.Unlock()
	if rs.closed || seq <= book.openSeq {
		return nil, errLibraryConflict
	}
	if rs.active == nil {
		rs.active = make(map[string]*readerSession)
	}
	if old := rs.active[book.readerID]; old != nil {
		rs.remove(old)
	}
	ctx, cancel := context.WithCancel(context.Background())
	r := &readerSession{id: rand.Text(), book: book, bookKey: key, ctx: ctx, cancel: cancel,
		chapters: make(map[string]*readerChapter), revisions: make(map[string]readerRevision)}
	book.openSeq, book.readerID = seq, r.id
	rs.active[r.id] = r
	// 仅到期时检查最近活动，避免已触发的旧回调关掉刚恢复活动的会话。
	r.expires = time.Now().Add(readerIdleTimeout)
	r.idle = time.AfterFunc(readerIdleTimeout, func() {
		book.Lock()
		defer book.Unlock()
		if r.ctx.Err() != nil {
			return
		}
		if remaining := time.Until(r.expires); remaining > 0 {
			r.idle.Reset(remaining)
			return
		}
		s.releaseReader(r)
	})
	return r, nil
}

const readerIdleTimeout = 2 * time.Hour

// 调用方持有注册表锁。取消根上下文同时撤销窗口请求和图片等待者。
func (rs *readerSessions) remove(r *readerSession) {
	delete(rs.active, r.id)
	r.idle.Stop()
	r.cancel()
}

func (rs *readerSessions) stop() {
	rs.mu.Lock()
	rs.closed = true
	active := rs.active
	rs.active = nil
	rs.mu.Unlock()
	// 不持注册表锁等书锁。返回前等已进入临界区的提交结束，避免空闲回调重新启动计时器。
	for _, r := range active {
		r.book.Lock()
		r.idle.Stop()
		r.cancel()
		r.book.Unlock()
	}
}

func (s *Service) closeReader(id string) {
	if r := s.readers.get(id); r != nil {
		r.book.Lock()
		defer r.book.Unlock()
		s.releaseReader(r)
	}
}

func (s *Service) releaseReader(r *readerSession) {
	s.readers.mu.Lock()
	defer s.readers.mu.Unlock()
	if s.readers.active[r.id] == r {
		s.readers.remove(r)
	}
}

func (r *readerSession) active() bool {
	if r.ctx.Err() != nil || r.book.readerID != r.id {
		return false
	}
	r.expires = time.Now().Add(readerIdleTimeout)
	return true
}

// 保留请求上下文里的图片优先级，同时响应会话关闭或同书换代。
func (r *readerSession) request(ctx context.Context) (context.Context, context.CancelFunc) {
	ctx, cancel := context.WithCancel(ctx)
	stop := context.AfterFunc(r.ctx, cancel)
	return ctx, func() { stop(); cancel() }
}

func (s *Service) openReader(ctx context.Context, q readerOpen) (readerResult, error) {
	if !validCatalogBook(q.SourceID, q.BookID) || q.OpenSeq == 0 ||
		strings.TrimSpace(q.EditionKey) == "" || strings.TrimSpace(q.ChapterKey) == "" {
		return readerResult{}, errLibraryInvalid
	}
	key := BookKey(q.SourceID, q.BookID)
	book := s.catalog.book(key)
	book.Lock()
	defer book.Unlock()
	if ctx.Err() != nil {
		return readerResult{}, ctx.Err()
	}
	r, err := s.beginReader(book, key, q.OpenSeq)
	if err != nil {
		return readerResult{}, err
	}
	opened := false
	defer func() {
		if !opened {
			s.releaseReader(r)
		}
	}()
	r.localOnly = q.LocalOnly
	protected := s.store.beginReaderProgress(key)
	local, err := s.loadCatalog(q.SourceID, q.BookID, "")
	if err != nil {
		return readerResult{Status: "damaged", LocalOnly: r.localOnly}, nil
	}
	if local.complete {
		r.directory = catalogRevision(local.detail.Chapters)
	}
	r.detail = s.projectCatalog(local, false)
	if q.CatalogRevision != "" && q.CatalogRevision != r.detail.CatalogRevision {
		return readerResult{}, errLibraryConflict
	}
	ch, ok := r.chapter(q.EditionKey, q.ChapterKey)
	if !ok {
		return readerResult{Status: "unavailable", LocalOnly: r.localOnly}, nil
	}
	a := r.detail.Anchor
	if q.Resume && (protected || a == nil || !sameReaderChapter(a, ch)) {
		// 无可靠的原版和原章，不能按同址或目录第一项猜测，也不发起联网请求。
		return readerResult{Status: "unavailable", LocalOnly: r.localOnly, AnchorStatus: "protected"}, nil
	}
	res, err := s.readerTarget(ctx, r, ch, false)
	if err != nil || res.Status != "ok" {
		res.ReaderID = ""
		return res, err
	}
	if res.Manifest.Offline {
		r.localOnly, res.LocalOnly = true, true
	}
	r.anchorStatus, res.Anchor = readerAnchorStatus(a, *res.Manifest, q.Resume, protected)
	res.AnchorStatus = r.anchorStatus
	opened = true
	return res, nil
}

func (r *readerSession) chapter(edition, key string) (ChapterSummary, bool) {
	for _, ch := range r.detail.Chapters {
		if ch.EditionKey == edition && ch.ChapterKey == key {
			return ch, true
		}
	}
	return ChapterSummary{}, false
}

// 来源目录已是正序。仅跳过其他译本，不能过滤未下载行再找邻章。
// 缺失行可能被 retainMissing 追加在末尾；旧序号落在两章之间时也不可跨过。
func (r *readerSession) neighbors(base ChapterSummary) (prev, next string) {
	if r.directory == "" || base.Missing {
		return "", ""
	}
	var before, after ChapterSummary
	found := false
	for _, ch := range r.detail.Chapters {
		if ch.EditionKey != base.EditionKey {
			continue
		}
		if ch.ChapterKey == base.ChapterKey {
			found = true
		} else if !found {
			before = ch
		} else {
			after = ch
			break
		}
	}
	for _, ch := range r.detail.Chapters {
		if ch.EditionKey != base.EditionKey || !ch.Missing {
			continue
		}
		if before.ChapterKey != "" && ch.Index > before.Index && ch.Index <= base.Index {
			before = ChapterSummary{}
		}
		if after.ChapterKey != "" && ch.Index > base.Index && ch.Index <= after.Index {
			after = ChapterSummary{}
		}
	}
	if !before.Missing {
		prev = before.ChapterKey
	}
	if !after.Missing {
		next = after.ChapterKey
	}
	return prev, next
}

func (s *Service) readerWindow(ctx context.Context, q readerWindow) (readerResult, error) {
	explicit := q.TargetChapterKey != ""
	if q.ReaderID == "" || q.WindowSeq == 0 || q.ChapterKey == "" || q.ManifestRevision == "" ||
		q.First < 0 || q.Last < q.First || q.Direction < -1 || q.Direction > 1 ||
		explicit != (q.TargetEditionKey != "") || explicit && q.Direction != 0 ||
		q.AllowOnline && !explicit && (q.Direction == 0 || !q.NearEdge) {
		return readerResult{}, errLibraryInvalid
	}
	r := s.readers.get(q.ReaderID)
	if r == nil {
		return readerResult{}, errLibraryConflict
	}
	r.book.Lock()
	defer r.book.Unlock()
	base := r.chapters[q.ChapterKey]
	if !r.active() || q.WindowSeq <= r.windowSeq || base == nil || base.manifest.Revision != q.ManifestRevision {
		return readerResult{}, errLibraryConflict
	}
	if q.Last >= len(base.manifest.Pages) {
		return readerResult{}, errLibraryInvalid
	}
	if ctx.Err() != nil {
		return readerResult{}, ctx.Err()
	}
	if r.cancelWindow != nil {
		r.cancelWindow()
	}
	r.windowSeq = q.WindowSeq
	res := readerResult{ReaderID: r.id, WindowSeq: q.WindowSeq, LocalOnly: r.localOnly, Status: "ok"}
	if !explicit && (!q.NearEdge || q.Direction == 0) {
		return res, nil
	}
	if !s.readerDirectoryCurrent(r) {
		return readerResult{}, errLibraryConflict
	}
	edition, key := base.chapter.EditionKey, q.TargetChapterKey
	if !explicit {
		prev, next := r.neighbors(base.chapter)
		key = next
		if q.Direction < 0 {
			key = prev
		}
		if key == "" {
			res.Status = "end"
			return res, nil
		}
	} else if q.TargetEditionKey != edition {
		return readerResult{}, errLibraryConflict
	}
	ch, ok := r.chapter(edition, key)
	if !ok {
		res.Status = "unavailable"
		return res, nil
	}
	return s.readerTarget(ctx, r, ch, q.AllowOnline)
}

func (s *Service) readerDirectoryCurrent(r *readerSession) bool {
	d, ok, err := s.loadDirectory(r.detail.SourceID, r.detail.BookID)
	if err != nil || !ok {
		return err == nil && r.directory == ""
	}
	return r.directory != "" && catalogRevision(d.Chapters) == r.directory
}

// 只保存有限窗口的逐页句柄；裁撤后仍保留见过的修订，防止回翻时拼接另一版。
func (r *readerSession) remember(entry *readerChapter) {
	key := entry.chapter.ChapterKey
	r.chapters[key] = entry
	r.revisions[key] = readerRevision{manifest: entry.manifest.Revision, publication: entry.publication}
	r.order = append(slices.DeleteFunc(r.order, func(k string) bool { return k == key }), key)
	pages := 0
	for i := len(r.order) - 1; i >= 0; i-- {
		pages += len(r.chapters[r.order[i]].manifest.Pages)
		if pages > maxImageTokens && i < len(r.order)-1 {
			for _, old := range r.order[:i+1] {
				delete(r.chapters, old)
			}
			r.order = r.order[i+1:]
			break
		}
	}
}
