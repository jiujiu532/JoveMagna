package mobilecore

import (
	"bytes"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"sync"
	"testing"
	"time"

	"jovecomic/internal/sources"
)

func migrationCatalogFixture(t *testing.T, s *Service, id string, names ...string) MangaDetail {
	t.Helper()
	d := MangaDetail{BookID: id, SourceID: "fixture", BookKey: BookKey("fixture", id), Title: "作品" + id, DefaultMode: "webtoon"}
	for i, name := range names {
		d.Chapters = append(d.Chapters, ChapterSummary{ID: fmt.Sprintf("%s/c%d", id, i+1), Title: name, Index: i})
	}
	bindChapters(d.BookKey, "fixture", d.Chapters)
	baselineCheck(t, s.store.SaveBookMeta(d))
	return d
}

func migrationAddShelf(t *testing.T, s *Service, d MangaDetail, categories ...string) {
	t.Helper()
	baselineCheck(t, s.store.UpsertShelf(ShelfEntry{SourceID: d.SourceID, BookID: d.BookID, Title: d.Title, Categories: categories}))
}

func migrationPendingFixture(t *testing.T, s *Service) string {
	t.Helper()
	migrationInput(t, s, []byte(`{"mangas":[{"manga":{"title":"测试","source":47,"url":"/s"},"categories":["旧书","完结"],"chapters":[
		{"name":"Chapter 1","bookmark":true}, {"name":"第03話","read":true,"bookmark":true},
		{"name":"第4话","read":true}, {"name":"第5话 [甲汉化组]","read":true}, {"name":"番外 6","read":true},
		{"name":"第7话","read":true}, {"name":"第07话","read":true}, {"name":"第8话","read":true},
		{"name":"第9话","read":true,"scanlator":"其他译组"}, {"name":"第10话","read":true},
		{"name":"第11话","read":true}, {"name":"第12话","read":true}, {"name":"第13话","read":true,"bookmark":true}
	]}]}`))
	preview, err := s.previewMigration(migrationTestID)
	baselineCheck(t, err)
	_, err = s.applyMigration(preview.PreviewID)
	baselineCheck(t, err)
	return preview.Items[0].ID
}

