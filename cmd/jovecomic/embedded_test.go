package main

import (
	"io/fs"
	"net/http/httptest"
	"regexp"
	"testing"

	"jovecomic/internal/api"
	"jovecomic/internal/owner"
)

// 用真实内嵌文件检查初始化页面，不加载默认书库，也不触发来源预热。
func TestEmbeddedEntry(t *testing.T) {
	front, err := fs.Sub(embeddedDist, "dist")
	if err != nil {
		t.Fatal(err)
	}
	account, err := owner.Open(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	h := api.NewServer(front, account).Handler(false)
	get := func(path string) []byte {
		t.Helper()
		w := httptest.NewRecorder()
		h.ServeHTTP(w, httptest.NewRequest("GET", "https://library.test"+path, nil))
		if w.Code != 200 || w.Body.Len() == 0 {
			t.Fatalf("内嵌资源 %s 不可用：%d", path, w.Code)
		}
		return w.Body.Bytes()
	}
	assets := regexp.MustCompile(`(?:href|src)="(/assets/[^"?]+\.(?:css|js))"`).FindAllSubmatch(get("/"), -1)
	if len(assets) < 2 {
		t.Fatal("内嵌页面缺少构建资源")
	}
	for _, asset := range assets {
		get(string(asset[1]))
	}
}
