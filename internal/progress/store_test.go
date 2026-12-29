package progress

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"jovecomic/internal/store"
)

func samplePosition() Position {
	return Position{ReadingLogEntry: store.ReadingLogEntry{
		Source: "模拟源", MangaTitle: "同名作品", MangaURL: "https://example.test/a",
		ChapterTitle: "第二章", ChapterURL: "https://example.test/a/2", ChapterIndex: 1,
		Version: "all", Page: 8, TotalPages: 12, Time: "2099-01-01T00:00:00Z",
	}, Manifest: strings.Repeat("a", 64), Revision: 900}
}

func openTestStore(t *testing.T, dir string) *Store {
	t.Helper()
	s, err := Open(dir)
	if err != nil {
		t.Fatal(err)
	}
	return s
}

func TestRestartReplayConflictAndReread(t *testing.T) {
	dir := t.TempDir()
	s := openTestStore(t, dir)
	p := samplePosition()
	first, err := s.Save(0, "a", p)
	if err != nil || !first.Applied || first.Conflict || first.Current.Revision != 1 || first.Current.Time == p.Time {
		t.Fatal("首次写入未由服务器分配修订和时间", err)
	}
	if _, err := time.Parse(time.RFC3339, first.Current.Time); err != nil {
		t.Fatal(err)
	}
	s = openTestStore(t, dir)
	replay, err := s.Save(0, "a", p)
	if err != nil || replay.Applied || replay.Conflict || replay.Current != first.Current {
		t.Fatal("重启后没有识别重传", err)
	}
	local := p
	local.ChapterIndex, local.ChapterURL, local.ChapterTitle, local.Page, local.Manifest = 0, "https://example.test/a/1", "第一章", 1, strings.Repeat("b", 64)
	conflict, err := s.Save(0, "b", local)
	if err != nil || conflict.Applied || !conflict.Conflict || conflict.Current != first.Current {
		t.Fatal("离线版本未返回最新位置", err)
	}
	second, err := s.Save(1, "choose-local", local)
	if err != nil || !second.Applied || second.Current.Revision != 2 || second.Current.Page != 1 || second.Current.ChapterIndex != 0 {
		t.Fatal("主动重读未被保留", err)
	}
	s = openTestStore(t, dir)
	late, err := s.Save(0, "a", p)
	if err != nil || late.Applied || late.Conflict || late.Current != second.Current {
		t.Fatal("迟到的重复请求回退了进度", err)
	}
	if _, err := s.Save(2, "a", p); !errors.Is(err, ErrInvalid) {
		t.Error("已用操作号不得作为新修订写入")
	}
}

func TestIdentityAndSnapshots(t *testing.T) {
	s := openTestStore(t, t.TempDir())
	p := samplePosition()
	for _, identity := range [][3]string{
		{"src|1", "url", "all"}, {"src", "1|url", "all"}, {"src", "url", "all"},
		{"src", "url", "translated"}, {"src", "url", "raw"},
	} {
		p.Source, p.MangaURL, p.Version = identity[0], identity[1], identity[2]
		if current, err := s.Get(p.Source, p.MangaURL, p.Version); err != nil || current != nil {
			t.Fatal("串用另一来源、地址或版本的记录", err)
		}
		if result, err := s.Save(0, "1", p); err != nil || !result.Applied {
			t.Fatal(err)
		}
	}
	got, err := s.Get(p.Source, p.MangaURL, p.Version)
	if err != nil || got == nil {
		t.Fatal(err)
	}
	got.Page = 1
	if again, err := s.Get(p.Source, p.MangaURL, p.Version); err != nil || again == nil || again.Page != p.Page {
		t.Error("调用者修改了内部位置")
	}
}

func TestConcurrentWriters(t *testing.T) {
	s := openTestStore(t, t.TempDir())
	var wg sync.WaitGroup
	results := make(chan Result, 12)
	for i := range cap(results) {
		wg.Go(func() {
			p := samplePosition()
			p.Page = i + 1
			result, err := s.Save(0, fmt.Sprint(i), p)
			if err != nil {
				t.Error(err)
			}
			results <- result
		})
	}
	wg.Wait()
	close(results)
	var winner Position
	var applied int
	for result := range results {
		if result.Applied {
			applied++
		}
		if winner.Revision == 0 {
			winner = result.Current
		}
		if result.Conflict == result.Applied || result.Current != winner || winner.Revision != 1 {
			t.Fatal("并发写入未收敛到同一修订")
		}
	}
	if applied != 1 {
		t.Fatalf("同一基础修订成功写入 %d 次", applied)
	}
}

func TestInvalidAndFailedWriteDoNotAdvance(t *testing.T) {
	dir := t.TempDir()
	s := openTestStore(t, dir)
	for _, change := range []func(*Position){
		func(p *Position) { p.Page = 0 }, func(p *Position) { p.TotalPages = p.Page - 1 },
		func(p *Position) { p.Source = "  " }, func(p *Position) { p.Version = "unknown" },
		func(p *Position) { p.ChapterIndex = -1 }, func(p *Position) { p.ChapterURL = "" },
		func(p *Position) { p.Manifest = " " }, func(p *Position) { p.MangaURL = "" },
		func(p *Position) { p.Manifest = strings.Repeat("z", 64) },
	} {
		p := samplePosition()
		change(&p)
		if _, err := s.Save(0, "draft", p); !errors.Is(err, ErrInvalid) {
			t.Error("接受了不合法位置")
		}
	}
	p := samplePosition()
	path := s.path
	s.path = filepath.Join(dir, "blocked") // 将重命名目标设为现有目录，稳定模拟落盘失败。
	if err := os.Mkdir(s.path, 0o700); err != nil {
		t.Fatal(err)
	}
	if _, err := s.Save(0, "draft", p); err == nil {
		t.Fatal("未返回落盘错误")
	}
	s.path = path
	if result, err := s.Save(0, "draft", p); err != nil || !result.Applied || result.Current.Revision != 1 {
		t.Fatal("落盘失败仍占用了修订或操作号", err)
	}
}

func TestCorruptFileNotOverwritten(t *testing.T) {
	for _, data := range []string{"{", "null", `{"wrong":{}}`} {
		dir := t.TempDir()
		path := filepath.Join(dir, "progress.json")
		if err := os.WriteFile(path, []byte(data), 0o600); err != nil {
			t.Fatal(err)
		}
		if s, err := Open(dir); err == nil || s != nil {
			t.Fatal("坏文件不能当作新进度")
		}
		if got, err := os.ReadFile(path); err != nil || string(got) != data {
			t.Fatal("不应覆盖坏文件")
		}
	}
}
