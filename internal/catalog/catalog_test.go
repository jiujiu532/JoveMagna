package catalog

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"sync"
	"testing"

	"jovecomic/internal/sources"
)

func mustOpen(t *testing.T, dir string) *Store {
	t.Helper()
	s, err := Open(dir)
	if err != nil {
		t.Fatal(err)
	}
	return s
}

func mustFind(t *testing.T, s *Store, source, raw string) Entry {
	t.Helper()
	e, ok := s.Find(source, raw)
	if !ok || e.WorkID == "" || e.UpdatedAt.IsZero() {
		t.Fatalf("未找到有效目录项 %s %s", source, raw)
	}
	return e
}

func TestLegacySeedsAndRebuild(t *testing.T) {
	dir := t.TempDir()
	// 只模拟上层传入的旧书架、历史卡片；目录不得主动导入或改写其文件。
	legacy := []byte(`{"items":[
		{"title":"Echo","source":"A","url":"/book?edition=1","group":"旧组","download_history":{"last_chapter":5}},
		{"title":"Echo","source":"A","url":"/book?edition=2"},
		{"title":"Echo","source":"B","url":"/book?edition=1"}],
		"reading_log":[{"source":"A","manga_url":"/book?edition=1","manga_title":"Echo","page":4}]}`)
	path := filepath.Join(dir, "favorites.json")
	if err := os.WriteFile(path, legacy, 0o600); err != nil {
		t.Fatal(err)
	}
	var old struct {
		Items   []sources.MangaCard `json:"items"`
		History []struct {
			Source string `json:"source"`
			Title  string `json:"manga_title"`
			URL    string `json:"manga_url"`
		} `json:"reading_log"`
	}
	if err := json.Unmarshal(legacy, &old); err != nil {
		t.Fatal(err)
	}
	h := old.History[0]
	cards := append(old.Items, sources.MangaCard{Source: h.Source, Title: h.Title, URL: h.URL})
	s := mustOpen(t, dir)
	if got := s.Search("", "", 0); got == nil || len(got) != 0 {
		t.Fatal("空目录应返回空数组，不自动导入旧书架")
	}
	if err := s.Remember(cards); err != nil {
		t.Fatal(err)
	}
	if len(s.Search(" ecHO ", " A ", 0)) != 2 || len(s.Search("", "", -1)) != 3 || len(s.Search("echo", "", 1)) != 1 {
		t.Fatal("同名不同来源或版本被合并，或过滤/上限不符")
	}
	if _, ok := s.Find("B", "/book?edition=2"); ok {
		t.Fatal("查找不可跨来源")
	}
	rebuilt := mustOpen(t, filepath.Join(t.TempDir(), "rebuilt"))
	slices.Reverse(cards)
	if err := rebuilt.Remember(cards); err != nil {
		t.Fatal(err)
	}
	reopened := mustOpen(t, dir)
	seen := make(map[string]bool)
	for _, e := range s.Search("", "", 0) {
		if seen[e.WorkID] || e.WorkID != mustFind(t, rebuilt, e.Source, e.URL).WorkID ||
			!reflect.DeepEqual(e, mustFind(t, reopened, e.Source, e.URL)) {
			t.Fatal("身份冲突、重建依赖导入顺序或重启改变了快照")
		}
		seen[e.WorkID] = true
	}
	if got, err := os.ReadFile(path); err != nil || !bytes.Equal(got, legacy) {
		t.Fatal("旧书架、下载或阅读记录被改动")
	}
}

