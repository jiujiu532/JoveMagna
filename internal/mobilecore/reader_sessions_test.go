package mobilecore

import (
	"bytes"
	"context"
	"errors"
	"os"
	"path/filepath"
	"testing"
	"testing/synctest"
	"time"

	"jovecomic/internal/sources"
)

func readerTestOpen(d MangaDetail, index int, seq uint64) readerOpen {
	ch := d.Chapters[index]
	return readerOpen{OpenSeq: seq, SourceID: d.SourceID, BookID: d.BookID, EditionKey: ch.EditionKey,
		ChapterKey: ch.ChapterKey, CatalogRevision: d.CatalogRevision}
}

func readerTestWindow(r readerResult, seq uint64, direction int) readerWindow {
	return readerWindow{ReaderID: r.ReaderID, WindowSeq: seq, ChapterKey: r.Manifest.ChapterKey,
		ManifestRevision: r.Manifest.Revision, NearEdge: direction != 0, Direction: direction}
}

func readerTestCopy(t *testing.T, s *Service, d MangaDetail, index int) offlineChapterManifest {
	t.Helper()
	ch := d.Chapters[index]
	addOfflineReadChapter(t, s, d.SourceID, d.BookID, ch.ID, index, makeSamplePNG(t, 3, 45))
	m, ok := s.downloader.LoadOfflineChapter(d.BookKey, ch.ID)
	if !ok {
		t.Fatal("本机夹具未发布")
	}
	m.ChapterTitle, m.EditionKey, m.ChapterKey = ch.Title, ch.EditionKey, ch.ChapterKey
	baselineCheck(t, writeJSONAtomic(s.downloader.manifestPath(d.BookKey, ch.ID), m))
	return m
}

func readerTestStart(t *testing.T, s *Service, q readerOpen) readerResult {
	t.Helper()
	r, err := s.openReader(t.Context(), q)
	if err != nil || r.Status != "ok" || r.ReaderID == "" || r.Manifest == nil || r.Manifest.ChapterKey != q.ChapterKey {
		t.Fatalf("打开阅读器失败：%+v %v", r, err)
	}
	return r
}

func readerTestMove(t *testing.T, s *Service, q readerWindow, status string) readerResult {
	t.Helper()
	r, err := s.readerWindow(t.Context(), q)
	if err != nil || r.Status != status || r.ReaderID != q.ReaderID || r.WindowSeq != q.WindowSeq {
		t.Fatalf("窗口状态应为 %s，实际 %+v %v", status, r, err)
	}
	return r
}

