package mobilecore

import (
	"bytes"
	"errors"
	"os"
	"path/filepath"
	"testing"

	"jovecomic/internal/sources"
)

func readerTestCommit(r readerResult, index int, seq uint64) readerCommit {
	m := r.Manifest
	return readerCommit{ReaderID: r.ReaderID, Seq: seq, ManifestRevision: m.Revision, Anchor: ReadingAnchor{
		SchemaVersion: 2, BookKey: m.BookKey, BookID: m.BookID, SourceID: m.SourceID,
		ChapterID: m.ChapterID, ChapterTitle: m.ChapterTitle, EditionKey: m.EditionKey, ChapterKey: m.ChapterKey,
		ManifestRevision: m.Revision, ImageID: m.Pages[index].ImageID, ImageIndex: index, TotalInChapter: len(m.Pages),
		ReadingMode: "webtoon", Direction: "vertical", RelativeOffset: .62, ViewportAnchor: .5,
	}}
}

func readerTestServe(t *testing.T, s *Service, r readerResult, index int) {
	t.Helper()
	data, _, err := s.readerImage(t.Context(), r.ReaderID, r.Manifest.Pages[index].ImageToken)
	if err != nil || len(data) == 0 {
		t.Fatalf("图片未成功交付到阅读会话：%v", err)
	}
}

func readerTestRecord(t *testing.T, path string) []byte {
	t.Helper()
	data, err := os.ReadFile(path)
	baselineCheck(t, err)
	return data
}

func TestReaderLegacyConfirmAndReadGuard(t *testing.T) {
	s, a, _, _ := offlineReadFixture(t, 1)
	d, ok := s.OfflineDetail(a.SourceID, a.BookID, "")
	if !ok {
		t.Fatal("缺少旧版副本")
	}
	root := s.store.Root()
	path := filepath.Join(root, "progress", StableHash(a.BookKey)+".json")
	history := filepath.Join(root, "history.json")
	original, index := readerTestRecord(t, path), readerTestRecord(t, history)
	q := readerTestOpen(d, 0, 1)
	q.Resume = true
	r := readerTestStart(t, s, q)
	if r.AnchorStatus != "confirm" || r.Anchor == nil || r.Anchor.RelativeOffset != .62 || r.Anchor.ImageIndex != 0 {
		t.Fatal("旧版顺序页号不可自动恢复或丢掉原位置")
	}
	mark := catalogCommand(d, "autoRead", d.Chapters[0])
	for _, id := range []string{"", r.ReaderID, "unknown"} {
		mark.ReaderID = id
		if !errors.Is(s.changeChapters(mark), errLibraryConflict) {
			t.Fatal("试读期间自动读标写入成功")
		}
	}
	c := readerTestCommit(r, 0, 1)
	c.Confirm = true
	if !errors.Is(s.commitReader(c), errLibraryConflict) {
		t.Fatal("未交付图片就确认了位置")
	}
	readerTestServe(t, s, r, 0)
	c.Confirm = false
	if !errors.Is(s.commitReader(c), errLibraryConflict) || !errors.Is(s.store.SaveProgress(a, "覆盖", "", ""), errLibraryConflict) {
		t.Fatal("未确认的旧进度被覆盖")
	}
	s.closeReader(r.ReaderID)
	if !bytes.Equal(original, readerTestRecord(t, path)) || !bytes.Equal(index, readerTestRecord(t, history)) {
		t.Fatal("试读退出改写了位置或历史")
	}
	q.OpenSeq++
	r = readerTestStart(t, s, q)
	readerTestServe(t, s, r, 1)
	c = readerTestCommit(r, 1, 1)
	c.Confirm = true
	wrong := c
	wrong.Anchor.ImageID = r.Manifest.Pages[2].ImageID
	if !errors.Is(s.commitReader(wrong), errLibraryConflict) {
		t.Fatal("确认未绑定具体页")
	}
	baselineCheck(t, s.commitReader(c))
	baselineCheck(t, s.commitReader(c))
	mark.ReaderID = r.ReaderID
	if !errors.Is(s.changeChapters(mark), errLibraryConflict) {
		t.Fatal("末图未交付就标为已读")
	}
	readerTestServe(t, s, r, 2)
	baselineCheck(t, s.changeChapters(mark))
	d, ok = s.OfflineDetail(a.SourceID, a.BookID, "")
	if !ok || d.Anchor.SchemaVersion != 2 || d.Anchor.ManifestRevision != c.ManifestRevision || d.Anchor.ImageIndex != 1 || d.Chapters[0].ReadState != "read" {
		t.Fatal("新版进度、读标或离线续读不一致")
	}
	baselineCheck(t, s.changeChapters(catalogCommand(d, "unread", d.Chapters[0])))
	if !errors.Is(s.changeChapters(mark), errLibraryConflict) {
		t.Fatal("手动未读被旧自动命令覆盖")
	}
	d, ok = s.OfflineDetail(a.SourceID, a.BookID, "")
	if !ok || d.Chapters[0].ReadState != "unread" || d.Anchor.ImageIndex != 1 {
		t.Fatal("手动未读不应清空位置")
	}
	mark.MarkRevision = &d.Chapters[0].MarkRevision
	if !errors.Is(s.changeChapters(mark), errLibraryConflict) {
		t.Fatal("旧阅读器不能借新读标修订重放")
	}
	s.closeReader(r.ReaderID)
	reopened, err := NewService(ServiceOptions{DataDir: root, GeneralSources: []sources.Source{}})
	baselineCheck(t, err)
	defer reopened.Close()
	if !errors.Is(reopened.store.SaveProgress(a, "降级", "", ""), errLibraryConflict) {
		t.Fatal("重开后兼容写可覆盖新版")
	}
	r = readerTestStart(t, reopened, q)
	if r.AnchorStatus != "exact" || r.Anchor.ImageIndex != 1 || r.Anchor.RelativeOffset != .62 {
		t.Fatal("同修订重启未精确恢复")
	}
}

