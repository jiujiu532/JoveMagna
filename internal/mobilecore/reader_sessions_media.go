package mobilecore

import (
	"context"
	"errors"
	"slices"
	"strings"
)

// 持书锁进入和返回。只在确定本机没有目标且允许联网时才释放书锁请求来源。
func (s *Service) readerTarget(ctx context.Context, r *readerSession, ch ChapterSummary, allowOnline bool) (readerResult, error) {
	res := readerResult{ReaderID: r.id, WindowSeq: r.windowSeq, LocalOnly: r.localOnly, Status: "ok"}
	d := r.detail
	old := r.chapters[ch.ChapterKey]
	prior := r.revisions[ch.ChapterKey]
	entry := &readerChapter{chapter: ch}
	off, exists, err := s.downloader.readerCopy(d.BookKey, ch)
	if err != nil {
		res.Status = "damaged"
		return res, nil
	}
	if exists {
		entry.publication = off.publicationKey()
		if prior.publication != "" && prior.publication != entry.publication {
			return readerResult{}, errLibraryConflict
		}
		if old != nil && old.publication == entry.publication {
			entry = old
		} else {
			entry.manifest = s.readerOfflineManifest(ch, off, entry.publication)
		}
	} else {
		switch {
		case prior.publication != "" || ch.Downloaded || d.SourceID == LocalSourceID:
			res.Status = "damaged"
		case ch.Missing || r.directory == "":
			res.Status = "unavailable"
		case s.store.IsSourceDisabled(d.SourceID):
			res.Status = "disabled"
		case r.localOnly && !allowOnline:
			res.Status = "offlineRequired"
		}
		if res.Status != "ok" {
			return res, nil
		}
		// 联网授权只作用于本次阅读；在线起读经过离线章不重置许可。
		r.localOnly, res.LocalOnly = false, false
		if old != nil {
			entry = old
		} else {
			request, cancel := r.request(ctx)
			r.cancelWindow = cancel
			r.book.Unlock()
			manifest, fetchErr := s.checkedLiveManifest(request, d.SourceID, d.BookID, ch)
			cancel()
			r.book.Lock()
			if !r.active() || r.windowSeq != res.WindowSeq || !s.readerDirectoryCurrent(r) {
				return readerResult{}, errLibraryConflict
			}
			r.cancelWindow = nil
			if ctx.Err() != nil {
				return readerResult{}, ctx.Err()
			}
			if s.store.IsSourceDisabled(d.SourceID) {
				res.Status = "disabled"
				return res, nil
			}
			if errors.Is(fetchErr, errLibraryConflict) {
				return readerResult{}, errLibraryConflict
			}
			if fetchErr != nil || len(manifest.Pages) == 0 {
				res.Status = "unavailable"
				return res, nil
			}
			entry.manifest = manifest
		}
	}
	if ctx.Err() != nil {
		return readerResult{}, ctx.Err()
	}
	m := entry.manifest
	if strings.TrimSpace(m.Revision) == "" {
		res.Status = "damaged"
		return res, nil
	}
	if prior.manifest != "" && prior.manifest != m.Revision {
		return readerResult{}, errLibraryConflict
	}
	if entry != old {
		entry.served = make(map[string]bool, len(m.Pages))
		for _, page := range m.Pages {
			entry.served[page.ImageToken] = false
		}
	}
	r.remember(entry)
	m.Pages = slices.Clone(m.Pages)
	res.Manifest = &m
	res.PreviousKey, res.NextKey = r.neighbors(ch)
	return res, nil
}

// 快照和页文件状态一起复核，不能在删除副本途中把坏页当成未下载。网络等待不持索引锁。
func (d *OfflineDownloader) readerCopy(key string, ch ChapterSummary) (offlineChapterManifest, bool, error) {
	d.indexMu.Lock()
	defer d.indexMu.Unlock()
	off, exists, err := d.readOfflineChapter(key, ch.ID)
	if err != nil || !exists || !sameOfflineEdition(ch, off.chapterIdentity()) {
		return offlineChapterManifest{}, false, err
	}
	if !offlinePagesPresent(d.chapterDir(key, ch.ID), off.Pages) {
		return offlineChapterManifest{}, false, errLibraryStorage
	}
	return off, true, nil
}

// 调用方持有索引锁，确保自动读标和位置提交复核的是交付正文时的发布记录。
func (d *OfflineDownloader) readerPublicationCurrent(ch *readerChapter) bool {
	off, ok := d.LoadOfflineChapter(ch.manifest.BookKey, ch.chapter.ID)
	return ok && off.publicationKey() == ch.publication
}

