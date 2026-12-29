package mobilecore

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
)

func TestProgressHistoryCacheFailure(t *testing.T) {
	root := t.TempDir()
	store, err := NewLocalStore(root)
	baselineCheck(t, err)
	// 用同名目录稳定触发历史索引替换失败，不依赖操作系统权限。
	baselineCheck(t, os.Mkdir(filepath.Join(root, "history.json"), 0o755))
	a := ReadingAnchor{BookKey: "s::1", SourceID: "s", BookID: "1", ChapterID: "c1", ReadingMode: "webtoon",
		RelativeOffset: .62, UpdatedAtMs: 1}
	baselineCheck(t, store.SaveProgress(a, "样书", "cover", "alt"))
	var legacy ReadingAnchor
	baselineCheck(t, readJSONFile(filepath.Join(root, "progress", StableHash(a.BookKey)+".json"), &legacy))
	if legacy.BookKey != a.BookKey || legacy.RelativeOffset != .62 || legacy.SchemaVersion != 1 {
		t.Fatal("新增书目字段破坏旧锚点读取")
	}
	reopened, err := NewLocalStore(root)
	baselineCheck(t, err)
	for _, s := range []*LocalStore{store, reopened} {
		items := s.ListHistory()
		pos, ok := s.GetAnchor(a.BookKey)
		if !ok || *pos != legacy || len(items) != 1 || items[0].Anchor != legacy || items[0].Title != "样书" ||
			items[0].CoverURL != "cover" || items[0].AltCoverURL != "alt" || items[0].DefaultMode != "webtoon" {
			t.Fatalf("索引写失败后历史与权威位置不一致：%+v", items)
		}
	}
}

func TestProgressRejectsFailedWriteAndKeepsOldHistory(t *testing.T) {
	root := t.TempDir()
	store, err := NewLocalStore(root)
	baselineCheck(t, err)
	a := ReadingAnchor{BookKey: "s::1", SourceID: "s", BookID: "1", ChapterID: "c1", RelativeOffset: .62}
	baselineCheck(t, store.SaveProgress(a, "原书", "", ""))
	path := filepath.Join(root, "progress", StableHash(a.BookKey)+".json")
	baselineCheck(t, os.Rename(path, path+".saved"))
	baselineCheck(t, os.Mkdir(path, 0o755))
	a.RelativeOffset = .91
	if err := store.SaveProgress(a, "新书", "", ""); err == nil {
		t.Fatal("进度替换失败却返回成功")
	}
	baselineCheck(t, os.Rename(path, path+".blocked"))
	baselineCheck(t, os.Rename(path+".saved", path))
	reopened, err := NewLocalStore(root)
	baselineCheck(t, err)
	for _, s := range []*LocalStore{store, reopened} {
		items := s.ListHistory()
		pos, ok := s.GetAnchor(a.BookKey)
		if !ok || pos.RelativeOffset != .62 || len(items) != 1 || items[0].Anchor != *pos || items[0].Title != "原书" {
			t.Fatal("位置写失败污染了上次记录")
		}
	}
}

func TestProgressBoundedHistoryRecovery(t *testing.T) {
	root := t.TempDir()
	for i := 0; i <= maxHistoryItems; i++ {
		id := fmt.Sprint(i)
		a := ReadingAnchor{BookKey: BookKey("s", id), SourceID: "s", BookID: id, UpdatedAtMs: int64(i + 1)}
		baselineCheck(t, writeJSONAtomic(filepath.Join(root, "progress", StableHash(a.BookKey)+".json"), progressRecord{ReadingAnchor: a, Title: id}))
	}
	store, err := NewLocalStore(root)
	baselineCheck(t, err)
	items := store.ListHistory()
	if len(items) != maxHistoryItems || items[0].BookID != fmt.Sprint(maxHistoryItems) || items[len(items)-1].BookID != "1" {
		t.Fatal("恢复的历史未按时间保留最近 200 本")
	}
	if _, ok := store.GetAnchor("s::0"); !ok {
		t.Fatal("裁剪历史不应丢失锚点")
	}
}

func TestProgressHTTPStorageFailure(t *testing.T) {
	root := t.TempDir()
	api := newLibraryTestAPI(t, ServiceOptions{DataDir: root})
	baselineCheck(t, os.Mkdir(filepath.Join(root, "progress", StableHash("s::1")+".json"), 0o755))
	req := httptest.NewRequest(http.MethodPost, "/v1/progress", bytes.NewBufferString(`{"anchor":{"sourceId":"s","bookId":"1"},"title":"样书"}`))
	req.Header.Set("X-Jove-Token", "fixture")
	w := httptest.NewRecorder()
	api.handler.ServeHTTP(w, req)
	var result struct{ Code string }
	baselineCheck(t, json.Unmarshal(w.Body.Bytes(), &result))
	if w.Code != 500 || result.Code != "STORAGE_ERROR" || bytes.Contains(w.Body.Bytes(), []byte(StableHash("s::1"))) {
		t.Fatalf("进度写入失败未脱敏或未正确分类：%d", w.Code)
	}
}

func TestProgressLegacyAnchorWinsOverStaleHistory(t *testing.T) {
	root := t.TempDir()
	key := "s::1"
	a := ReadingAnchor{BookKey: key, SourceID: "s", BookID: "1", ChapterID: "c1", RelativeOffset: .62, UpdatedAtMs: 7}
	baselineCheck(t, writeJSONAtomic(filepath.Join(root, "history.json"), []HistoryEntry{{BookKey: key, SourceID: "s", BookID: "1", Title: "样书", Anchor: a}}))
	a.RelativeOffset, a.UpdatedAtMs = .8, 8
	baselineCheck(t, writeJSONAtomic(filepath.Join(root, "progress", StableHash(key)+".json"), a))
	store, err := NewLocalStore(root)
	baselineCheck(t, err)
	items := store.ListHistory()
	if len(items) != 1 || items[0].Anchor != a || items[0].Title != "样书" {
		t.Fatal("旧历史索引盖过了按书持久化的锚点")
	}
}
