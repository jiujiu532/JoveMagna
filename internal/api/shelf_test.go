package api

import (
	"encoding/json"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"

	"jovecomic/internal/sources"
	"jovecomic/internal/store"
	"jovecomic/internal/tags"
)

func TestShelfConfirmedIdentityAndOldURL(t *testing.T) {
	dir := t.TempDir()
	s := platformFixture(t, dir)
	tr := &tagTransport{t: t, code: 200}
	var err error
	s.tags, err = tags.OpenWithTransport(dir, tr)
	if err != nil {
		t.Fatal(err)
	}
	original := sources.MangaInfo{Source: "Example", Title: "回声", URL: "/first", MangaID: "42"}
	if err := s.catalog.Detail(original, nil); err != nil {
		t.Fatal(err)
	}
	s.favs.Add(original.Title, original.URL, "", original.Source, "待看")
	s.favs.UpdateDownloadHistory(original.URL, "4", false)
	original.URL = "/renamed"
	if err := s.catalog.Detail(original, nil); err != nil {
		t.Fatal(err)
	}
	s.rememberCards([]sources.MangaCard{{Source: "B", URL: "/second", Title: "Echo"}, {Source: "C", URL: "/third", Title: "Echo"}})
	other := `{"source":"B","url":"/second","action":`
	tagRequest(t, s, "", tagRef+`"preview"`+tagOfficial, 200)
	tagRequest(t, s, "", tagRef+`"confirm"`+tagOfficial, 200)
	tagRequest(t, s, "", other+`"preview"`+tagOfficial, 200)
	if s.shelfURL("B", "/second", true) != "" {
		t.Fatal("仅预览即误合并")
	}
	tagRequest(t, s, "", other+`"confirm"`+tagOfficial, 200)
	if s.shelfURL("B", "/second", false) != "" {
		t.Fatal("下载进度不应跨来源合并")
	}
	if s.shelfURL("Example", "/renamed", false) != "/first" {
		t.Fatal("同源改址丢失下载记录")
	}
	s = platformFixture(t, dir)
	h := s.businessRoutes()
	call := func(path, body string) string {
		t.Helper()
		method := "GET"
		if body != "" {
			method = "POST"
		}
		w := httptest.NewRecorder()
		h.ServeHTTP(w, httptest.NewRequest(method, path, strings.NewReader(body)))
		if w.Code != 200 {
			t.Fatalf("%s: %d %s", path, w.Code, w.Body.String())
		}
		return w.Body.String()
	}
	for _, addr := range []string{"/second", "/renamed", "/first"} {
		if !strings.Contains(call("/api/favorites/check?url="+url.QueryEscape(addr), ""), `"favorited":true`) {
			t.Fatalf("未命中：%s", addr)
		}
	}
	if !strings.Contains(call("/api/manga?source=B&url=/second", ""), `"favorited":true`) {
		t.Fatal("失联详情与书架不一致")
	}
	call("/api/favorites/add", `{"source":"B","url":"/second","title":"Echo"}`)
	call("/api/favorites/add", `{"source":"Example","url":"/renamed","title":"回声"}`)
	call("/api/favorites/add", `{"source":"C","url":"/third","title":"Echo"}`)
	call("/api/favorites/update-group", `{"url":"/renamed","group":"在看"}`)
	var hits struct {
		Total int
		Items []catalogCard
	}
	if json.Unmarshal([]byte(call("/api/catalog?source=B&favorited=1&tag=Romance", "")), &hits) != nil || hits.Total != 1 || hits.Items[0].URL != "/second" {
		t.Fatal("第二端不能按官网归一标签查到已确认同作")
	}
	f := s.favs.GetAll("在看")
	if s.favs.Count() != 2 || len(f) != 1 || f[0].URL != "/first" || f[0].DownloadHistory.LastChapter != "4" {
		t.Fatalf("旧数据不完整或同名异作被覆盖: %+v", f)
	}
	tagRequest(t, s, "", other+`"unlink"`+tagOfficial, 200)
	call("/api/favorites/remove", `{"url":"/second"}`)
	if !s.favs.IsFavorited("/first") {
		t.Fatal("撤销关联后误删原收藏")
	}
	call("/api/favorites/remove", `{"url":"/renamed"}`)
	if s.favs.Count() != 1 || !s.favs.IsFavorited("/third") {
		t.Fatal("旧地址删除边界错误")
	}
	var wg sync.WaitGroup
	for _, raw := range []string{"/first", "/renamed"} {
		wg.Go(func() { s.favs.Add("回声", raw, "", "Example", "") })
	}
	wg.Wait()
	if s.favs.Count() != 2 {
		t.Fatal("双端同作重复入架")
	}
}

func TestShelfWriteFailureIsNotSuccess(t *testing.T) {
	dir := t.TempDir()
	s := platformFixture(t, dir)
	if err := os.Mkdir(filepath.Join(dir, "favorites.json"), 0700); err != nil {
		t.Fatal(err)
	}
	w := httptest.NewRecorder()
	s.handleFavoritesAdd(w, httptest.NewRequest("POST", "/api/favorites/add", strings.NewReader(`{"url":"/a","source":"a","title":"例"}`)))
	if w.Code != 500 || s.favs.Count() != 0 {
		t.Fatal("写入失败仍报告成功")
	}
	if r := s.favs.AddMany([]store.FavoriteItem{{Source: "a", URL: "/b"}}, "待看"); r.Failed != 1 || r.Added != 0 || s.favs.Count() != 0 {
		t.Fatal("导入失败仍占用收藏位置")
	}
}
