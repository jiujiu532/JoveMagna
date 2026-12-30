package api

import (
	"context"
	"encoding/json"
	"errors"
	"net/http/httptest"
	"net/url"
	"slices"
	"strings"
	"testing"

	"jovecomic/internal/catalog"
	"jovecomic/internal/sources"
	"jovecomic/internal/tags"
)

type infoOnlySource struct{ baselineSource }

func (s infoOnlySource) GetMangaInfo(_ context.Context, raw string) (sources.MangaInfo, error) {
	return sources.MangaInfo{Source: s.id, URL: raw, MangaID: "7", Title: "实时标题", Description: "实时简介"}, nil
}
func (s infoOnlySource) GetChapters(context.Context, string, string) ([]sources.Chapter, error) {
	return nil, sources.ErrChapters
}

func TestFreshDetailPreservesKnownChapters(t *testing.T) {
	src := infoOnlySource{baselineSource{newBaselineOrigin(t, "normal", baselineImages(t)), "a"}}
	s := platformFixture(t, t.TempDir(), src)
	raw := src.base + "/a"
	s.rememberCards([]sources.MangaCard{{Title: "卡片", Source: "a", URL: raw}})
	b := baselineRun{server: s, handler: s.businessRoutes()}
	for _, oldChapters := range []bool{false, true} {
		if oldChapters {
			info, _ := src.GetMangaInfo(t.Context(), raw)
			if err := s.catalog.Detail(info, src.chapters); err != nil {
				t.Fatal(err)
			}
		}
		var result struct {
			Info     sources.MangaInfo
			Stale    bool
			Chapters []sources.Chapter
		}
		b.request(t, "/api/manga?source=a&url="+url.QueryEscape(raw), nil, &result)
		if result.Info.MangaID != "7" || result.Info.Description != "实时简介" || result.Stale != oldChapters || (len(result.Chapters) > 0) != oldChapters {
			t.Fatalf("有效详情或旧目录丢失：%+v", result)
		}
	}
}

func TestCatalogRefusesRecycledDetail(t *testing.T) {
	o := newBaselineOrigin(t, "normal", baselineImages(t))
	s := platformFixture(t, t.TempDir(), baselineSource{o, "a"})
	raw := o.base + "/a"
	if err := s.catalog.Detail(sources.MangaInfo{URL: raw, Source: "a", Title: "旧作", MangaID: "old"}, nil); err != nil {
		t.Fatal(err)
	}
	s.favs.Add("旧作", raw, "", "a", "")
	w := httptest.NewRecorder()
	s.handleMangaDetail(w, httptest.NewRequest("GET", "/api/manga?source=a&url="+url.QueryEscape(raw), nil))
	if w.Code != 409 || strings.Contains(w.Body.String(), "favorited") || strings.Contains(w.Body.String(), "chapters") {
		t.Fatalf("复用地址不能返回错配身份：%d %s", w.Code, w.Body.String())
	}
}

func TestCatalogAbsorbedCardKeepsNote(t *testing.T) {
	dir := t.TempDir()
	s := platformFixture(t, dir)
	info := sources.MangaInfo{Source: "Example", URL: "/old", MangaID: "42", Title: "同作"}
	if err := s.catalog.Detail(info, nil); err != nil {
		t.Fatal(err)
	}
	s.rememberCards([]sources.MangaCard{{Source: info.Source, URL: "/first", Title: "新地址"}})
	tagRequest(t, s, "", tagRef+`"correct","raw":"补充","label":"Custom"}`, 200)
	info.URL = "/first"
	if err := s.catalog.Detail(info, nil); err != nil {
		t.Fatal(err)
	}
	s = platformFixture(t, dir)
	for _, raw := range []string{"/first", "/old"} {
		if labels := tagRequest(t, s, raw, "", 200).Labels; !slices.Equal(labels, []string{"Custom"}) {
			t.Fatalf("改址后丢失标注：%v", labels)
		}
	}
	s.rememberCards([]sources.MangaCard{{Source: info.Source, URL: "/third", Title: "第三处"}})
	tagRequest(t, s, "", `{"source":"Example","url":"/third","action":"correct","raw":"补充","label":"Other"}`, 200)
	info.URL = "/third"
	if err := s.catalog.Detail(info, nil); !errors.Is(err, catalog.ErrIdentity) {
		t.Fatal("两份独立标注不应静默取舍")
	}
	if p := tagRequest(t, s, "/third", "", 200); !slices.Contains(p.Labels, "Other") {
		t.Fatal("独立标注丢失")
	}
}

func TestShelfSamePathAndAmbiguousMatch(t *testing.T) {
	dir := t.TempDir()
	s := platformFixture(t, dir)
	h := s.businessRoutes()
	call := func(method, path, body string, code int) string {
		t.Helper()
		w := httptest.NewRecorder()
		req := httptest.NewRequest(method, path, strings.NewReader(body))
		req.Header.Set("Content-Type", "application/json")
		h.ServeHTTP(w, req)
		if w.Code != code {
			t.Fatalf("%s: %d %s", path, w.Code, w.Body.String())
		}
		return w.Body.String()
	}
	const a = `{"title":"同名","source":"A","url":"/book"}`
	const b = `{"title":"同名","source":"B","url":"/book"}`
	call("POST", "/api/favorites/add", a, 200)
	if !strings.Contains(call("GET", "/api/favorites/check?source=B&url=/book", "", 200), `"favorited":false`) {
		t.Fatal("相同路径跨源串书")
	}
	call("POST", "/api/favorites/add", b, 200)
	call("POST", "/api/favorites/remove", `{"url":"/book"}`, 409)
	if s.favs.Count() != 2 {
		t.Fatal("不同来源共用相对路径不能互相覆盖")
	}
	s.favs.UpdateDownloadHistoryFor("B", "/book", "3", false)
	call("POST", "/api/favorites/remove", b, 200)
	if list := s.favs.GetAll(""); len(list) != 1 || list[0].Source != "A" || list[0].DownloadHistory != nil {
		t.Fatal("错误移除另一来源或混入下载历史")
	}
	call("POST", "/api/favorites/add", b, 200)
	s.rememberCards([]sources.MangaCard{{Source: "C", URL: "/book", Title: "第三源"}})
	tr := &tagTransport{t: t, code: 200}
	var err error
	s.tags, err = tags.OpenWithTransport(dir, tr)
	if err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"A", "B", "C"} {
		for _, act := range []string{"preview", "confirm"} {
			payload, _ := json.Marshal(map[string]string{"source": name, "url": "/book", "action": act, "official_url": tagPage})
			call("POST", "/api/tags", string(payload), 200)
		}
	}
	if !strings.Contains(call("GET", "/api/favorites/check?source=C&url=/book", "", 200), `"favorited":true`) {
		t.Fatal("多个匹配不能显示未收藏")
	}
	call("POST", "/api/favorites/remove", `{"source":"C","url":"/book"}`, 409)
	if s.favs.Count() != 2 {
		t.Fatal("多个匹配不能自动删除")
	}
}
