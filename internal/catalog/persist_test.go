package catalog

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"testing"

	"jovecomic/internal/sources"
)

func TestInvalidInputsPreserveGoodMetadata(t *testing.T) {
	dir := t.TempDir()
	s := mustOpen(t, dir)
	if err := s.Remember(nil); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(s.path); !os.IsNotExist(err) {
		t.Fatal("空批次不应创建目录文件")
	}
	if err := s.Remember([]sources.MangaCard{
		{Title: "没有来源", URL: "/a", Source: " \t"},
		{Title: "没有地址", Source: "A"},
		{Title: " ", URL: "/no-title", Source: "A"},
		{Title: "无效地址", URL: "file:///local", Source: "A"},
		{Title: "含身份", URL: "https://test:private@fixture.invalid/a", Source: "A"},
		{Title: "含身份参数", URL: "https://fixture.invalid/a?Access_Token=private", Source: "A"},
		{Title: " 有效 ", URL: " /valid ", Source: " A ", Cover: "data:image/png;base64,fixture"},
	}); err == nil {
		t.Fatal("混合批次须提示已跳过无效记录")
	}
	before := mustFind(t, s, " A ", " /valid ")
	if len(s.Search("", "", 0)) != 1 || before.Title != "有效" || before.Cover != "" {
		t.Fatal("无效记录影响了同批有效卡片或写入了内嵌图片")
	}
	bad := sources.MangaInfo{Title: "错误详情", Source: "A", URL: "/valid", MangaID: "45"}
	if err := s.Detail(bad, []sources.Chapter{{URL: "/ok"}, {URL: " "}}); err == nil {
		t.Fatal("坏章节列表不能覆盖旧目录")
	}
	if err := s.Detail(sources.MangaInfo{URL: "/valid", Title: "缺来源"}, nil); err == nil {
		t.Fatal("详情需要来源")
	}
	if !reflect.DeepEqual(before, mustFind(t, s, "A", "/valid")) || !reflect.DeepEqual(before, mustFind(t, mustOpen(t, dir), "A", "/valid")) {
		t.Fatal("无效详情留下部分更新")
	}
	raw, err := os.ReadFile(s.path)
	if err != nil || bytes.Contains(raw, []byte("private")) || bytes.Contains(raw, []byte("base64")) {
		t.Fatal("目录文件包含不该持久化的数据")
	}
}

func TestOpenRejectsDamagedFiles(t *testing.T) {
	if s, err := Open("  "); err == nil || s != nil {
		t.Fatal("空路径意外打开了当前目录")
	}
	dir := t.TempDir()
	if err := os.Mkdir(filepath.Join(dir, filename), 0o700); err != nil {
		t.Fatal(err)
	}
	if s, err := Open(dir); err == nil || s != nil {
		t.Fatal("不能把目录当成文件")
	}
	s := mustOpen(t, t.TempDir())
	if err := s.Detail(sources.MangaInfo{Source: "A", URL: "/one", Title: "作品", MangaID: "42"}, nil); err != nil {
		t.Fatal(err)
	}
	one := record{Entry: mustFind(t, s, "A", "/one")}
	two := one
	two.URL, two.Info.URL, two.WorkID = "/two", "/two", workID("A", "/two")
	encode := func(records ...*record) []byte {
		raw, err := json.Marshal(catalogFile{Version: 1, Items: records})
		if err != nil {
			t.Fatal(err)
		}
		return raw
	}
	clash := two
	clash.SourceID, clash.Info.MangaID = "63", "63"
	clash.OldURLs = []string{"/two", "/one"}
	clash.URL, clash.Info.URL = "/three", "/three"
	for name, raw := range map[string][]byte{
		"empty": {}, "truncated": []byte(`{"version":1`), "null": []byte(`null`), "no-items": []byte(`{"version":1}`),
		"future-version": []byte(`{"version":2,"items":[]}`), "trailing": []byte(`{"version":1,"items":[]} {}`),
		"missing-id": []byte(`{"version":1,"items":[{}]}`), "null-item": encode(nil),
		"duplicate-work": encode(&one, &one), "duplicate-source-id": encode(&one, &two), "old-url-collision": encode(&one, &clash),
	} {
		t.Run(name, func(t *testing.T) {
			dir := t.TempDir()
			path := filepath.Join(dir, filename)
			if err := os.WriteFile(path, raw, 0o600); err != nil {
				t.Fatal(err)
			}
			if got, err := Open(dir); err == nil || got != nil {
				t.Fatal("坏文件不可当成空库继续写")
			}
			if after, err := os.ReadFile(path); err != nil || !bytes.Equal(after, raw) {
				t.Fatal("打开失败覆盖了原件")
			}
		})
	}
}

func TestFailedCommitKeepsLastSnapshot(t *testing.T) {
	dir := t.TempDir()
	s := mustOpen(t, dir)
	info := sources.MangaInfo{Title: "旧名", Source: "A", URL: "/old", MangaID: "42"}
	if err := s.Detail(info, []sources.Chapter{{URL: "/ch"}}); err != nil {
		t.Fatal(err)
	}
	before := s.Search("", "", 0)
	// 模拟运行期间目录被外部改坏。写入不得发布未成功持久化的新身份或别名。
	broken := []byte(`{"version":1,`)
	if err := os.WriteFile(s.path, broken, 0o600); err != nil {
		t.Fatal(err)
	}
	info.Title, info.URL = "新名", "/new"
	if err := s.Detail(info, nil); err == nil {
		t.Fatal("目录已损坏，详情写入却报告成功")
	}
	if err := s.Remember([]sources.MangaCard{{Source: "A", Title: "新作", URL: "/other"}}); err == nil {
		t.Fatal("目录已损坏，批量写入却报告成功")
	}
	if _, ok := s.Find("A", "/new"); ok || !reflect.DeepEqual(before, s.Search("", "", 0)) {
		t.Fatal("写入失败改变了可见快照")
	}
	if raw, err := os.ReadFile(s.path); err != nil || !bytes.Equal(raw, broken) {
		t.Fatal("运行期间被改坏的文件未保留")
	}
}