func TestReaderOfflineBoundary(t *testing.T) {
	s, src := newCatalogFixture(t, 5)
	d := fixtureDetail(t, s, true)
	for _, i := range []int{0, 1, 3} {
		readerTestCopy(t, s, d, i)
	}
	counted := &offlineReadSource{baselineSource: src.baselineSource}
	s.generalMap[src.name] = counted
	counted.pageURLs = map[string][]string{"c3": {"third"}, "c5": {"fifth"}}
	q := readerTestOpen(d, 0, 1)
	first := readerTestStart(t, s, q)
	second := readerTestMove(t, s, readerTestWindow(first, 1, 1), "ok")
	back := readerTestMove(t, s, readerTestWindow(second, 2, -1), "ok")
	if !first.LocalOnly || !second.LocalOnly || !back.LocalOnly || first.PreviousKey != "" ||
		first.NextKey != second.Manifest.ChapterKey || second.PreviousKey != first.Manifest.ChapterKey ||
		back.Manifest.ChapterKey != first.Manifest.ChapterKey || !second.Manifest.Offline {
		t.Fatal("离线章节前后邻接或网络许可错误")
	}
	readerTestMove(t, s, readerTestWindow(first, 3, -1), "end")
	for seq := uint64(4); seq < 7; seq++ {
		r := readerTestMove(t, s, readerTestWindow(second, seq, 1), "offlineRequired")
		if !r.LocalOnly || r.Manifest != nil {
			t.Fatal("未确认却越过缺章或签发清单")
		}
	}
	jump := readerTestWindow(first, 7, 0)
	jump.TargetEditionKey, jump.TargetChapterKey = q.EditionKey, d.Chapters[2].ChapterKey
	readerTestMove(t, s, jump, "offlineRequired")
	_, err := s.SetSourceEnabled(d.SourceID, false)
	baselineCheck(t, err)
	jump.AllowOnline, jump.WindowSeq = true, 8
	readerTestMove(t, s, jump, "disabled")
	_, err = s.SetSourceEnabled(d.SourceID, true)
	baselineCheck(t, err)
	readerTestMove(t, s, readerTestWindow(second, 9, 1), "offlineRequired")
	if counted.chapterCalls.Load() != 0 {
		t.Fatal("确认前或禁源时发出了上游请求")
	}
	jump.WindowSeq = 10
	third := readerTestMove(t, s, jump, "ok")
	fourth := readerTestMove(t, s, readerTestWindow(third, 11, 1), "ok")
	fifth := readerTestMove(t, s, readerTestWindow(fourth, 12, 1), "ok")
	if third.LocalOnly || fourth.LocalOnly || fifth.LocalOnly || third.Manifest.Offline || !fourth.Manifest.Offline ||
		third.Manifest.ChapterID != "c3" || fifth.Manifest.ChapterID != "c5" || counted.chapterCalls.Load() != 2 {
		t.Fatal("确认未作用于本会话或经过离线章后再次询问")
	}
	s.closeReader(first.ReaderID)
	s.closeReader(first.ReaderID)
	q.OpenSeq = 2
	again := readerTestStart(t, s, q)
	jump.ReaderID, jump.WindowSeq, jump.AllowOnline = again.ReaderID, 1, false
	readerTestMove(t, s, jump, "offlineRequired")
	if !again.LocalOnly || counted.chapterCalls.Load() != 2 {
		t.Fatal("重开继承了联网许可")
	}
	q = readerTestOpen(d, 2, 3)
	q.LocalOnly = true
	if r, err := s.openReader(t.Context(), q); err != nil || r.Status != "offlineRequired" || r.ReaderID != "" || counted.chapterCalls.Load() != 2 {
		t.Fatal("离线入口未命中时不应自行回源")
	}
}

func TestReaderOrphanCopiesAndDamage(t *testing.T) {
	s, src := newCatalogFixture(t, 3)
	image := makeSamplePNG(t, 2, 30)
	for i, id := range []string{"c1", "c3"} {
		addOfflineReadChapter(t, s, src.name, "book", id, 2*i, image)
	}
	d := fixtureDetail(t, s, false)
	r := readerTestStart(t, s, readerTestOpen(d, 0, 1))
	if r.NextKey != "" || r.PreviousKey != "" {
		t.Fatal("孤立副本不能被视为完整目录")
	}
	readerTestMove(t, s, readerTestWindow(r, 1, 1), "end")
	jump := readerTestWindow(r, 2, 0)
	jump.TargetEditionKey, jump.TargetChapterKey = d.Chapters[1].EditionKey, d.Chapters[1].ChapterKey
	third := readerTestMove(t, s, jump, "ok")
	if third.Manifest.ChapterID != "c3" {
		t.Fatal("孤立副本仍应允许明确选章")
	}
	token := third.Manifest.Pages[0].ImageToken
	// 模拟全局句柄淘汰，不能换到其他副本。
	s.tokenMu.Lock()
	delete(s.imageTokens, token)
	s.tokenMu.Unlock()
	data, _, err := s.readerImage(t.Context(), r.ReaderID, token)
	if err != nil || !bytes.Equal(image, data) {
		t.Fatalf("原版重签失败：%v", err)
	}
	m, _ := s.downloader.LoadOfflineChapter(d.BookKey, "c3")
	m.CompletedAtMs++
	path := s.downloader.manifestPath(d.BookKey, "c3")
	baselineCheck(t, writeJSONAtomic(path, m))
	if _, _, err := s.readerImage(t.Context(), r.ReaderID, token); !errors.Is(err, errLibraryConflict) {
		t.Fatal("旧句柄接受了同名替换副本")
	}
	mark := catalogCommand(d, "autoRead", d.Chapters[1])
	mark.ReaderID = r.ReaderID
	if !errors.Is(s.changeChapters(mark), errLibraryConflict) || !errors.Is(s.commitReader(readerTestCommit(third, 0, 1)), errLibraryConflict) {
		t.Fatal("副本替换后，先前已交付的图仍可用来提交读标或位置")
	}
	// 模拟逐页句柄超出窗口预算：裁撤后回翻仍须绑定原发布记录。
	session := s.readers.get(r.ReaderID)
	session.book.Lock()
	delete(session.chapters, jump.TargetChapterKey)
	session.order = session.order[:1]
	session.book.Unlock()
	jump.WindowSeq++
	if _, err := s.readerWindow(t.Context(), jump); !errors.Is(err, errLibraryConflict) {
		t.Fatal("窗口重新签发了另一份副本")
	}
	m.Pages[0].FileName = "absent.png"
	baselineCheck(t, writeJSONAtomic(path, m))
	jump.WindowSeq++
	jump.AllowOnline = true
	readerTestMove(t, s, jump, "damaged")
	baselineCheck(t, os.WriteFile(path, []byte("{"), 0600))
	jump.WindowSeq++
	readerTestMove(t, s, jump, "damaged")
	if got, _, err := s.readerImage(t.Context(), r.ReaderID, r.Manifest.Pages[0].ImageToken); err != nil || !bytes.Equal(image, got) {
		t.Fatal("邻章损坏不应清空原章")
	}
}

