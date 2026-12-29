package api

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"slices"
	"sync/atomic"
	"testing"
	"time"

	"jovecomic/internal/config"
	"jovecomic/internal/sources"
)

type browseStub struct {
	sources.Source
	name string
	load func(context.Context, browseQuery) ([]sources.MangaCard, error)
}

func (s browseStub) Name() string { return s.name }
func (s browseStub) Search(ctx context.Context, kw string) ([]sources.MangaCard, error) {
	return s.load(ctx, browseQuery{kind: "search", keyword: kw})
}
func (s browseStub) GetPopular(ctx context.Context, page int) ([]sources.MangaCard, error) {
	return s.load(ctx, browseQuery{kind: "popular", page: page})
}
func (s browseStub) GetLatest(ctx context.Context, page int) ([]sources.MangaCard, error) {
	return s.load(ctx, browseQuery{kind: "latest", page: page})
}

func checkBrowseLine(t *testing.T, r *bufio.Reader, want browseSnapshot) {
	t.Helper()
	line, err := r.ReadBytes('\n')
	if err != nil {
		t.Fatal(err)
	}
	var got map[string]json.RawMessage
	if err := json.Unmarshal(line, &got); err != nil {
		t.Fatal(err)
	}
	for field, value := range map[string]any{
		"items": want.Items, "completed": want.Completed, "total": want.Total, "failed": want.Failed, "done": want.Done,
	} {
		raw, err := json.Marshal(value)
		if err != nil || !bytes.Equal(got[field], raw) {
			t.Fatalf("快照 %s = %s，期望 %s", field, got[field], raw)
		}
	}
	if want.Done {
		if _, err := r.ReadByte(); err != io.EOF {
			t.Fatalf("终帧后应结束响应，实际错误：%v", err)
		}
	}
}

func TestBrowseStream(t *testing.T) {
	account, _ := testAccount(t)
	cookie := loginTestDevice(t, (&Server{account: account}).Handler(false))
	fast := []sources.MangaCard{
		{Source: "fast", Title: "fixture-title", URL: "/1"},
		{Source: "fast", Title: "Fixture Title plus", URL: "/2"},
	}
	slow := []sources.MangaCard{
		{Source: "slow", Title: "Fixture Title", URL: "/3"},
		{Source: "slow", Title: "a fixture", URL: "/4"},
		{Source: "slow", Title: "other", URL: "/2"},
	}
	for _, tc := range []struct {
		kind string
		fail bool
	}{
		{"search", false}, {"popular", false}, {"latest", false},
		{"search", true}, {"popular", true}, {"latest", true},
	} {
		t.Run(fmt.Sprintf("%s/fail=%t", tc.kind, tc.fail), func(t *testing.T) {
			path := "/api/" + tc.kind + "?page=3"
			query := browseQuery{kind: tc.kind, page: 3}
			first := fast
			// 慢源排在前面：最终列表替换同名卡并去掉重复 URL；搜索则保留所有命中。
			all := []sources.MangaCard{slow[0], slow[1], fast[1]}
			if tc.kind == "search" {
				path = "/api/search?q=+fixture+title+"
				query = browseQuery{kind: "search", keyword: "fixture title"}
				first = []sources.MangaCard{fast[1], fast[0]}
				all = []sources.MangaCard{slow[0], fast[1], fast[0], slow[1], slow[2]}
			}
			release := make(chan struct{})
			var calls atomic.Int32
			stub := func(name string, cards []sources.MangaCard) browseStub {
				return browseStub{name: name, load: func(ctx context.Context, got browseQuery) ([]sources.MangaCard, error) {
					n := calls.Add(1)
					if got != query {
						return nil, fmt.Errorf("来源参数不符：%+v", got)
					}
					if name == "slow" && n <= 2 {
						select {
						case <-release:
						case <-ctx.Done():
							return nil, ctx.Err()
						}
						if tc.fail {
							return cards, errors.New("模拟来源失败")
						}
					}
					return cards, nil
				}}
			}
			s := &Server{
				account: account, cfg: config.NewManagerAt(t.TempDir()),
				sources: []sources.Source{stub("slow", slow), stub("fast", fast)},
			}
			h := s.Handler(false)
			streamPath := path + "&stream=1"
			requestOwner(t, h, "GET", streamPath, "", nil, http.StatusUnauthorized)
			host := httptest.NewTLSServer(h)
			defer host.Close()
			req, err := http.NewRequestWithContext(t.Context(), "GET", host.URL+streamPath, nil)
			if err != nil {
				t.Fatal(err)
			}
			req.AddCookie(cookie)
			client := host.Client()
			client.Timeout = 10 * time.Second // 仅防止测试死锁，首批顺序由门闩保证。
			res, err := client.Do(req)
			if err != nil {
				t.Fatal(err)
			}
			defer res.Body.Close()
			if res.StatusCode != 200 || res.Header.Get("Content-Type") != "application/x-ndjson" ||
				res.Header.Get("X-Accel-Buffering") != "no" || res.Header.Get("Cache-Control") != "private, no-store" {
				t.Fatal("流式响应状态或私有缓存、缓冲头不符")
			}
			r := bufio.NewReader(res.Body)
			checkBrowseLine(t, r, browseSnapshot{Items: first, Completed: 1, Total: 2})
			if tc.kind == "search" {
				// 在两帧之间插入另一条历史，以检测终帧是否重复写入同一关键词。
				s.cfg.AddSearchHistory("between")
			}
			close(release)
			final := browseSnapshot{Items: all, Completed: 2, Total: 2, Done: true}
			if tc.fail {
				final.Items, final.Failed = first, 1
			}
			checkBrowseLine(t, r, final)
			if tc.kind == "search" && !slices.Equal(s.cfg.Get().SearchHistory, []string{"between", query.keyword}) {
				t.Fatal("搜索历史未按请求写入一次")
			}

			// 默认数组请求：只有完整列表可复用；失败过的来源本次恢复。
			plain := requestOwner(t, h, "GET", path, "", cookie, 200)
			var got []sources.MangaCard
			if json.Unmarshal(plain.Body.Bytes(), &got) != nil || !slices.Equal(got, all) {
				t.Fatalf("默认 JSON 结果不符：%s", plain.Body.Bytes())
			}
			wantCalls := int32(2)
			if tc.kind == "search" || tc.fail {
				wantCalls = 4
			}
			if tc.kind != "search" {
				hot := requestOwner(t, h, "GET", streamPath, "", cookie, 200)
				checkBrowseLine(t, bufio.NewReader(hot.Body), browseSnapshot{Items: all, Completed: 2, Total: 2, Done: true})
				if !slices.Equal(s.fetchListingItems(t.Context(), tc.kind, "", 3), all) {
					t.Fatal("预热入口未复用相同列表")
				}
			}
			if calls.Load() != wantCalls {
				t.Fatalf("回源 %d 次，期望 %d 次", calls.Load(), wantCalls)
			}
		})
	}
}

