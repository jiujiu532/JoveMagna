package api

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"slices"
	"strings"
	"testing"

	"jovecomic/internal/catalog"
	"jovecomic/internal/sources"
	"jovecomic/internal/store"
	"jovecomic/internal/tags"
)

const (
	tagPage     = "https://www.webtoons.com/en/romance/echo/list?title_no=123"
	tagRef      = `{"source":"Example","url":"/first","action":`
	tagOfficial = `,"official_url":"` + tagPage + `"}`
)

// 只使用内存传输和合成网页，未命中预期时也不能访问真实站点。
type tagTransport struct {
	t     *testing.T
	calls int
	code  int
}

func (f *tagTransport) RoundTrip(r *http.Request) (*http.Response, error) {
	f.calls++
	if r.URL.String() != tagPage || r.Method != http.MethodGet || r.Body != nil || len(r.Header) != 1 || r.Header.Get("Accept") != "text/html" {
		f.t.Fatal("预览不能包含本站材料或访问其他地址")
	}
	body := `<div class="detail_header"><h1 class="subj">Echo</h1><h2 class="genre">Romance</h2></div>`
	return &http.Response{StatusCode: f.code, Header: http.Header{"Content-Type": {"text/html"}}, Body: io.NopCloser(strings.NewReader(body))}, nil
}

func newTagFixture(t *testing.T) (*Server, *tagTransport) {
	t.Helper()
	dir := t.TempDir()
	cat, err := catalog.Open(dir)
	if err != nil {
		t.Fatal(err)
	}
	if err := cat.Detail(sources.MangaInfo{Source: "Example", Title: "回声", URL: "/first", MangaID: "stable", Genres: "Action"}, nil); err != nil {
		t.Fatal(err)
	}
	if err := cat.Remember([]sources.MangaCard{{Source: "Example", Title: "Echo", URL: "/other", Genres: "Drama"}}); err != nil {
		t.Fatal(err)
	}
	tr := &tagTransport{t: t, code: 200}
	store, err := tags.OpenWithTransport(dir, tr)
	if err != nil {
		t.Fatal(err)
	}
	return &Server{catalog: cat, tags: store}, tr
}

func tagRequest(t *testing.T, s *Server, path, body string, code int) tags.Panel {
	t.Helper()
	mux := http.NewServeMux()
	s.registerTags(mux)
	method, target := "GET", "/api/tags?source=Example&url="+url.QueryEscape(path)
	if body != "" {
		method, target = "POST", "/api/tags"
	}
	r := httptest.NewRequest(method, target, strings.NewReader(body))
	r.Header.Set("Content-Type", "application/json; charset=utf-8")
	r.Header.Set("X-Local-Test", "only-local")
	w := httptest.NewRecorder()
	mux.ServeHTTP(w, r)
	if w.Code != code {
		t.Fatalf("%s 状态 %d，预期 %d: %s", method, w.Code, code, w.Body.String())
	}
	var panel tags.Panel
	if code == 200 {
		if err := json.Unmarshal(w.Body.Bytes(), &panel); err != nil || panel.WorkID == "" || panel.Evidence == nil || panel.Labels == nil {
			t.Fatalf("无效面板: %s (%v)", w.Body.String(), err)
		}
	} else {
		var failure map[string]string
		if json.Unmarshal(w.Body.Bytes(), &failure) != nil || len(failure) != 1 || failure["error"] == "" || strings.Contains(w.Body.String(), tagPage) {
			t.Fatalf("错误响应格式或脱敏不正确: %s", w.Body.String())
		}
	}
	return panel
}