func TestMoveAndAliasesSurviveRestart(t *testing.T) {
	dir := t.TempDir()
	s := mustOpen(t, dir)
	old := sources.MangaCard{Source: "A", Title: "Echo", URL: "/old", Genres: "Drama", Cover: "/old.jpg"}
	if err := s.Remember([]sources.MangaCard{old}); err != nil {
		t.Fatal(err)
	}
	work := mustFind(t, s, old.Source, old.URL).WorkID
	info := sources.MangaInfo{Source: "A", URL: "/old", MangaID: "42", Description: "简介"}
	chapters := []sources.Chapter{{Title: "第一话", URL: "/1", Date: "2026-12-14"}, {Title: "第一话 Raw", URL: "/raw/1"}}
	if err := s.Detail(info, chapters); err != nil {
		t.Fatal(err)
	}
	chapters[0].Title = "外部修改"
	if err := s.Remember([]sources.MangaCard{{Source: "A", URL: "/new", Title: "暂定名", Cover: "/new.jpg"}}); err != nil {
		t.Fatal(err)
	}
	if len(s.Search("", "A", 0)) != 2 {
		t.Fatal("未经源内 ID 确认就归并新链接")
	}
	info.URL, info.Title, info.Description = "/new", "回声", ""
	if err := s.Detail(info, nil); err != nil {
		t.Fatal(err)
	}
	if err := s.Remember([]sources.MangaCard{old}); err != nil {
		t.Fatal(err)
	}
	info.URL = "/newest"
	if err := s.Detail(info, []sources.Chapter{{URL: "/1"}, {URL: "/raw/1"}}); err != nil {
		t.Fatal(err)
	}
	s = mustOpen(t, dir)
	for _, raw := range []string{"/old", "/new", "/newest"} {
		e := mustFind(t, s, "A", raw)
		if e.WorkID != work || e.SourceID != "42" || e.URL != "/newest" || e.Title != "回声" || e.Cover != "/new.jpg" ||
			e.Genres != "Drama" || e.Info.URL != e.URL || e.Info.Description != "简介" || e.Info.MangaID != "42" ||
			len(e.Chapters) != 2 || e.Chapters[0].Title != "第一话" || e.Chapters[0].Date == "" || e.Chapters[1].Title != "第一话 Raw" {
			t.Fatalf("改址后元数据不完整：%+v", e)
		}
	}
	for _, q := range []string{"", "ECHO", "暂定", "回声"} {
		if got := s.Search(q, "", 0); len(got) != 1 || got[0].WorkID != work {
			t.Fatalf("别名 %q 未唯一定位原作品", q)
		}
	}
	// 重启后旧链接迟到的详情不应反向改址、抹掉现有章节或触发重写。
	before := s.current.Load()
	info.URL, info.Title = old.URL, old.Title
	if err := s.Detail(info, chapters); err != nil || before != s.current.Load() {
		t.Fatal("迟到的旧数据覆盖了最新详情")
	}
	info.URL, info.Title = "/after-restart", "回声"
	if err := s.Detail(info, nil); err != nil || mustFind(t, s, "A", "/old").URL != info.URL {
		t.Fatal("重启后没有重建源内 ID 索引")
	}
}

func TestCardRenameAndPartialRefresh(t *testing.T) {
	dir := t.TempDir()
	s := mustOpen(t, dir)
	card := sources.MangaCard{Source: "A", Title: "初名", URL: "/a", Cover: "/cover"}
	if err := s.Remember([]sources.MangaCard{card}); err != nil {
		t.Fatal(err)
	}
	original := mustFind(t, s, "A", "/a")
	if err := s.Remember([]sources.MangaCard{
		{Source: "A", URL: "/a", Title: "新名"},
		{Source: "A", URL: "/a", Genres: "Drama"},
	}); err != nil {
		t.Fatal(err)
	}
	e := mustFind(t, s, "A", "/a")
	if e.WorkID != original.WorkID || e.Title != "新名" || !slices.Equal(e.Aliases, []string{"初名"}) ||
		e.Cover != card.Cover || e.Info.Genres != "Drama" {
		t.Fatalf("卡片改名或补全丢失元数据：%+v", e)
	}
	for _, raw := range []string{"/a", "/b"} {
		if err := s.Detail(sources.MangaInfo{Source: "A", URL: raw, Title: "初名", MangaID: "unknown"}, nil); err != nil {
			t.Fatal(err)
		}
	}
	s = mustOpen(t, dir)
	if got := s.Search("初名", "", 0); len(got) != 2 || len(s.Search("新名", "", 0)) != 1 {
		t.Fatal("恢复原名时别名未转换，或占位 ID 导致错误合并")
	}
}

func TestConservativeSourceIDAndConflicts(t *testing.T) {
	dir := t.TempDir()
	s := mustOpen(t, dir)
	for _, src := range []string{"A", "B", "Manga18", "Manhwa18CC", "Manhwa18Net"} {
		for n, raw := range []string{"/first/slug", "/other/slug"} {
			id := "slug"
			if src == "A" || src == "B" {
				id = fmt.Sprint(n + 1)
			}
			if err := s.Detail(sources.MangaInfo{Source: src, URL: raw, Title: "同名", MangaID: id}, nil); err != nil {
				t.Fatal(err)
			}
		}
	}
	s = mustOpen(t, dir)
	if len(s.Search("同名", "", 0)) != 10 {
		t.Fatal("标题、不同来源的 ID 或路径末段不应触发归并")
	}
	before := s.Search("", "", 0)
	if err := s.Detail(sources.MangaInfo{Source: "A", URL: "/first/slug", Title: "冲突", MangaID: "2"}, nil); err == nil {
		t.Fatal("不能把已绑定的地址交给另一个作品")
	}
	if !reflect.DeepEqual(before, mustOpen(t, dir).Search("", "", 0)) || !reflect.DeepEqual(before, s.Search("", "", 0)) {
		t.Fatal("ID 冲突不应改变内存或磁盘")
	}
}