func TestMigrationMatchAndMergeHTTP(t *testing.T) {
	s, src := newCatalogFixture(t, 0)
	id := migrationPendingFixture(t, s)
	d := migrationCatalogFixture(t, s, "book", "第1话", "第2话", "第3话", "第4话", "第04话", "第5话 [乙汉化组]", "番外 6", "第7话", "第9话", "第10话", "第11话", "第12话", "第13话")
	migrationAddShelf(t, s, d, "本机", "旧书")
	d = fixtureDetail(t, s, false)
	baselineCheck(t, s.changeChapters(catalogCommand(d, "unread", d.Chapters[9])))
	baselineCheck(t, s.changeChapters(catalogCommand(d, "autoProgress", d.Chapters[10])))
	baselineCheck(t, s.store.SaveProgress(ReadingAnchor{SourceID: d.SourceID, BookID: d.BookID, ChapterID: d.Chapters[11].ID, ImageID: "img", RelativeOffset: 0.62}, "目标作品", "", ""))
	anchorBefore, ok := s.store.GetAnchor(d.BookKey)
	if !ok {
		t.Fatal("缺少测试续读位置")
	}
	before, err := os.ReadFile(s.marksPath(d.BookKey))
	baselineCheck(t, err)
	snapshot, err := s.librarySummary("")
	baselineCheck(t, err)
	request := fmt.Sprintf(`{"id":%q,"targetBookKey":%q}`, id, d.BookKey)
	var match migrationMatchPreview
	migrationHTTP(t, s, "match", request, 200, &match)
	if match.PreviewID == "" || match.Matched != 6 || match.Read != 2 || match.Bookmarks != 3 || match.Missing != 1 || match.Conflicts != 6 || len(match.Items) != 13 {
		t.Fatalf("匹配计数错误：%+v", match)
	}
	for i, want := range []string{"matched", "matched", "duplicate", "conflict", "conflict", "duplicate", "duplicate", "missing", "conflict", "matched", "matched", "matched", "matched"} {
		if match.Items[i].Status != want {
			t.Fatalf("第 %d 项预期 %s，实际 %+v", i, want, match.Items[i])
		}
	}
	after, err := os.ReadFile(s.marksPath(d.BookKey))
	baselineCheck(t, err)
	if !bytes.Equal(before, after) {
		t.Fatal("预览已写读标")
	}
	confirm := fmt.Sprintf(`{"previewId":%q}`, match.PreviewID)
	migrationHTTP(t, s, "merge", `{"previewId":"other"}`, 409, nil)
	migrationHTTP(t, s, "merge", fmt.Sprintf(`{"previewId":%q,"targetBookKey":"fixture::x"}`, match.PreviewID), 400, nil)
	for range 2 {
		var merged migrationMergeResult
		migrationHTTP(t, s, "merge", confirm, 200, &merged)
		if merged != match.migrationMergeResult {
			t.Fatalf("提交重放计数错误：%+v", merged)
		}
	}
	if _, err := s.librarySummary(snapshot.Revision); !errors.Is(err, errLibraryConflict) {
		t.Fatal("旧书架快照仍可续页")
	}
	if count := s.catalogUnreadCounts()[d.BookKey]; count != 10 {
		t.Fatalf("书架索引未刷新：%d", count)
	}
	afterMerge := fixtureDetail(t, s, false)
	for i, ch := range afterMerge.Chapters {
		if (ch.ReadState == "read") != (i == 2 || i == 12) || ch.Bookmarked != (i == 0 || i == 2 || i == 12) {
			t.Fatalf("第 %d 项串读标或书签：%+v", i, ch)
		}
	}
	if afterMerge.Chapters[10].ReadState != "inProgress" || afterMerge.Chapters[2].MarkRevision != 1 || afterMerge.Anchor == nil || *afterMerge.Anchor != *anchorBefore || src.detailCalls.Load() != 0 {
		t.Fatal("覆盖本机进度、未推进单章修订或访问上游")
	}
	if !errors.Is(s.changeChapters(catalogCommand(d, "autoProgress", d.Chapters[2])), errLibraryConflict) {
		t.Fatal("迁入前的自动读标仍可提交")
	}
	second, err := s.matchMigration(migrationSelection{ID: id, TargetBookKey: d.BookKey})
	baselineCheck(t, err)
	if second.Read != 0 || second.Bookmarks != 0 {
		t.Fatalf("重复匹配产生写入：%+v", second)
	}
	_, err = s.mergeMigration(second.PreviewID)
	baselineCheck(t, err)
	reopened, err := NewService(ServiceOptions{DataDir: s.store.Root(), GeneralSources: []sources.Source{}})
	baselineCheck(t, err)
	defer reopened.Close()
	restored := fixtureDetail(t, reopened, false)
	entry, ok := reopened.store.GetShelfEntry(d.BookKey)
	pending, err := reopened.migrationBooks()
	baselineCheck(t, err)
	if !ok || !slices.Equal(entry.Categories, []string{"本机", "旧书", "完结"}) || !slices.Contains(reopened.store.Settings().ShelfCategories, "完结") ||
		restored.StateRevision != afterMerge.StateRevision || !slices.Equal(restored.Chapters, afterMerge.Chapters) || len(pending) != 1 || pending[0].ID != id || pending[0].Read != 12 {
		t.Fatalf("重启丢失分类、读标、原书或重复提交修改修订：%+v %+v", entry, pending)
	}
}

