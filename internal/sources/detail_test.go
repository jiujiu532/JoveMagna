package sources

import (
	"context"
	"errors"
	"fmt"
	"html"
	"net/http"
	"net/http/httptest"
	"slices"
	"sync/atomic"
	"testing"

	"jovecomic/internal/httpclient"
)

func inertiaPage(props string) string {
	return `<div data-page="` + html.EscapeString(`{"props":`+props+`}`) + `"></div>`
}

func TestFetchDetailSamePage(t *testing.T) {
	pages := map[string]string{
		"/manga/dna": `<h1> 星海 </h1><div class="manga-info"><img data-src="/cover.jpg"></div>
			<p class="manga-description"> 旅程 </p><ul><li class="a-h">
			<a href="/manga/dna/chapter-2">第 2 话 Raw</a><a href="/manga/dna/chapter-2">重复</a>
			<a href="/manga/other/chapter-1">其他作品</a><a href="/manga/dna/chapter-1">第 1 话 翻译</a></li></ul>`,
		"/manga/net": inertiaPage(`{"manga":{"slug":"canonical","name":"星海","cover_url":"/cover.jpg",
			"pilot":"<p>旅程</p>","genres":[{"name":" 科幻 "},{"name":"冒险"}]},"chapters":[
			{"slug":"chapter-2","name":"第 2 话 Raw","created_at":"2026-11-02T10:00:00Z"},
			{"slug":"chapter-1","name":"第 1 话 翻译","created_at":"2026-11-01T10:00:00Z"}]}`),
		"/webtoon/cc": `<h1>星海 18+</h1><div class="thumb"><img src="/cover.jpg"></div>
			<div class="summary__content">旅程</div><div class="genres-content"><a>科幻</a><a>冒险</a></div>
			<ul class="row-content-chapter"><li><a href="/webtoon/cc/chapter-2" title="第 2 话 Raw"></a>
			<a href="/webtoon/cc/chapter-1">第 1 话 翻译</a><a href="/webtoon/cc/chapter-1">重复</a></li></ul>`,
		"/manhwa/club": `<meta property="og:image" content="/cover.jpg"><h2 class="manga-title">星海</h2>
			<div class="detail-content">旅程</div><a href="/manhwa/club/chapter-2">第 2 话 Raw</a>
			<a href="/manhwa/club/chapter-1">第 1 话 翻译</a><a href="/manhwa/club/chapter-1">重复</a>`,
	}
	var requests atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests.Add(1)
		body, ok := pages[r.URL.Path]
		if r.Method != http.MethodGet || !ok {
			http.NotFound(w, r)
			return
		}
		fmt.Fprint(w, body)
	}))
	defer server.Close()

	engine := httpclient.NewEngine(4)
	base := server.URL
	for _, tc := range []struct {
		src              Source
		path, id, genres string
		oldRequests      int32
	}{
		{&MangaDNASource{engine: engine, baseURL: base}, "/manga/dna", "", "", 2},
		{&Manhwa18NetSource{engine: engine, baseURL: base}, "/manga/net", "canonical", "科幻, 冒险", 2},
		{NewWebtoonCmsSource(engine, base, "Manhwa18CC", "", "webtoon", false), "/webtoon/cc", "cc", "科幻, 冒险", 2},
		{&Manga18Source{engine: engine, baseURL: base}, "/manhwa/club", "club", "", 1},
	} {
		t.Run(tc.src.Name(), func(t *testing.T) {
			url := base + tc.path
			wantInfo := MangaInfo{Title: "星海", MangaID: tc.id, URL: url, Cover: base + "/cover.jpg", Description: "旅程", Genres: tc.genres, Source: tc.src.Name()}
			chapterBase, firstDate, secondDate := url, "", ""
			if tc.src.Name() == "Manhwa18Net" {
				chapterBase, firstDate, secondDate = base+"/manga/canonical", "2026-11-01", "2026-11-02"
			}
			wantChapters := []Chapter{
				{Title: "第 1 话 翻译", URL: chapterBase + "/chapter-1", Date: firstDate},
				{Title: "第 2 话 Raw", URL: chapterBase + "/chapter-2", Date: secondDate},
			}

			start := requests.Load()
			info, err := tc.src.GetMangaInfo(t.Context(), url)
			if err != nil || info != wantInfo {
				t.Fatalf("分步信息: %+v, %v", info, err)
			}
			chapters, err := tc.src.GetChapters(t.Context(), url, info.MangaID)
			if err != nil || !slices.Equal(chapters, wantChapters) {
				t.Fatalf("分步目录: %+v, %v", chapters, err)
			}
			before := requests.Load() - start
			info, chapters, err = FetchDetail(t.Context(), tc.src, url)
			after := requests.Load() - start - before
			if err != nil || info != wantInfo || !slices.Equal(chapters, wantChapters) {
				t.Fatalf("合并结果: %+v, %+v, %v", info, chapters, err)
			}
			t.Logf("回源次数：分步 %d，合并 %d", before, after)
			if before != tc.oldRequests || after != 1 {
				t.Fatalf("期望分步 %d 次、合并 1 次", tc.oldRequests)
			}
		})
	}
}