// 与通用清单入口使用相同资源键，但只签发已核对的这份发布记录，绝不回落到联网分支。
func (s *Service) readerOfflineManifest(ch ChapterSummary, off offlineChapterManifest, publication string) ChapterManifest {
	m := ChapterManifest{SourceID: off.SourceID, BookID: off.BookID, BookKey: off.BookKey,
		ChapterID: ch.ID, ChapterTitle: off.ChapterTitle, EditionKey: ch.EditionKey, ChapterKey: ch.ChapterKey,
		Revision: off.Revision, Offline: true, Pages: make([]PageEntry, len(off.Pages))}
	for i, p := range off.Pages {
		token := s.registerImageToken(imageTokenTarget{kind: "offline", bookKey: off.BookKey, chapterID: ch.ID,
			fileName: p.FileName, publication: publication, cacheKey: pageResourceKey(off.BookKey, ch, publication, p.Index, p.FileName)})
		m.Pages[i] = PageEntry{ImageID: p.ImageID, Index: p.Index, Width: p.Width, Height: p.Height, ImageToken: token, OfflineReady: true}
	}
	return m
}

// 全局句柄被挤出时，只按同章同修订重签一次。失败仍留在原章，不替换窗口里的页表。
func (s *Service) renewReaderToken(ctx context.Context, r *readerSession, ch *readerChapter, token string) error {
	// 一次在线复核会重签整章。并发取同页或不同页都等这次结果，不重复回源。
	if pending := ch.renewing; pending != nil {
		r.book.Unlock()
		select {
		case <-pending.done:
		case <-ctx.Done():
		case <-r.ctx.Done():
		}
		r.book.Lock()
		if ctx.Err() != nil {
			return ctx.Err()
		}
		if !r.active() || ch != r.chapters[ch.chapter.ChapterKey] || s.store.IsSourceDisabled(ch.manifest.SourceID) {
			return errLibraryConflict
		}
		return pending.err
	}
	if ch.renewed[token] || !s.readerDirectoryCurrent(r) {
		return errLibraryConflict
	}
	if ch.renewed == nil {
		ch.renewed = make(map[string]bool)
	}
	ch.renewed[token] = true
	m := ch.manifest
	if m.Offline {
		off, ok, err := s.downloader.readerCopy(m.BookKey, ch.chapter)
		if err != nil || !ok || off.publicationKey() != ch.publication {
			return errLibraryConflict
		}
		s.readerOfflineManifest(ch.chapter, off, ch.publication)
		return nil
	}
	pending := &readerRenewal{done: make(chan struct{})}
	ch.renewing = pending
	request, cancel := r.request(ctx)
	r.book.Unlock()
	fresh, err := s.checkedLiveManifest(request, m.SourceID, m.BookID, ch.chapter)
	cancel()
	r.book.Lock()
	if err != nil || !r.active() || ch != r.chapters[m.ChapterKey] || !s.readerDirectoryCurrent(r) ||
		fresh.Revision != m.Revision || !slices.Equal(fresh.Pages, m.Pages) || s.store.IsSourceDisabled(m.SourceID) {
		pending.err = errLibraryConflict
	}
	ch.renewing = nil
	close(pending.done)
	return pending.err
}

func (s *Service) readerImage(ctx context.Context, id, token string) ([]byte, string, error) {
	r := s.readers.get(id)
	if r == nil {
		return nil, "", errLibraryConflict
	}
	r.book.Lock()
	defer r.book.Unlock()
	if !r.active() {
		return nil, "", errLibraryConflict
	}
	if ctx.Err() != nil {
		return nil, "", ctx.Err()
	}
	for _, ch := range r.chapters {
		_, ok := ch.served[token]
		if !ok {
			continue
		}
		if !ch.manifest.Offline && (r.localOnly || s.store.IsSourceDisabled(ch.manifest.SourceID)) {
			return nil, "", errLibraryConflict
		}
		s.tokenMu.RLock()
		_, current := s.imageTokens[token]
		s.tokenMu.RUnlock()
		if !current {
			if err := s.renewReaderToken(ctx, r, ch, token); err != nil {
				return nil, "", err
			}
		}
		request, cancel := r.request(ctx)
		r.book.Unlock()
		data, ct, err := s.FetchImageByToken(request, token)
		cancel()
		r.book.Lock()
		if !r.active() || ch != r.chapters[ch.chapter.ChapterKey] ||
			(!ch.manifest.Offline && s.store.IsSourceDisabled(ch.manifest.SourceID)) {
			return nil, "", errLibraryConflict
		}
		if ctx.Err() != nil {
			return nil, "", ctx.Err()
		}
		if err == nil && len(data) > 0 {
			ch.served[token] = true
		}
		return data, ct, err
	}
	return nil, "", errLibraryConflict
}
