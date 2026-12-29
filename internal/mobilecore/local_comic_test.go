package mobilecore

import (
	"archive/zip"
	"bytes"
	"context"
	"encoding/binary"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"jovecomic/internal/sources"
)

type comicTestFile struct {
	name string
	data []byte
}

func comicTestZip(t *testing.T, items ...comicTestFile) []byte {
	t.Helper()
	var buf bytes.Buffer
	w := zip.NewWriter(&buf)
	for _, item := range items {
		e, err := w.Create(item.name)
		baselineCheck(t, err)
		_, err = e.Write(item.data)
		baselineCheck(t, err)
	}
	baselineCheck(t, w.Close())
	return buf.Bytes()
}

func comicTestInput(t *testing.T, svc *Service, body []byte, format string) localComicImport {
	t.Helper()
	dir := filepath.Join(svc.store.Root(), "exchange")
	baselineCheck(t, os.MkdirAll(dir, 0o700))
	id := newComicFileID()
	baselineCheck(t, os.WriteFile(filepath.Join(dir, id), body, 0o600))
	return localComicImport{FileID: id, Format: format, Title: "测试漫画"}
}

func comicTestService(t *testing.T, root string) *Service {
	t.Helper()
	svc, err := NewService(ServiceOptions{DataDir: root, GeneralSources: []sources.Source{}})
	baselineCheck(t, err)
	t.Cleanup(svc.Close)
	return svc
}

func comicTestOutput(t *testing.T, svc *Service, res localComicExported, expected ...[]byte) {
	t.Helper()
	if !validComicFileID(res.FileID) || res.PageCount != len(expected) || res.Title == "" {
		t.Fatalf("交接标识、标题或页数错误 %+v", res)
	}
	archive, err := zip.OpenReader(filepath.Join(svc.store.Root(), "exchange", res.FileID))
	baselineCheck(t, err)
	defer archive.Close()
	if len(archive.File) != len(expected) {
		t.Fatalf("导出实际页数 %d", len(archive.File))
	}
	for i, f := range archive.File {
		if !validComicPath(f.Name) || !strings.HasSuffix(f.Name, ".png") || strings.Count(f.Name, "/") != 1 {
			t.Fatalf("导出路径异常 %s", f.Name)
		}
		r, err := f.Open()
		baselineCheck(t, err)
		data, err := io.ReadAll(r)
		baselineCheck(t, err)
		baselineCheck(t, r.Close())
		if !bytes.Equal(data, expected[i]) {
			t.Fatalf("第 %d 页原图或顺序改变", i+1)
		}
	}
}