func TestFetchDetailRequestIsolation(t *testing.T) {
	var requests atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		n := requests.Add(1)
		if n == 1 {
			http.Error(w, "暂时失败", http.StatusBadGateway)
			return
		}
		fmt.Fprintf(w, "<h1>作品 %d</h1>", n)
	}))
	defer server.Close()
	engine := httpclient.NewEngine(4)
	a := NewWebtoonCmsSource(engine, server.URL, "A", "", "webtoon", false)
	b := NewWebtoonCmsSource(engine, server.URL, "B", "", "webtoon", false)
	url := server.URL + "/webtoon/book"
	info, chapters, err := FetchDetail(t.Context(), a, url)
	if !errors.Is(err, ErrMangaInfo) || info != (MangaInfo{}) || chapters != nil || requests.Load() != 1 {
		t.Fatalf("失败不应再分步回源: %+v, %+v, %v, 次数 %d", info, chapters, err, requests.Load())
	}
	for i, src := range []Source{a, a, b} {
		info, chapters, err := FetchDetail(t.Context(), src, url)
		if err != nil || info.Source != src.Name() || info.Title != fmt.Sprintf("作品 %d", i+2) || chapters == nil || len(chapters) != 0 {
			t.Fatalf("同 URL 重试、来源隔离或空目录错误: %+v, %#v, %v", info, chapters, err)
		}
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	_, _, err = FetchDetail(ctx, a, url)
	if !errors.Is(err, context.Canceled) || !errors.Is(err, ErrMangaInfo) || requests.Load() != 4 {
		t.Fatalf("未透传取消: %v, 次数 %d", err, requests.Load())
	}
}

func TestFetchDetailManhwa18NetInvalidPage(t *testing.T) {
	for _, tc := range []struct {
		name, body string
		stage      error
	}{
		{"无效页面", `<div data-page="not-json"></div>`, ErrMangaInfo},
		{"缺少作品", inertiaPage(`{"chapters":[]}`), ErrMangaInfo},
		{"目录损坏", inertiaPage(`{"manga":{"name":"星海"},"chapters":{}}`), ErrChapters},
		{"章节全部无效", inertiaPage(`{"manga":{"name":"星海"},"chapters":[{}]}`), ErrChapters},
		{"空目录", inertiaPage(`{"manga":{"name":"星海"},"chapters":[]}`), nil},
	} {
		t.Run(tc.name, func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				fmt.Fprint(w, tc.body)
			}))
			defer server.Close()
			src := &Manhwa18NetSource{engine: httpclient.NewEngine(4), baseURL: server.URL}
			info, chapters, err := FetchDetail(t.Context(), src, server.URL+"/manga/slug/")
			if !errors.Is(err, tc.stage) || (chapters == nil) != (err != nil) || len(chapters) != 0 {
				t.Fatalf("目录与错误: %#v, %v", chapters, err)
			}
			if tc.stage != ErrMangaInfo && (info.Title != "星海" || info.MangaID != "slug") {
				t.Fatalf("未保留作品信息: %+v", info)
			}
		})
	}
}

func TestFetchDetailMadaraUsesMangaID(t *testing.T) {
	var requests atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch n := requests.Add(1); {
		case n == 1 && r.Method == http.MethodGet && r.URL.Path == "/book":
			fmt.Fprint(w, `<div class="post-title" data-id="42"><h1>星海</h1></div>`)
		case n == 2 && r.Method == http.MethodPost && r.URL.Path == "/wp-admin/admin-ajax.php" && r.PostFormValue("manga") == "42":
			fmt.Fprint(w, `<li class="wp-manga-chapter"><a href="/book/1">第 1 话</a></li>`)
		default:
			http.Error(w, "请求顺序或作品 ID 错误", http.StatusBadRequest)
		}
	}))
	defer server.Close()
	src := NewMadaraSource(httpclient.NewEngine(4), server.URL, "测试源", "", false)
	info, chapters, err := FetchDetail(t.Context(), src, server.URL+"/book")
	want := []Chapter{{Title: "第 1 话", URL: server.URL + "/book/1"}}
	if err != nil || info.MangaID != "42" || !slices.Equal(chapters, want) || requests.Load() != 2 {
		t.Fatalf("Madara 分步结果: %+v, %+v, %v, 次数 %d", info, chapters, err, requests.Load())
	}
}

type splitDetailSource struct {
	Source
	infoErr, chaptersErr error
	calls                []string
}

func (s *splitDetailSource) GetMangaInfo(_ context.Context, url string) (MangaInfo, error) {
	s.calls = append(s.calls, "info:"+url)
	return MangaInfo{MangaID: "42", URL: url}, s.infoErr
}

func (s *splitDetailSource) GetChapters(_ context.Context, url, id string) ([]Chapter, error) {
	s.calls = append(s.calls, "chapters:"+url+":"+id)
	if s.chaptersErr != nil {
		return []Chapter{{Title: "不完整"}}, s.chaptersErr
	}
	return nil, nil
}

func TestFetchDetailSplitSource(t *testing.T) {
	cause := errors.New("模拟错误")
	for _, tc := range []struct {
		name                        string
		infoErr, chaptersErr, stage error
	}{
		{"信息失败", cause, nil, ErrMangaInfo},
		{"目录失败", nil, cause, ErrChapters},
		{"成功无章节", nil, nil, nil},
	} {
		t.Run(tc.name, func(t *testing.T) {
			src := &splitDetailSource{infoErr: tc.infoErr, chaptersErr: tc.chaptersErr}
			info, chapters, err := FetchDetail(t.Context(), src, "book")
			calls := []string{"info:book"}
			want := MangaInfo{}
			if tc.infoErr == nil {
				calls = append(calls, "chapters:book:42")
				want = MangaInfo{MangaID: "42", URL: "book"}
			}
			if !slices.Equal(src.calls, calls) || info != want || !errors.Is(err, tc.stage) || (err != nil && !errors.Is(err, cause)) {
				t.Fatalf("调用顺序、作品信息或错误类型: %v, %+v, %v", src.calls, info, err)
			}
			if (chapters == nil) != (err != nil) || len(chapters) != 0 {
				t.Fatalf("目录返回值: %#v, %v", chapters, err)
			}
		})
	}
}
