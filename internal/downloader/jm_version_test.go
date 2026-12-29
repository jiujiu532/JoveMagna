package downloader

import (
	"context"
	"path/filepath"
	"sync/atomic"
	"testing"
)

type nativeVersion string

func (nativeVersion) Name() string    { return "JMComic" }
func (nativeVersion) BaseURL() string { return "https://jmcomic.invalid" }
func (v nativeVersion) GetChapterImages(context.Context, string) ([]string, error) {
	return []string{v.BaseURL() + "/v1/media/np-12-12-1-" + string(v) + ".png"}, nil
}

func TestJMNativeVersionedFiles(t *testing.T) {
	dir := t.TempDir()
	data := queuePNG(t)
	m := testQueue(t)
	var hits atomic.Int32
	m.engine.SetJMImageReader(func(context.Context, string) ([]byte, error) {
		hits.Add(1)
		return data, nil
	})
	for i, version := range []nativeVersion{"first", "first", "changed"} {
		const raw = "https://jmcomic.invalid/album/12"
		if m.Enqueue([]ChapterInput{{Title: "第1话 番外", URL: raw + "/chapter/12"}}, "作品", raw, version, dir) != 1 {
			t.Fatal("同一章应允许补下")
		}
		if s := waitQueue(t, m, idleQueue); s.Done != i+1 || s.Failed != 0 {
			t.Fatal(s)
		}
	}
	files, err := filepath.Glob(filepath.Join(dir, "作品", "*", "0001.png"))
	if err != nil || len(files) != 2 || hits.Load() != 2 {
		t.Fatal("同版本应复用，跨版本应分开保存", files, hits.Load(), err)
	}
}