func TestReaderMissingMiddleStopsBothDirections(t *testing.T) {
	s, src := newCatalogFixture(t, 3)
	d := fixtureDetail(t, s, true)
	for i := range d.Chapters {
		readerTestCopy(t, s, d, i)
	}
	// 来源删除中间章后，两条仍在线的目录行变成相邻下标，缺失副本被保留在目录末尾。
	src.chapters = append(src.chapters[:1], src.chapters[2:]...)
	d = fixtureDetail(t, s, true)
	if len(d.Chapters) != 3 || !d.Chapters[2].Missing || d.Chapters[2].ID != "c2" {
		t.Fatal("未构造出保留缺章的目录")
	}
	first := readerTestStart(t, s, readerTestOpen(d, 0, 1))
	readerTestMove(t, s, readerTestWindow(first, 1, 1), "end")
	last := readerTestStart(t, s, readerTestOpen(d, 1, 2))
	readerTestMove(t, s, readerTestWindow(last, 1, -1), "end")
	jump := readerTestWindow(last, 2, 0)
	jump.TargetEditionKey, jump.TargetChapterKey = d.Chapters[2].EditionKey, d.Chapters[2].ChapterKey
	middle := readerTestMove(t, s, jump, "ok")
	if middle.Manifest.ChapterID != "c2" || middle.NextKey != "" || middle.PreviousKey != "" {
		t.Fatal("缺失副本可选读，不能冒充目录邻章")
	}

	// 连续下架两话（仅后一话有离线副本）或前部插章叠加中间删章时，同样不得跳过缺章直连。
	s2, src2 := newCatalogFixture(t, 4)
	d2 := fixtureDetail(t, s2, true)
	readerTestCopy(t, s2, d2, 0)
	readerTestCopy(t, s2, d2, 2)
	readerTestCopy(t, s2, d2, 3)
	src2.chapters = []sources.Chapter{
		{Title: "序章", URL: "c0"},
		src2.chapters[0],
		src2.chapters[3],
	}
	d2 = fixtureDetail(t, s2, true)
	readerTestCopy(t, s2, d2, 0)
	d2 = fixtureDetail(t, s2, false)
	// c0(0) -> c1(1) 应可正常连通；c1(1) <-> c4(2) 之间隔着缺失的 c3，双向都必须停在边界。
	rPrologue := readerTestStart(t, s2, readerTestOpen(d2, 0, 1))
	if rPrologue.NextKey != d2.Chapters[1].ChapterKey {
		t.Fatalf("前部新增序章不应误断正常邻接: got %q want %q", rPrologue.NextKey, d2.Chapters[1].ChapterKey)
	}
	rCh1 := readerTestStart(t, s2, readerTestOpen(d2, 1, 2))
	if rCh1.PreviousKey != d2.Chapters[0].ChapterKey || rCh1.NextKey != "" {
		t.Fatalf("连续下架两话时不应跳过中间 missing 直连后续已下载章: prev=%q next=%q", rCh1.PreviousKey, rCh1.NextKey)
	}
	readerTestMove(t, s2, readerTestWindow(rCh1, 1, 1), "end")
	rCh4 := readerTestStart(t, s2, readerTestOpen(d2, 2, 3))
	if rCh4.PreviousKey != "" {
		t.Fatalf("反向从后续已下载章回翻不应跨过中间 missing: prev=%q", rCh4.PreviousKey)
	}
	readerTestMove(t, s2, readerTestWindow(rCh4, 1, -1), "end")
}