func TestReaderProgressOrderingAndIdentity(t *testing.T) {
	s, _ := newCatalogFixture(t, 2)
	d := fixtureDetail(t, s, true)
	readerTestCopy(t, s, d, 0)
	readerTestCopy(t, s, d, 1)
	r := readerTestStart(t, s, readerTestOpen(d, 0, 1))
	next := readerTestMove(t, s, readerTestWindow(r, 90, 1), "ok")
	readerTestServe(t, s, r, 0)
	readerTestServe(t, s, next, 0)
	c := readerTestCommit(next, 0, 2)
	for _, bad := range []func(*readerCommit){
		func(x *readerCommit) { x.Anchor.RelativeOffset = 1.01 },
		func(x *readerCommit) { x.Anchor.ViewportAnchor = .7 },
		func(x *readerCommit) { x.Anchor.Direction = "rtl" },
		func(x *readerCommit) { x.Anchor.BookKey = "other" },
		func(x *readerCommit) { x.Anchor.ChapterID = "c1" },
		func(x *readerCommit) { x.Anchor.EditionKey = "another" },
		func(x *readerCommit) { x.Anchor.ImageIndex = 1 },
		func(x *readerCommit) { x.Anchor.TotalInChapter++ },
		func(x *readerCommit) { x.Anchor.ManifestRevision = "changed" },
		func(x *readerCommit) { x.ManifestRevision = "changed" },
	} {
		wrong := c
		bad(&wrong)
		if s.commitReader(wrong) == nil {
			t.Fatal("非法锚点写入成功")
		}
	}
	baselineCheck(t, s.commitReader(c))
	if err := s.commitReader(readerTestCommit(r, 0, 1)); !errors.Is(err, errLibraryConflict) {
		t.Fatal("同代旧序号覆盖位置")
	}
	if err := s.commitReader(readerTestCommit(r, 0, 2)); !errors.Is(err, errLibraryConflict) {
		t.Fatal("同序不同内容未拒绝")
	}
	baselineCheck(t, s.commitReader(readerTestCommit(r, 0, 3)))
	newer := readerTestStart(t, s, readerTestOpen(d, 0, 2))
	s.closeReader(r.ReaderID)
	if err := s.commitReader(readerTestCommit(next, 0, 4)); !errors.Is(err, errLibraryConflict) {
		t.Fatal("旧读者覆盖新读者位置")
	}
	if _, _, err := s.readerImage(t.Context(), newer.ReaderID, next.Manifest.Pages[0].ImageToken); !errors.Is(err, errLibraryConflict) {
		t.Fatal("新读者认领了未登记的旧句柄")
	}
	if a, _ := s.store.GetAnchor(d.BookKey); a.ChapterID != "c1" {
		t.Fatal("主动回翻没有更新位置")
	}
	mark := catalogCommand(d, "autoProgress", d.Chapters[0])
	mark.ReaderID = r.ReaderID
	if !errors.Is(s.changeChapters(mark), errLibraryConflict) {
		t.Fatal("旧读者自动读标成功")
	}
	readerTestServe(t, s, newer, 0)
	baselineCheck(t, s.commitReader(readerTestCommit(newer, 0, 1)))
}