func TestSnapshotIsolationAndNoopWrites(t *testing.T) {
	dir := t.TempDir()
	s := mustOpen(t, dir)
	cards := []sources.MangaCard{{Source: "A", URL: "/a", Title: "别名"}, {Source: "B", URL: "/b", Title: "另一本"}}
	if err := s.Remember(cards); err != nil {
		t.Fatal(err)
	}
	info := sources.MangaInfo{Source: "A", URL: "/a", Title: "正名", Genres: "Comedy", Cover: "/cover"}
	chs := []sources.Chapter{{Title: "第一章", URL: "/01"}}
	if err := s.Detail(info, chs); err != nil {
		t.Fatal(err)
	}
	before := mustFind(t, s, "A", "/a")
	if got := s.Search("", "", 1); len(got) != 1 || got[0].WorkID != before.WorkID {
		t.Fatal("空关键词应按最近更新排序")
	}
	mutate := func(e Entry) { e.Chapters[0].Title, e.Aliases[0] = "修改", "修改" }
	mutate(mustFind(t, s, "A", "/a"))
	mutate(s.Search("别名", "", 0)[0])
	if !reflect.DeepEqual(before, mustFind(t, s, "A", "/a")) {
		t.Fatal("返回切片与内部快照共享了底层数组")
	}
	fi, err := os.Stat(s.path)
	if err != nil {
		t.Fatal(err)
	}
	for range 3 {
		if err := s.Remember(cards); err != nil {
			t.Fatal(err)
		}
		if err := s.Detail(info, chs); err != nil {
			t.Fatal(err)
		}
		if err := s.Detail(sources.MangaInfo{Source: "A", URL: "/a", Title: "Unknown"}, []sources.Chapter{}); err != nil {
			t.Fatal(err)
		}
	}
	after, err := os.Stat(s.path)
	if err != nil || !os.SameFile(fi, after) || !fi.ModTime().Equal(after.ModTime()) ||
		!reflect.DeepEqual(before, mustFind(t, s, "A", "/a")) {
		t.Fatal("重复命中或空字段不应刷新时间、重写文件或抹掉已知数据")
	}
}

func TestConcurrentPublication(t *testing.T) {
	dir := t.TempDir()
	s := mustOpen(t, dir)
	initial := sources.MangaInfo{Source: "shared", URL: "/shared", Title: "0"}
	if err := s.Detail(initial, []sources.Chapter{{Title: "0", URL: "/ch"}}); err != nil {
		t.Fatal(err)
	}
	const workers = 8
	start, done := make(chan struct{}), make(chan struct{})
	var readers, writers sync.WaitGroup
	for n := range workers {
		writers.Go(func() {
			<-start
			name := fmt.Sprint(n + 1)
			if err := s.Remember([]sources.MangaCard{
				{Source: name, URL: "/a", Title: "A"}, {Source: name, URL: "/b", Title: "B"},
			}); err != nil {
				t.Error(err)
			}
			info := initial
			info.Title = name
			if err := s.Detail(info, []sources.Chapter{{Title: name, URL: "/ch"}}); err != nil {
				t.Error(err)
			}
		})
		readers.Go(func() {
			<-start
			for {
				if got := len(s.Search("", "", 0)); got%2 != 1 {
					t.Error("读取到了半个写入批次")
					return
				}
				e, ok := s.Find(initial.Source, initial.URL)
				if !ok || len(e.Chapters) != 1 || e.Title != e.Info.Title || e.Title != e.Chapters[0].Title {
					t.Error("并发读取到跨版本的元数据和章节")
					return
				}
				e.Chapters[0].Title = "读者修改"
				select {
				case <-done:
					return
				default:
				}
			}
		})
	}
	close(start)
	writers.Wait()
	close(done)
	readers.Wait()
	got := s.Search("", "", 0)
	if len(got) != 2*workers+1 || len(mustFind(t, s, initial.Source, initial.URL).Aliases) != workers ||
		!reflect.DeepEqual(got, mustOpen(t, dir).Search("", "", 0)) {
		t.Fatal("并发更新丢失或重启后的快照不符")
	}
}