func TestReaderEditionAndDirectoryGuards(t *testing.T) {
	s, src := newCatalogFixture(t, 4)
	src.chapters[1].Title += " [Raw]"
	d := fixtureDetail(t, s, true)
	readerTestCopy(t, s, d, 0)
	readerTestCopy(t, s, d, 2)
	q := readerTestOpen(d, 0, 1)
	q.CatalogRevision = "stale"
	if _, err := s.openReader(t.Context(), q); !errors.Is(err, errLibraryConflict) {
		t.Fatal("过期目录不应取得阅读权")
	}
	r := readerTestStart(t, s, readerTestOpen(d, 0, 2))
	if r.NextKey != d.Chapters[2].ChapterKey {
		t.Fatal("同版邻章错误")
	}
	w := readerTestWindow(r, 1, 0)
	w.TargetChapterKey, w.TargetEditionKey = d.Chapters[1].ChapterKey, d.Chapters[1].EditionKey
	if _, err := s.readerWindow(t.Context(), w); !errors.Is(err, errLibraryConflict) {
		t.Fatal("跨版拼接未拒绝")
	}
	w = readerTestWindow(r, 2, 1)
	readerTestMove(t, s, w, "ok")
	if _, err := s.readerWindow(t.Context(), w); !errors.Is(err, errLibraryConflict) {
		t.Fatal("重复窗口未拒绝")
	}
	w.WindowSeq++
	w.Last = len(r.Manifest.Pages)
	if _, err := s.readerWindow(t.Context(), w); !errors.Is(err, errLibraryInvalid) {
		t.Fatal("窗口范围越界")
	}
	disk, _ := s.store.LoadBookMeta(d.BookKey)
	disk.Chapters[1].Title = "第二话"
	bindChapter(d.BookKey, "source:42", &disk.Chapters[1])
	baselineCheck(t, s.store.SaveBookMeta(disk))
	w.Last = 0
	if _, err := s.readerWindow(t.Context(), w); !errors.Is(err, errLibraryConflict) {
		t.Fatal("目录变更后仍按旧邻接拼接")
	}
}