func TestBrowseEmptyAndSelected(t *testing.T) {
	s := &Server{cfg: config.NewManagerAt(t.TempDir())}
	s.sources = []sources.Source{
		browseStub{name: "empty", load: func(_ context.Context, q browseQuery) ([]sources.MangaCard, error) {
			if q.page != 1 {
				return nil, errors.New("页码未归一化")
			}
			return nil, nil
		}},
		browseStub{name: "broken", load: func(context.Context, browseQuery) ([]sources.MangaCard, error) {
			return nil, errors.New("模拟来源失败")
		}},
	}
	h := s.businessRoutes()
	for _, tc := range []struct {
		path          string
		total, failed int
	}{
		{"/api/search?q=+", 0, 0},
		{"/api/popular?source=empty&page=0", 1, 0},
		{"/api/latest?source=broken", 1, 1},
	} {
		w := httptest.NewRecorder()
		h.ServeHTTP(w, httptest.NewRequest("GET", tc.path+"&stream=1", nil))
		checkBrowseLine(t, bufio.NewReader(w.Body), browseSnapshot{
			Items: []sources.MangaCard{}, Completed: tc.total, Total: tc.total, Failed: tc.failed, Done: true,
		})
		w = httptest.NewRecorder()
		h.ServeHTTP(w, httptest.NewRequest("GET", tc.path+"&stream=0", nil))
		if w.Body.String() != "[]\n" {
			t.Fatalf("非流空结果必须为数组：%s", w.Body.Bytes())
		}
	}
	if len(s.cfg.Get().SearchHistory) != 0 {
		t.Fatal("空关键词不应产生历史")
	}
}

func TestBrowseDisconnect(t *testing.T) {
	started := make(chan struct{})
	stopped := make(chan error, 1)
	cards := []sources.MangaCard{{Source: "fast", URL: "/1"}}
	s := &Server{cfg: config.NewManagerAt(t.TempDir())}
	s.sources = []sources.Source{
		browseStub{name: "slow", load: func(ctx context.Context, _ browseQuery) ([]sources.MangaCard, error) {
			close(started)
			<-ctx.Done()
			stopped <- ctx.Err()
			return nil, ctx.Err()
		}},
		browseStub{name: "fast", load: func(context.Context, browseQuery) ([]sources.MangaCard, error) {
			<-started
			return cards, nil
		}},
	}
	host := httptest.NewServer(s.businessRoutes())
	defer host.Close()
	res, err := host.Client().Get(host.URL + "/api/popular?stream=1")
	if err != nil {
		t.Fatal(err)
	}
	checkBrowseLine(t, bufio.NewReader(res.Body), browseSnapshot{Items: cards, Completed: 1, Total: 2})
	res.Body.Close()
	if err := <-stopped; err != context.Canceled {
		t.Fatalf("关闭响应后慢源未取消：%v", err)
	}
}