func TestLocalComicLoopbackImportReaderRestartExport(t *testing.T) {
	root := t.TempDir()
	server, err := StartServer(ServiceOptions{DataDir: root, GeneralSources: []sources.Source{&stubSource{name: "local", fail: true}}})
	baselineCheck(t, err)
	t.Cleanup(func() {
		if server != nil {
			server.Stop()
		}
	})
	svc := server.Service()
	for _, body := range []string{`{"fileId":"../x","format":"zip"}`, `{"path":"/arbitrary","format":"zip"}`, `{} {}`} {
		var failure map[string]string
		doLoopbackJSON(t, server, http.MethodPost, "/v1/local/import", body, 400, &failure)
		if failure["code"] != "INVALID_TARGET" || failure["error"] == "" {
			t.Fatalf("错误响应需沿用书库契约 %+v", failure)
		}
	}
	if slices.ContainsFunc(svc.ListSources(), func(d SourceDescriptor) bool { return d.ID == "local" }) {
		t.Fatal("本地书不应进入网络来源")
	}
	a, b, c := makeSamplePNG(t, 2, 4), makeSamplePNG(t, 3, 5), makeSamplePNG(t, 7, 11)
	input := comicTestInput(t, svc, comicTestZip(t,
		comicTestFile{"第10章/1.png", c}, comicTestFile{"第2章/p10.png", b},
		comicTestFile{"__MACOSX/._页.png", []byte("忽略")}, comicTestFile{"第2章/p2.png", a}), "cbz")
	svc.downloader.DownloadCounts()
	svc.downloader.Overview(0)
	var result localComicImported
	doLoopbackJSON(t, server, http.MethodPost, "/v1/local/import", input, 200, &result)
	if result.Duplicate || result.BookKey != BookKey("local", result.BookID) || result.ChapterCount != 2 || result.PageCount != 3 || result.Title != input.Title {
		t.Fatalf("导入结果 %+v", result)
	}
	if entries := svc.ListShelfWithStats(); len(entries) != 1 || entries[0].DownloadedChapters != 2 || entries[0].BookKey != result.BookKey {
		t.Fatalf("书架未及时更新 %+v", entries)
	}
	var list struct {
		Items []exportableComic `json:"items"`
	}
	doLoopbackJSON(t, server, http.MethodGet, "/v1/local/books", nil, 200, &list)
	if len(list.Items) != 1 || list.Items[0].SourceID != "local" || len(list.Items[0].Chapters) != 2 || list.Items[0].Chapters[0].Title != "第2章" {
		t.Fatalf("未列出可导出作品 %+v", list.Items)
	}
	var detail MangaDetail
	doLoopbackJSON(t, server, http.MethodGet, "/v1/detail?source=local&id="+result.BookID, nil, 200, &detail)
	if !detail.InShelf || !detail.FromOffline || detail.Warning != "" || len(detail.Chapters) != 2 || !detail.Chapters[0].Downloaded {
		t.Fatalf("目录投影错误 %+v", detail)
	}
	cover := doLoopbackJSON(t, server, http.MethodGet, "/v1/cover?source=local&id="+result.BookID+"&localOnly=1", nil, 200, nil)
	if !bytes.Equal(a, cover) {
		t.Fatal("第一张原图应作为离线封面")
	}
	var offline struct {
		Detail *MangaDetail `json:"detail"`
	}
	doLoopbackJSON(t, server, http.MethodGet, "/v1/reader/offline?source=local&id="+result.BookID, nil, 200, &offline)
	if offline.Detail == nil || !offline.Detail.FromOffline || len(offline.Detail.Chapters) != 2 {
		t.Fatal("无来源时首章应离线直达")
	}
	first := readerTestStart(t, svc, readerTestOpen(detail, 0, 1))
	if !first.LocalOnly || !first.Manifest.Offline || len(first.Manifest.Pages) != 2 || first.Manifest.Pages[0].Width != 2 {
		t.Fatalf("首章顺序或离线状态错误 %+v", first)
	}
	readerTestServe(t, svc, first, 1)
	baselineCheck(t, svc.commitReader(readerTestCommit(first, 1, 1)))
	next := readerTestMove(t, svc, readerTestWindow(first, 1, 1), "ok")
	if !next.LocalOnly || next.Manifest.Pages[0].Width != 7 {
		t.Fatal("跨章丢失离线模式或页序错误")
	}
	svc.closeReader(first.ReaderID)
	var exported localComicExported
	doLoopbackJSON(t, server, http.MethodPost, "/v1/local/export", localComicExport{BookKey: result.BookKey}, 200, &exported)
	comicTestOutput(t, svc, exported, a, b, c)
	var dup localComicImported
	doLoopbackJSON(t, server, http.MethodPost, "/v1/local/import", localComicImport{FileID: exported.FileID, Title: "改名", Format: "zip"}, 200, &dup)
	if !dup.Duplicate || dup.BookKey != result.BookKey || dup.Title != result.Title {
		t.Fatalf("原图重新打包须复用原书 %+v", dup)
	}
	doLoopbackJSON(t, server, http.MethodPost, "/v1/downloads/action", map[string]string{
		"action": "deleteChapter", "bookKey": result.BookKey, "chapterId": detail.Chapters[0].ID,
	}, 400, nil)
	server.Stop()
	server = nil
	restart := comicTestService(t, root)
	d, ok := restart.OfflineDetail("local", result.BookID, "")
	if !ok || !d.InShelf || d.Anchor == nil || d.Anchor.ImageIndex != 1 || d.Anchor.RelativeOffset != .62 {
		t.Fatalf("重启未恢复位置 %+v", d)
	}
	q := readerTestOpen(d, 0, 1)
	q.Resume = true
	r := readerTestStart(t, restart, q)
	if r.AnchorStatus != "exact" || !r.LocalOnly {
		t.Fatalf("非精确离线续读 %+v", r)
	}
	raw, _, err := restart.readerImage(t.Context(), r.ReaderID, r.Manifest.Pages[1].ImageToken)
	if err != nil || !bytes.Equal(b, raw) {
		t.Fatalf("重启后原图不同 %v", err)
	}
}