func TestMigrationLocalSourceAndStalePreview(t *testing.T) {
	s, src := newCatalogFixture(t, 0)
	from := migrationCatalogFixture(t, s, "old", "第1话", "第2话", "第3话")
	to := migrationCatalogFixture(t, s, "new", "第1话", "第2话", "第3话")
	migrationAddShelf(t, s, from, "历史")
	d, err := s.cachedCatalog(from.SourceID, from.BookID)
	baselineCheck(t, err)
	baselineCheck(t, s.changeChapters(catalogCommand(d, "read", d.Chapters[2])))
	req := migrationSelection{FromBookKey: from.BookKey, TargetBookKey: to.BookKey}
	for _, bad := range []migrationSelection{{}, {FromBookKey: from.BookKey, TargetBookKey: from.BookKey},
		{ID: "invalid", FromBookKey: from.BookKey, TargetBookKey: to.BookKey}, {FromBookKey: from.BookKey, TargetBookKey: "fixture::not-cached"},
		{FromBookKey: to.BookKey, TargetBookKey: from.BookKey}} {
		if _, err := s.matchMigration(bad); !errors.Is(err, errLibraryInvalid) {
			t.Fatalf("无效选择通过：%+v %v", bad, err)
		}
	}
	for _, change := range []func(){
		func() {
			current, err := s.cachedCatalog(from.SourceID, from.BookID)
			baselineCheck(t, err)
			baselineCheck(t, s.changeChapters(catalogCommand(current, "bookmark", current.Chapters[0])))
		},
		func() {
			to.Chapters[1].ID = "changed"
			bindChapters(to.BookKey, "fixture", to.Chapters)
			baselineCheck(t, s.store.SaveBookMeta(to))
		},
		func() { migrationAddShelf(t, s, from, "旧藏") },
		func() { s.migrations.matches[len(s.migrations.matches)-1].expiresAt = time.Now().Add(-time.Second) },
	} {
		preview, err := s.matchMigration(req)
		baselineCheck(t, err)
		change()
		if _, err := s.mergeMigration(preview.PreviewID); !errors.Is(err, errLibraryConflict) {
			t.Fatalf("陈旧预览未失效：%v", err)
		}
		if _, err := os.Stat(s.marksPath(to.BookKey)); !os.IsNotExist(err) {
			t.Fatal("过期预览修改目标")
		}
	}
	preview, err := s.matchMigration(req)
	baselineCheck(t, err)
	var wg sync.WaitGroup
	for range 4 {
		wg.Go(func() {
			got, err := s.mergeMigration(preview.PreviewID)
			if err != nil || got.Read != 1 || got.Bookmarks != 1 || got.Matched != 3 {
				t.Errorf("并发重放结果错误：%+v %v", got, err)
			}
		})
	}
	wg.Wait()
	after, err := s.cachedCatalog(to.SourceID, to.BookID)
	baselineCheck(t, err)
	original, err := s.cachedCatalog(from.SourceID, from.BookID)
	baselineCheck(t, err)
	if len(s.store.ListShelf()) != 2 || after.ShelfCategory != "旧藏" || !after.Chapters[0].Bookmarked || after.Chapters[0].ReadState != "unread" ||
		after.Chapters[1].ReadState != "unread" || after.Chapters[2].ReadState != "read" || after.StateRevision != 2 ||
		!original.Chapters[0].Bookmarked || original.Chapters[2].ReadState != "read" || src.detailCalls.Load() != 0 {
		t.Fatalf("换源改动原书、跳读被补齐、读标重复落盘或回源：%+v %+v", original, after)
	}
}

func TestMigrationRejectUnverifiedVolumeAndLanguage(t *testing.T) {
	for _, ch := range []migrationChapter{
		{Title: "Chapter 1", Volume: "2", Read: true},
		{Title: "Chapter 1", Language: "fr", Bookmark: true},
	} {
		var out migrationMatchPreview
		to := migrationCatalog{Detail: MangaDetail{Title: "原作 第1卷", Chapters: []ChapterSummary{{ID: "a", ChapterKey: "k", Title: "第1话"}}}, Marks: chapterMarks{Entries: map[string]ChapterSummary{}}}
		out.compareChapters(migrationBook{Chapters: []migrationChapter{ch}}, &to)
		if out.Conflicts != 1 || len(to.Marks.Entries) != 0 {
			t.Errorf("未核实卷号或语言，不应合并 %+v", out)
		}
	}
}