func TestReaderLateOpenAndWindow(t *testing.T) {
	for _, action := range []string{"open", "cancel", "close", "stop", "refresh"} {
		t.Run(action, func(t *testing.T) {
			s, src := newCatalogFixture(t, 2)
			d := fixtureDetail(t, s, true)
			readerTestCopy(t, s, d, 0)
			late := &lateChapterSource{src.stubSource, make(chan context.Context, 1), make(chan struct{})}
			s.generalMap[src.name] = late
			done := make(chan error, 1)
			var r readerResult
			if action == "open" {
				go func() {
					_, err := s.openReader(t.Context(), readerTestOpen(d, 1, 1))
					done <- err
				}()
			} else {
				r = readerTestStart(t, s, readerTestOpen(d, 0, 1))
				w := readerTestWindow(r, 1, 1)
				w.AllowOnline = true
				go func() { _, err := s.readerWindow(t.Context(), w); done <- err }()
			}
			func() {
				defer close(late.release)
				var started context.Context
				select {
				case started = <-late.started:
				case <-time.After(2 * time.Second):
					t.Fatal("受控清单请求未启动")
				}
				switch action {
				case "open":
					r = readerTestStart(t, s, readerTestOpen(d, 0, 2))
				case "cancel":
					readerTestMove(t, s, readerTestWindow(r, 2, 0), "ok")
				case "close":
					s.closeReader(r.ReaderID)
				case "stop":
					s.readers.stop()
				case "refresh":
					src.chapters[0].Title += " 修订"
					fixtureDetail(t, s, true)
					return
				}
				select {
				case <-started.Done():
				case <-time.After(2 * time.Second):
					t.Fatal("旧窗口未撤回")
				}
			}()
			if err := <-done; !errors.Is(err, errLibraryConflict) {
				t.Fatalf("迟到结果未失效：%v", err)
			}
			if action == "open" {
				s.closeReader(r.ReaderID)
				if _, err := s.openReader(t.Context(), readerTestOpen(d, 0, 1)); !errors.Is(err, errLibraryConflict) {
					t.Fatal("关闭后旧打开顺序重新获得写权")
				}
			}
		})
	}
}

func TestReaderOnlineRenewal(t *testing.T) {
	s, src := newCatalogFixture(t, 2)
	d := fixtureDetail(t, s, true)
	counted := &offlineReadSource{baselineSource: src.baselineSource}
	s.generalMap[src.name] = counted
	guardImages(s, src.stubSource, makeSamplePNG(t, 3, 45))
	src.pageURLs = map[string][]string{"c1": {guardMedia + "a", guardMedia + "b"}}
	r := readerTestStart(t, s, readerTestOpen(d, 0, 1))
	evict := func(index int) string {
		token := r.Manifest.Pages[index].ImageToken
		s.tokenMu.Lock()
		delete(s.imageTokens, token)
		s.tokenMu.Unlock()
		return token
	}
	evict(0)
	readerTestServe(t, s, r, 0)
	if _, _, err := s.readerImage(t.Context(), r.ReaderID, evict(0)); err == nil || counted.chapterCalls.Load() != 2 {
		t.Fatal("重复失效无限次回源重签")
	}
	_, err := s.SetSourceEnabled(d.SourceID, false)
	baselineCheck(t, err)
	token := evict(1)
	if _, _, err := s.readerImage(t.Context(), r.ReaderID, token); err == nil || counted.chapterCalls.Load() != 2 {
		t.Fatal("禁源后仍回源重签")
	}
	_, err = s.SetSourceEnabled(d.SourceID, true)
	baselineCheck(t, err)
	src.pageURLs["c1"][1] = guardMedia + "replacement"
	if data, _, err := s.readerImage(t.Context(), r.ReaderID, token); err == nil || len(data) != 0 || counted.chapterCalls.Load() != 3 {
		t.Fatal("相同页号的新版原图被签给旧读者")
	}
}

type readerRenewSource struct {
	*stubSource
	started chan struct{}
	release chan struct{}
}

func (s *readerRenewSource) GetChapterImages(ctx context.Context, id string) ([]string, error) {
	s.started <- struct{}{}
	select {
	case <-s.release:
		return s.stubSource.GetChapterImages(ctx, id)
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

func TestReaderConcurrentRenewal(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		s, src := newCatalogFixture(t, 1)
		d := fixtureDetail(t, s, true)
		guardImages(s, src.stubSource, makeSamplePNG(t, 3, 45))
		src.pageURLs = map[string][]string{"c1": {guardMedia + "a", guardMedia + "b"}}
		r := readerTestStart(t, s, readerTestOpen(d, 0, 1))
		late := &readerRenewSource{src.stubSource, make(chan struct{}, 3), make(chan struct{})}
		s.generalMap[src.name] = late
		s.tokenMu.Lock()
		clear(s.imageTokens)
		s.tokenOrder = nil
		s.tokenMu.Unlock()
		done := make(chan error, 3)
		for _, index := range []int{0, 0, 1} {
			go func() {
				_, _, err := s.readerImage(t.Context(), r.ReaderID, r.Manifest.Pages[index].ImageToken)
				done <- err
			}()
		}
		synctest.Wait()
		close(late.release)
		for range 3 {
			baselineCheck(t, <-done)
		}
		if len(late.started) != 1 {
			t.Fatal("同一清单并发失效时重复回源")
		}
		s.closeReader(r.ReaderID)
	})
}