func TestTagsRoutesCatalogIdentity(t *testing.T) {
	s, tr := newTagFixture(t)
	before := tagRequest(t, s, "/first", "", 200)
	if tr.calls != 0 || before.Evidence[0].Origin != "Example" || !slices.Equal(before.Labels, []string{"动作"}) {
		t.Fatalf("读取仅应使用目录: %+v", before)
	}
	p := tagRequest(t, s, "", tagRef+`"preview"`+tagOfficial, 200)
	if p.Status != "preview" || p.OfficialURL != tagPage || !slices.Equal(p.Labels, before.Labels) {
		t.Fatalf("预览泄漏标签: %+v", p)
	}
	tagRequest(t, s, "", `{"source":"Example","url":"/other","action":"confirm"`+tagOfficial, 409)
	p = tagRequest(t, s, "", tagRef+`"confirm"`+tagOfficial, 200)
	if tr.calls != 1 || p.Status != "confirmed" || !slices.Equal(p.Labels, []string{"恋爱", "动作"}) {
		t.Fatalf("确认应使用预览快照: %+v", p)
	}
	tagRequest(t, s, "", tagRef+`"correct","raw":"Action","label":"冒险"}`, 200)
	if err := s.catalog.Detail(sources.MangaInfo{Source: "Example", Title: "新回声", URL: "/renamed", MangaID: "stable", Genres: "动作"}, nil); err != nil {
		t.Fatal(err)
	}
	for _, path := range []string{"/first", "/renamed"} {
		p = tagRequest(t, s, path, "", 200)
		if p.WorkID != before.WorkID || !slices.Equal(p.Labels, []string{"冒险", "恋爱"}) {
			t.Fatalf("改名或换址丢失人工关联: %+v", p)
		}
	}
	other := tagRequest(t, s, "/other", "", 200)
	if other.WorkID == p.WorkID || !slices.Equal(other.Labels, []string{"剧情"}) || other.OfficialURL != "" {
		t.Fatalf("同名异作误关联: %+v", other)
	}
	tagRequest(t, s, "", tagRef+`"reset","raw":"Action"}`, 200)
	tagRequest(t, s, "", tagRef+`"unlink"`+tagOfficial, 200)
	p = tagRequest(t, s, "/renamed", "", 200)
	if tr.calls != 1 || p.OfficialURL != "" || !slices.Equal(p.Labels, []string{"动作"}) {
		t.Fatalf("撤销后的目录标签错误: %+v", p)
	}
}

func TestTagsCatalogFilterTracksDecisions(t *testing.T) {
	s, tr := newTagFixture(t)
	s.favs = store.NewFavoritesStore(t.TempDir())
	s.favs.Add("回声", "/first", "", "Example", "")
	s.favs.AddReadingLog(store.ReadingLogEntry{MangaURL: "/first", Page: 7})
	filter := func(label string, want int) {
		t.Helper()
		w := httptest.NewRecorder()
		s.handleCatalog(w, httptest.NewRequest("GET", "/api/catalog?tag="+url.QueryEscape(label), nil))
		var result struct{ Items []catalogCard }
		if json.Unmarshal(w.Body.Bytes(), &result) != nil || len(result.Items) != want ||
			(want == 1 && (result.Items[0].URL != "/first" || !result.Items[0].Favorited)) {
			t.Fatalf("标签筛选 %q: %s", label, w.Body.String())
		}
	}
	tagRequest(t, s, "", tagRef+`"preview"`+tagOfficial, 200)
	filter("Romance", 0)
	tagRequest(t, s, "", tagRef+`"confirm"`+tagOfficial, 200)
	filter("Romance", 1)
	filter("恋爱", 1)
	tagRequest(t, s, "", tagRef+`"correct","raw":"Romance","label":"治愈"}`, 200)
	filter("Romance", 0)
	filter("治愈", 1)
	tagRequest(t, s, "", tagRef+`"unlink"`+tagOfficial, 200)
	filter("治愈", 0)
	filter("动作", 1)
	p := tagRequest(t, s, "", tagRef+`"correct","raw":"本人添加","label":"Other"}`, 200)
	if p.Evidence[0].Kind != "manual" || !p.Evidence[0].Active || p.OfficialURL != "" {
		t.Fatal("手动补充不能冒充官方")
	}
	filter("Other", 1)
	history := s.favs.GetReadingLog()
	if tr.calls != 1 || len(history) != 1 || history[0].Page != 7 {
		t.Fatal("目录筛选、纠正和撤销不能外访或修改历史")
	}
}

func TestTagsRoutesRejectUntrustedInput(t *testing.T) {
	s, tr := newTagFixture(t)
	tagRequest(t, &Server{}, "/first", "", 503)
	tagRequest(t, s, "", "", 400)
	tagRequest(t, s, "/absent", "", 404)
	const preview = tagRef + `"preview"` + tagOfficial
	for _, body := range []string{
		preview + `{}`, strings.Replace(preview, tagPage, "https://example.invalid/", 1),
		strings.Replace(preview, "preview", "refresh", 1), strings.Replace(preview, `"source"`, `"work_id":"spoof","source"`, 1),
		strings.Replace(preview, "Example", " ", 1), strings.Repeat(" ", 16<<10) + preview,
	} {
		tagRequest(t, s, "", body, 400)
	}
	tagRequest(t, s, "", strings.Replace(preview, "Example", "Unknown", 1), 404)
	if tr.calls != 0 {
		t.Fatal("非法请求不能触发外访")
	}
	tr.code = http.StatusUnauthorized
	tagRequest(t, s, "", preview, 502)
	if p := tagRequest(t, s, "/first", "", 200); p.Status != "unavailable" || tr.calls != 1 || !slices.Equal(p.Labels, []string{"动作"}) {
		t.Fatal("官网错误不应影响本站登录、来源补充或触发重试")
	}
}