func TestMigrationEditionPrefixAndDuplicateNumbers(t *testing.T) {
	s, _ := newCatalogFixture(t, 0)
	from := migrationCatalogFixture(t, s, "a", "第1话", "[甲汉化组]第2话", "第3话", "第4话", "第5话 额外内容", "第6话")
	to := migrationCatalogFixture(t, s, "b", "第1话", "[甲汉化组]第1话", "[乙汉化组]第2话", "第3话 Raw", "第4话", "第5话", "第6话")
	migrationAddShelf(t, s, from, "旧书")
	preview, err := s.matchMigration(migrationSelection{FromBookKey: from.BookKey, TargetBookKey: to.BookKey})
	baselineCheck(t, err)
	if preview.Matched != 2 || preview.Conflicts != 4 || preview.Missing != 0 || preview.Items[0].Status != "duplicate" {
		t.Fatalf("重号、标题差异或译本前缀判断错误：%+v", preview)
	}
}

func TestMigrationFailedShelfPublishRollsBack(t *testing.T) {
	s, _ := newCatalogFixture(t, 0)
	id := migrationPendingFixture(t, s)
	d := migrationCatalogFixture(t, s, "book", "第3话")
	preview, err := s.matchMigration(migrationSelection{ID: id, TargetBookKey: d.BookKey})
	baselineCheck(t, err)
	before := s.store.Settings()
	baselineCheck(t, os.Mkdir(filepath.Join(s.store.Root(), "shelf.json"), 0o700))
	if _, err := s.mergeMigration(preview.PreviewID); !errors.Is(err, errLibraryStorage) {
		t.Fatalf("书架发布应失败：%v", err)
	}
	if _, err := os.Stat(s.marksPath(d.BookKey)); !os.IsNotExist(err) || len(s.store.ListShelf()) != 0 || s.store.Settings().Revision != before.Revision {
		t.Fatal("失败后残留读标、分类或书架")
	}
	if _, err := os.Stat(filepath.Join(s.store.Root(), "settings.json")); !os.IsNotExist(err) {
		t.Fatal("未回滚新写入的设置")
	}
}

func TestMigrationTargetRemovedAfterPreview(t *testing.T) {
	s, _ := newCatalogFixture(t, 0)
	id := migrationPendingFixture(t, s)
	d := migrationCatalogFixture(t, s, "book", "第3话")
	preview, err := s.matchMigration(migrationSelection{ID: id, TargetBookKey: d.BookKey})
	baselineCheck(t, err)
	meta := filepath.Join(s.store.Root(), "meta", StableHash(d.BookKey)+".json")
	baselineCheck(t, os.Rename(meta, meta+".held"))
	migrationHTTP(t, s, "merge", fmt.Sprintf(`{"previewId":%q}`, preview.PreviewID), 409, nil)
	if _, err := os.Stat(s.marksPath(d.BookKey)); !os.IsNotExist(err) || len(s.store.ListShelf()) != 0 {
		t.Fatal("缓存已失效的目标仍被合并")
	}
}

func TestMigrationProtectsDamagedFiles(t *testing.T) {
	s, _ := newCatalogFixture(t, 0)
	id := migrationPendingFixture(t, s)
	d := migrationCatalogFixture(t, s, "book", "第3话")
	preview, err := s.matchMigration(migrationSelection{ID: id, TargetBookKey: d.BookKey})
	baselineCheck(t, err)
	invalid := []byte(`{"schemaVersion":99}`)
	baselineCheck(t, writeBytesAtomic(s.marksPath(d.BookKey), invalid))
	if _, err := s.mergeMigration(preview.PreviewID); !errors.Is(err, errLibraryStorage) {
		t.Fatal("受损读标仍允许写入")
	}
	lib := filepath.Join(s.store.Root(), migrationFile)
	baselineCheck(t, writeBytesAtomic(lib, invalid))
	if _, err := s.previewMigration(migrationTestID); !errors.Is(err, errLibraryStorage) {
		t.Fatal("未知待匹配版本仍允许写入")
	}
	for _, path := range []string{lib, s.marksPath(d.BookKey)} {
		raw, err := os.ReadFile(path)
		baselineCheck(t, err)
		if !bytes.Equal(raw, invalid) {
			t.Fatal("未知版原件被改写")
		}
	}
}