func TestReaderCancelsWaitingImage(t *testing.T) {
	s, src := newCatalogFixture(t, 1)
	d := fixtureDetail(t, s, true)
	src.baseURL = "https://jmcomic.invalid"
	src.pageURLs = map[string][]string{"c1": {guardMedia + "one"}}
	started := make(chan struct{})
	release := make(chan struct{})
	defer close(release)
	s.engine.SetJMImageReader(func(ctx context.Context, _ string) ([]byte, error) {
		close(started)
		select {
		case <-ctx.Done():
		case <-release:
		}
		return nil, context.Canceled
	})
	r := readerTestStart(t, s, readerTestOpen(d, 0, 1))
	result := make(chan error, 1)
	go func() {
		_, _, err := s.readerImage(t.Context(), r.ReaderID, r.Manifest.Pages[0].ImageToken)
		result <- err
	}()
	select {
	case <-started:
	case <-time.After(2 * time.Second):
		t.Fatal("图片读取没有启动")
	}
	s.closeReader(r.ReaderID)
	select {
	case err := <-result:
		if err == nil {
			t.Fatal("关闭后仍成功返回旧图")
		}
	case <-time.After(2 * time.Second):
		t.Fatal("关闭未撤销本读者等待")
	}
}

func TestReaderIdleAndStop(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		s, _ := newCatalogFixture(t, 1)
		d := fixtureDetail(t, s, true)
		readerTestCopy(t, s, d, 0)
		r := readerTestStart(t, s, readerTestOpen(d, 0, 1))
		time.Sleep(readerIdleTimeout - time.Minute)
		readerTestServe(t, s, r, 0)
		time.Sleep(2 * time.Minute)
		synctest.Wait()
		if s.readers.get(r.ReaderID) == nil {
			t.Fatal("空闲回调关闭了刚活动过的阅读器")
		}
		time.Sleep(readerIdleTimeout)
		synctest.Wait()
		if s.readers.get(r.ReaderID) != nil || !errors.Is(s.commitReader(readerTestCommit(r, 0, 1)), errLibraryConflict) {
			t.Fatal("失联阅读器仍持有句柄或写权")
		}
		r = readerTestStart(t, s, readerTestOpen(d, 0, 2))
		s.readers.stop()
		s.readers.stop()
		if _, err := s.openReader(t.Context(), readerTestOpen(d, 0, 3)); !errors.Is(err, errLibraryConflict) || s.readers.get(r.ReaderID) != nil {
			t.Fatal("服务关闭后仍保留或签发阅读器")
		}
	})
}

func TestReaderNoNetworkOnDamagedOpen(t *testing.T) {
	s, src := newCatalogFixture(t, 1)
	d := fixtureDetail(t, s, true)
	m := readerTestCopy(t, s, d, 0)
	counted := &offlineReadSource{baselineSource: src.baselineSource}
	s.generalMap[src.name] = counted
	baselineCheck(t, os.WriteFile(filepath.Join(s.downloader.chapterDir(m.BookKey, m.ChapterID), m.Pages[0].FileName), nil, 0600))
	res, err := s.openReader(t.Context(), readerTestOpen(d, 0, 1))
	if err != nil || res.Status != "damaged" || res.ReaderID != "" || counted.chapterCalls.Load() != 0 {
		t.Fatal("损坏的离线起读被当作未下载")
	}
}