func TestLocalComicEPUBSpine(t *testing.T) {
	s := comicTestService(t, t.TempDir())
	a, b, c := makeSamplePNG(t, 7, 1), makeSamplePNG(t, 8, 1), makeSamplePNG(t, 9, 1)
	input := comicTestInput(t, s, comicTestZip(t,
		comicTestFile{"META-INF/container.xml", []byte(`<container xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="Book/p.opf"/></rootfiles></container>`)},
		comicTestFile{"Book/p.opf", []byte(`<package><metadata><dc:title xmlns:dc="dummy">图片书</dc:title></metadata><manifest>
			<item id="pic" href="a.png" media-type="image/png"/>
			<item id="b" href="x/p.xhtml" media-type="application/xhtml+xml"/>
			</manifest><spine><itemref idref="b"/><itemref idref="pic"/></spine></package>`)},
		comicTestFile{"Book/x/p.xhtml", []byte(`<html><body><svg><image xmlns:xlink="dummy" xlink:href="../c.png"/></svg><img src="../b%202.png#id"/></body></html>`)},
		comicTestFile{"Book/a.png", a}, comicTestFile{"Book/b 2.png", b}, comicTestFile{"Book/c.png", c}, comicTestFile{"Book/unused.png", b}), "epub")
	input.Title = ""
	book, err := s.importLocalComic(t.Context(), input)
	baselineCheck(t, err)
	if book.Title != "图片书" || book.PageCount != 3 || book.ChapterCount != 1 {
		t.Fatalf("EPUB 书目或页数错误 %+v", book)
	}
	out, err := s.exportLocalComic(t.Context(), localComicExport{BookKey: book.BookKey})
	baselineCheck(t, err)
	comicTestOutput(t, s, out, c, b, a)
	for _, href := range []string{"https://example.invalid/page.png", "../../../../file.png", "..%2F..%2F..%2Ffile.png", "file:///page.png", `..\..\file.png`} {
		if name := comicEPUBPath("Book/x/p.xhtml", href); name != "" {
			t.Fatalf("错误接受不安全引用 %s", name)
		}
	}
}

func TestLocalComicExportDownloaded(t *testing.T) {
	s := comicTestService(t, t.TempDir())
	a, b := makeSamplePNG(t, 2, 4), makeSamplePNG(t, 3, 5)
	key := BookKey("offline", "book")
	addOfflineReadChapter(t, s, "offline", "book", "z", 3, b)
	addOfflineReadChapter(t, s, "offline", "book", "a", 1, a)
	m, _ := s.downloader.LoadOfflineChapter(key, "a")
	m.ChapterTitle = `../../:??\a`
	baselineCheck(t, writeJSONAtomic(s.downloader.manifestPath(key, "a"), m))
	list := s.exportableComics()
	if len(list) != 1 || list[0].BookKey != key || len(list[0].Chapters) != 2 {
		t.Fatalf("旧离线作品列表错误 %+v", list)
	}
	if _, err := s.exportLocalComic(t.Context(), localComicExport{BookKey: key, ChapterIDs: []string{"a", "changed"}}); err != errLibraryConflict {
		t.Fatal("离线章节已换，必须重新选择导出范围")
	}
	out, err := s.exportLocalComic(t.Context(), localComicExport{BookKey: key, ChapterIDs: []string{"a", "z"}})
	baselineCheck(t, err)
	comicTestOutput(t, s, out, a, b)
	one, err := s.exportLocalComic(t.Context(), localComicExport{BookKey: key, ChapterID: "z"})
	baselineCheck(t, err)
	comicTestOutput(t, s, one, b)
	if one.FileID == out.FileID || one.ChapterCount != 1 {
		t.Fatalf("单话交接错误 %+v", one)
	}
	if _, err := s.exportLocalComic(t.Context(), localComicExport{BookKey: key, ChapterID: "missing"}); err == nil {
		t.Fatal("未找到单章时不能导出整书")
	}
}

