package store

import (
	"bytes"
	"os"
	"path/filepath"
	"testing"
)

func TestBrokenShelfKeepsOriginal(t *testing.T) {
	dir := t.TempDir()
	original := []byte(`{"items":[`)
	path := filepath.Join(dir, "favorites.json")
	if err := os.WriteFile(path, original, 0600); err != nil {
		t.Fatal(err)
	}
	s := NewFavoritesStore(dir)
	s.AddReadingLog(ReadingLogEntry{MangaTitle: "离线回传", MangaURL: "/book", Source: "A"})
	if res := s.AddMany([]FavoriteItem{{Title: "导入", URL: "/book", Source: "B"}}, ""); res.Failed != 1 || res.Added != 0 || s.Count() != 0 {
		t.Fatal("书架读取失败不能将导入记为成功")
	}
	if now, err := os.ReadFile(path); err != nil || !bytes.Equal(original, now) {
		t.Fatal("原有书架被空数据覆盖")
	}
}