func TestReaderRecordProtection(t *testing.T) {
	for _, scenario := range []string{"insertion", "replacement", "shorter", "edition", "corrupt", "unknown"} {
		t.Run(scenario, func(t *testing.T) {
			s, _ := newCatalogFixture(t, 1)
			d := fixtureDetail(t, s, true)
			m := readerTestCopy(t, s, d, 0)
			q := readerTestOpen(d, 0, 1)
			root := s.store.Root()
			path := filepath.Join(root, "progress", StableHash(d.BookKey)+".json")
			a := readerTestCommit(readerTestStart(t, s, q), 0, 1).Anchor
			switch scenario {
			case "insertion":
				a.ManifestRevision = "before-insertion"
				p := m.Pages[0]
				p.Index, p.ImageID, p.FileName = 1, "p002", "0002.png"
				m.Pages = append(m.Pages, p)
				dir := s.downloader.chapterDir(m.BookKey, m.ChapterID)
				baselineCheck(t, os.WriteFile(filepath.Join(dir, p.FileName), makeSamplePNG(t, 3, 45), 0600))
				baselineCheck(t, writeJSONAtomic(s.downloader.manifestPath(m.BookKey, m.ChapterID), m))
			case "replacement":
				a.ManifestRevision = "same-count-but-older"
			case "shorter":
				a.SchemaVersion, a.ManifestRevision = 1, ""
				a.TotalInChapter, a.ImageIndex, a.ImageID = 8, 7, "p008"
			case "edition":
				a.EditionKey = "other"
				a.ChapterKey = chapterIdentity(d.BookKey, a.EditionKey, m.ChapterID)
			case "unknown":
				a.SchemaVersion = 3
			}
			baselineCheck(t, writeJSONAtomic(path, a))
			if scenario == "corrupt" {
				baselineCheck(t, os.WriteFile(path, []byte("{"), 0600))
			}
			original := readerTestRecord(t, path)
			reopened, err := NewService(ServiceOptions{DataDir: root, GeneralSources: []sources.Source{}})
			baselineCheck(t, err)
			defer reopened.Close()
			q.Resume = true
			r, err := reopened.openReader(t.Context(), q)
			baselineCheck(t, err)
			switch scenario {
			case "corrupt", "unknown", "edition":
				if r.AnchorStatus != "protected" || r.Anchor != nil || r.Manifest != nil {
					t.Fatal("无法证明原目标时仍允许猜测跳转")
				}
				if scenario != "edition" {
					q.OpenSeq++
					q.Resume = false
					r = readerTestStart(t, reopened, q)
					readerTestServe(t, reopened, r, 0)
					if r.AnchorStatus != "protected" || reopened.commitReader(readerTestCommit(r, 0, 1)) == nil {
						t.Fatal("明确选章后损坏的旧记录失去保护")
					}
				}
			default:
				if r.AnchorStatus != "confirm" || r.Anchor == nil || r.Anchor.ImageIndex != a.ImageIndex || r.Anchor.RelativeOffset != .62 {
					t.Fatal("换图后未保留原页号与图内位置")
				}
				readerTestServe(t, reopened, r, 0)
				if reopened.commitReader(readerTestCommit(r, 0, 1)) == nil {
					t.Fatal("试读期间写入新位置")
				}
			}
			reopened.closeReader(r.ReaderID)
			if !bytes.Equal(original, readerTestRecord(t, path)) || len(reopened.store.ListHistory()) != 0 {
				t.Fatal("试读改写了原件或历史")
			}
		})
	}
}

func TestReaderCommitAtomicity(t *testing.T) {
	s, _ := newCatalogFixture(t, 1)
	d := fixtureDetail(t, s, true)
	readerTestCopy(t, s, d, 0)
	r := readerTestStart(t, s, readerTestOpen(d, 0, 1))
	readerTestServe(t, s, r, 0)
	path := filepath.Join(s.store.Root(), "progress", StableHash(d.BookKey)+".json")
	baselineCheck(t, os.Mkdir(path, 0700))
	q := readerTestCommit(r, 0, 1)
	if !errors.Is(s.commitReader(q), errLibraryStorage) || len(s.store.ListHistory()) != 0 {
		t.Fatal("主记录失败却更新了进度或历史")
	}
	if _, ok := s.store.GetAnchor(d.BookKey); ok {
		t.Fatal("主记录失败污染内存")
	}
	baselineCheck(t, os.Rename(path, path+".blocked"))
	baselineCheck(t, os.Mkdir(filepath.Join(s.store.Root(), "history.json"), 0700))
	q.Anchor.RelativeOffset = .25
	baselineCheck(t, s.commitReader(q))
	reopened, err := NewLocalStore(s.store.Root())
	baselineCheck(t, err)
	if items := reopened.ListHistory(); len(items) != 1 || items[0].Anchor.RelativeOffset != .25 || items[0].Title != d.Title {
		t.Fatal("主记录落盘、历史失败后重启没有恢复")
	}
}