func TestLocalComicRejectBrokenArchiveAndProtectOriginal(t *testing.T) {
	s := comicTestService(t, t.TempDir())
	png := makeSamplePNG(t, 3, 5)
	archive := comicTestZip(t, comicTestFile{"1.png", png})
	original, err := s.importLocalComic(t.Context(), comicTestInput(t, s, archive, "zip"))
	baselineCheck(t, err)
	rev := s.downloader.Summary().OfflineRevision
	badCRC := bytes.Clone(archive)
	central := bytes.Index(badCRC, []byte("PK\x01\x02"))
	badCRC[central+16] ^= 1
	tooBig := bytes.Clone(archive)
	binary.LittleEndian.PutUint32(tooBig[central+24:], comicMaxPage+1)
	tooMany := bytes.Clone(archive)
	end := bytes.LastIndex(tooMany, []byte("PK\x05\x06"))
	binary.LittleEndian.PutUint16(tooMany[end+8:], 0xffff)
	binary.LittleEndian.PutUint16(tooMany[end+10:], 0xffff)
	var linked bytes.Buffer
	w := zip.NewWriter(&linked)
	header := zip.FileHeader{Name: "link.png"}
	header.SetMode(os.ModeSymlink | 0o777)
	link, err := w.CreateHeader(&header)
	baselineCheck(t, err)
	_, err = link.Write(png)
	baselineCheck(t, err)
	baselineCheck(t, w.Close())
	for _, bad := range [][]byte{
		[]byte("bad"), badCRC, tooBig, tooMany, linked.Bytes(),
		comicTestZip(t, comicTestFile{"../1.png", png}), comicTestZip(t, comicTestFile{"C:/1.png", png}),
		comicTestZip(t, comicTestFile{`a\b.png`, png}), comicTestZip(t, comicTestFile{"1.png", png}, comicTestFile{"1.png", png}),
		comicTestZip(t, comicTestFile{"1.png", png}, comicTestFile{"2.png", []byte("broken")}),
	} {
		if _, err := s.importLocalComic(t.Context(), comicTestInput(t, s, bad, "zip")); err == nil {
			t.Fatal("意外接受坏包")
		}
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := s.importLocalComic(ctx, comicTestInput(t, s, archive, "zip")); err == nil {
		t.Fatal("取消后仍能发布")
	}
	detail, ok := s.OfflineDetail("local", original.BookID, "")
	if !ok || s.downloader.Summary().OfflineRevision != rev || len(s.store.ListShelf()) != 1 {
		t.Fatal("失败影响原书")
	}
	ch := detail.Chapters[0]
	ch.ReadState = "read"
	marks := chapterMarks{SchemaVersion: 1, BookKey: detail.BookKey, Revision: 2, Entries: map[string]ChapterSummary{ch.ChapterKey: ch}}
	baselineCheck(t, writeJSONAtomic(s.marksPath(detail.BookKey), marks))
	for _, dry := range []bool{true, false} {
		clean, err := s.CleanupReadChapters(readCleanupRequest{DryRun: dry})
		if err != nil || clean.CandidateChapters != 0 {
			t.Fatalf("读后清理未保护本地书 %+v %v", clean, err)
		}
	}
	if s.downloader.RepairChapter(original.BookKey, ch.ID) == nil {
		t.Fatal("不能将本地原件交给联网修复")
	}
	if s.downloader.DeleteChapter(original.BookKey, ch.ID) == nil {
		t.Fatal("误删本地书章节")
	}
	if _, ok := s.OfflineDetail("local", original.BookID, ""); !ok {
		t.Fatal("原书无法续读")
	}
}

func TestLocalComicRestoreOriginal(t *testing.T) {
	s := comicTestService(t, t.TempDir())
	a, b := makeSamplePNG(t, 3, 7), makeSamplePNG(t, 4, 9)
	input := comicTestInput(t, s, comicTestZip(t, comicTestFile{"1/p.png", a}, comicTestFile{"2/p.png", b}), "cbz")
	book, err := s.importLocalComic(t.Context(), input)
	baselineCheck(t, err)
	revision := s.downloader.Summary().OfflineRevision
	detail, ok := s.OfflineDetail("local", book.BookID, "")
	if !ok {
		t.Fatal("首次导入缺少书目")
	}
	first, second := detail.Chapters[0], detail.Chapters[1]
	first.ReadState = "read"
	baselineCheck(t, writeJSONAtomic(s.marksPath(book.BookKey), chapterMarks{SchemaVersion: 1, BookKey: book.BookKey, Revision: 3, Entries: map[string]ChapterSummary{first.ChapterKey: first}}))
	m, _ := s.downloader.LoadOfflineChapter(book.BookKey, first.ID)
	baselineCheck(t, os.WriteFile(filepath.Join(s.downloader.chapterDir(book.BookKey, first.ID), m.Pages[0].FileName), []byte("bad"), 0o600))
	path := s.downloader.manifestPath(book.BookKey, second.ID)
	baselineCheck(t, os.Rename(path, path+".missing"))
	input.Title = "重新命名的文件"
	fixed, err := s.importLocalComic(t.Context(), input)
	baselineCheck(t, err)
	if !fixed.Repaired || fixed.BookKey != book.BookKey || fixed.Title != book.Title || s.downloader.Summary().OfflineRevision <= revision {
		t.Fatalf("未修复原件或覆盖原书名 %+v", fixed)
	}
	marks, err := s.readMarks(book.BookKey)
	baselineCheck(t, err)
	if marks.Entries[first.ChapterKey].ReadState != "read" {
		t.Fatal("重新导入丢失原读标")
	}
	out, err := s.exportLocalComic(t.Context(), localComicExport{BookKey: book.BookKey})
	baselineCheck(t, err)
	comicTestOutput(t, s, out, a, b)
	again, err := s.importLocalComic(t.Context(), input)
	baselineCheck(t, err)
	if !again.Duplicate || again.Repaired {
		t.Fatalf("完好副本不应被修复 %+v", again)
	}
}

func TestLocalComicCleanInterruptedTransfer(t *testing.T) {
	root := t.TempDir()
	stale := []string{"downloads/.local-17238.staging", "exchange/.jove-137.part", "exchange/" + newComicFileID()}
	kept := []string{"downloads/saved/abc.staging", "downloads/.local-user.staging", "exchange/notes.json"}
	for _, name := range append(stale, kept...) {
		path := filepath.Join(root, name)
		if strings.HasPrefix(name, "downloads/") {
			path = filepath.Join(path, "page.png")
		}
		baselineCheck(t, os.MkdirAll(filepath.Dir(path), 0o700))
		baselineCheck(t, os.WriteFile(path, []byte("sample"), 0o600))
	}
	comicTestService(t, root)
	for _, name := range stale {
		if _, err := os.Lstat(filepath.Join(root, name)); !os.IsNotExist(err) {
			t.Errorf("遗留临时项 %s", name)
		}
	}
	for _, name := range kept {
		_, err := os.Lstat(filepath.Join(root, name))
		baselineCheck(t, err)
	}
}

func TestLocalComicProtectFutureManifest(t *testing.T) {
	s := comicTestService(t, t.TempDir())
	input := comicTestInput(t, s, comicTestZip(t, comicTestFile{"1.png", makeSamplePNG(t, 5, 6)}), "cbz")
	book, err := s.importLocalComic(t.Context(), input)
	baselineCheck(t, err)
	path := s.downloader.manifestPath(book.BookKey, "c00001")
	future := []byte(`{"schemaVersion":99,"fieldFromFuture":true}`)
	baselineCheck(t, os.WriteFile(path, future, 0o600))
	_, err = s.importLocalComic(t.Context(), input)
	data, readErr := os.ReadFile(path)
	if err == nil || readErr != nil || !bytes.Equal(data, future) {
		t.Fatal("重导覆盖了未知版本的清单")
	}
}

func TestLocalComicMissingChapterStaysOffline(t *testing.T) {
	s := comicTestService(t, t.TempDir())
	png := makeSamplePNG(t, 4, 5)
	input := comicTestInput(t, s, comicTestZip(t, comicTestFile{"1/p.png", png}, comicTestFile{"2/p.png", png}), "cbz")
	result, err := s.importLocalComic(t.Context(), input)
	baselineCheck(t, err)
	detail, ok := s.OfflineDetail("local", result.BookID, "")
	if !ok {
		t.Fatal("本地书首次打开失败")
	}
	path := s.downloader.manifestPath(result.BookKey, detail.Chapters[1].ID)
	baselineCheck(t, os.Rename(path, path+".missing"))
	updated, err := s.GetDetail(t.Context(), "local", result.BookID)
	baselineCheck(t, err)
	first := readerTestStart(t, s, readerTestOpen(updated, 0, 1))
	q := readerTestWindow(first, 1, 1)
	q.AllowOnline = true
	if next := readerTestMove(t, s, q, "damaged"); !next.LocalOnly {
		t.Fatal("本地书缺章不能触发联网")
	}
	if _, err := s.exportLocalComic(t.Context(), localComicExport{BookKey: result.BookKey, ChapterID: detail.Chapters[1].ID}); err == nil {
		t.Fatal("缺章不应允许导出")
	}
	if _, err := s.exportLocalComic(t.Context(), localComicExport{BookKey: result.BookKey}); err == nil {
		t.Fatal("缺章不应静默导出整书")
	}
}

func TestLocalComicExchangeDirectoryLink(t *testing.T) {
	s := comicTestService(t, t.TempDir())
	dir := filepath.Join(s.store.Root(), "exchange")
	if err := os.Symlink(t.TempDir(), dir); err != nil {
		t.Skipf("当前系统不允许建立目录链接 %v", err)
	}
	if d, err := s.comicExchange(); err == nil {
		d.Close()
		t.Fatal("不应接受交换目录链接")
	}
}

func TestLocalComicExchangeGuardsAndRollback(t *testing.T) {
	root := t.TempDir()
	s := comicTestService(t, root)
	archive := comicTestZip(t, comicTestFile{"1.png", makeSamplePNG(t, 1, 2)})
	input := comicTestInput(t, s, archive, "zip")
	for _, id := range []string{"", "..", "../" + input.FileID, strings.Repeat("A", 32), input.FileID + ".zip", strings.Repeat("z", 32)} {
		if _, err := s.importLocalComic(t.Context(), localComicImport{FileID: id, Format: "zip"}); err == nil {
			t.Fatal("不应接受异常文件标识")
		}
	}
	dir := filepath.Join(root, "exchange")
	for _, link := range []func(string, string) error{os.Symlink, os.Link} {
		id := newComicFileID()
		if err := link(filepath.Join(dir, input.FileID), filepath.Join(dir, id)); err != nil {
			t.Logf("当前系统不支持此链接，跳过该项 %v", err)
			continue
		}
		if _, err := s.importLocalComic(t.Context(), localComicImport{FileID: id, Format: "zip"}); err == nil {
			t.Fatal("不应接受链接文件")
		}
		baselineCheck(t, os.Remove(filepath.Join(dir, id)))
	}
	s.store.shelfReadOnly = true
	if _, err := s.importLocalComic(t.Context(), input); err != errLibraryStorage {
		t.Fatalf("书架提交失败应回滚 %v", err)
	}
	for _, name := range []string{"meta", "downloads"} {
		entries, err := os.ReadDir(filepath.Join(root, name))
		if err != nil || len(entries) != 0 {
			t.Fatalf("残留未提交书目 %s %+v %v", name, entries, err)
		}
	}
}
