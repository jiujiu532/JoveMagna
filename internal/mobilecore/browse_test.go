package mobilecore

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"

	"jmgo.invalid/jmgo"
	"jovecomic/internal/sources"
)

type browseFixture struct {
	*stubSource
	fetch func(context.Context, string, string, int) ([]sources.MangaCard, error)
}

func (s *browseFixture) Search(ctx context.Context, text string) ([]sources.MangaCard, error) {
	return s.fetch(ctx, "search", text, 1)
}
func (s *browseFixture) GetPopular(ctx context.Context, page int) ([]sources.MangaCard, error) {
	return s.fetch(ctx, "popular", "", page)
}
func (s *browseFixture) GetLatest(ctx context.Context, page int) ([]sources.MangaCard, error) {
	return s.fetch(ctx, "latest", "", page)
}

// JM 也仅允许内存回放，未设夹具时拒绝一切请求。
type browseTransport func(*http.Request) string

func (f browseTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	if f == nil {
		return nil, errors.New("未设置 JM 夹具")
	}
	html := f(req)
	return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(html)), ContentLength: int64(len(html))}, nil
}

func browseServer(t *testing.T, transport browseTransport, src ...sources.Source) *Server {
	t.Helper()
	jm, err := jmgo.NewClient(jmgo.Options{Transport: transport})
	baselineCheck(t, err)
	if src == nil {
		src = []sources.Source{}
	}
	srv, err := StartServer(ServiceOptions{DataDir: t.TempDir(), GeneralSources: src, JMClient: jm})
	baselineCheck(t, err)
	t.Cleanup(srv.Stop)
	return srv
}

func browseGET(t *testing.T, srv *Server, path string, status int) *http.Response {
	t.Helper()
	req, err := http.NewRequestWithContext(t.Context(), http.MethodGet, "http://"+srv.Addr()+"/v1/"+path, nil)
	baselineCheck(t, err)
	if status != http.StatusUnauthorized {
		req.Header.Set("X-Jove-Token", srv.Token())
	}
	resp, err := (&http.Client{Timeout: 5 * time.Second}).Do(req)
	baselineCheck(t, err)
	t.Cleanup(func() { resp.Body.Close() })
	if resp.StatusCode != status {
		t.Fatalf("HTTP %d，期望 %d", resp.StatusCode, status)
	}
	return resp
}

func browseLine(t *testing.T, r *bufio.Reader, kind string) browseResult {
	t.Helper()
	line, err := r.ReadBytes('\n')
	baselineCheck(t, err)
	var fields map[string]json.RawMessage
	baselineCheck(t, json.Unmarshal(line, &fields))
	if string(fields["type"]) != `"`+kind+`"` || string(fields["requestId"]) != `"test-7"` {
		t.Fatalf("流边界或请求归属异常：%s", line)
	}
	var result browseResult
	if kind == "sourceResult" {
		baselineCheck(t, json.Unmarshal(line, &result))
		if fields["latencyMs"] == nil || fields["sourceId"] == nil || result.Items == nil || result.LatencyMs < 0 {
			t.Fatalf("结果缺必填字段：%s", line)
		}
		for _, item := range result.Items {
			if item.SourceID != result.SourceID || item.BookKey != BookKey(result.SourceID, item.BookID) {
				t.Fatalf("卡片与来源不符：%s", line)
			}
		}
	} else if kind == "done" {
		if _, err := r.ReadByte(); err != io.EOF {
			t.Fatal("结束事件后仍有数据或连接未正常关闭")
		}
	}
	return result
}

func openBrowse(t *testing.T, srv *Server, params string) (*http.Response, *bufio.Reader) {
	t.Helper()
	resp := browseGET(t, srv, "browse/stream?requestId=test-7&"+params, 200)
	if resp.Header.Get("Content-Type") != "application/x-ndjson" || !strings.Contains(resp.Header.Get("Cache-Control"), "no-store") {
		t.Fatal("流式响应类型或缓存策略不符")
	}
	r := bufio.NewReader(resp.Body)
	browseLine(t, r, "started")
	return resp, r
}

func browsePage(t *testing.T, srv *Server, params string) browseResult {
	t.Helper()
	_, r := openBrowse(t, srv, params)
	result := browseLine(t, r, "sourceResult")
	browseLine(t, r, "done")
	return result
}

func TestBrowseFastLastOpensDetailBeforeSlowAndDisconnectCancels(t *testing.T) {
	slow := &baselineSource{stubSource: &stubSource{name: "slow"}, delay: 3 * time.Second}
	stopped := make(chan error, 1)
	watch := &browseFixture{slow.stubSource, func(ctx context.Context, _, text string, _ int) ([]sources.MangaCard, error) {
		cards, err := slow.Search(ctx, text)
		stopped <- err
		return cards, err
	}}
	fast := &baselineSource{delay: 100 * time.Millisecond, stubSource: &stubSource{
		name: "fast", cards: []sources.MangaCard{{Title: "夜航", URL: "night"}},
		detail: sources.MangaInfo{Title: "夜航", URL: "night"}, chapters: []sources.Chapter{{Title: "第一话", URL: "ch1"}},
	}}
	broken := &baselineSource{stubSource: &stubSource{name: "broken", fail: true}, delay: 100 * time.Millisecond}
	srv := browseServer(t, nil, watch, broken, fast)
	resp, r := openBrowse(t, srv, "kind=search&query=night&sourceIds=slow,broken,fast")
	got := make(map[string]browseResult)
	for range 2 {
		result := browseLine(t, r, "sourceResult")
		got[result.SourceID] = result
	}
	first := got["fast"]
	if first.Status != "ok" || len(first.Items) != 1 || first.NextCursor != "" || got["broken"].Status != "error" {
		t.Fatalf("未独立返回快源和失败源：%+v", got)
	}
	// 不等待 done，直接用卡片身份发起第二条真实回环请求。
	item := first.Items[0]
	detail := browseGET(t, srv, "detail?source="+item.SourceID+"&id="+url.QueryEscape(item.BookID), 200)
	var d MangaDetail
	baselineCheck(t, json.NewDecoder(detail.Body).Decode(&d))
	if d.Title != "夜航" || len(d.Chapters) != 1 || len(stopped) != 0 {
		t.Fatal("慢源结束前未能打开快源详情")
	}
	baselineCheck(t, resp.Body.Close())
	select {
	case err := <-stopped:
		if !errors.Is(err, context.Canceled) {
			t.Fatalf("断流未取消上游：%v", err)
		}
	case <-time.After(time.Second):
		t.Fatal("断流后仍在等待慢源")
	}
}

func TestBrowseDisableCancelsAllMatchingStreamsOnly(t *testing.T) {
	entered := make(chan context.Context, 3)
	release := make(chan struct{})
	defer close(release)
	blocked := &browseFixture{&stubSource{name: "blocked"}, func(ctx context.Context, _, _ string, _ int) ([]sources.MangaCard, error) {
		entered <- ctx
		<-release // 模拟不响应取消且迟到成功的适配器。
		return []sources.MangaCard{{Title: "迟到", URL: "late"}}, nil
	}}
	allowOther := make(chan struct{})
	other := &browseFixture{&stubSource{name: "other"}, func(ctx context.Context, _, _ string, _ int) ([]sources.MangaCard, error) {
		select {
		case <-allowOther:
			return nil, nil
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}}
	srv := browseServer(t, nil, blocked, other)
	_, first := openBrowse(t, srv, "kind=popular&sourceIds=blocked,other")
	_, second := openBrowse(t, srv, "kind=latest&sourceIds=blocked")
	var contexts [2]context.Context
	for i := range contexts {
		select {
		case contexts[i] = <-entered:
		case <-time.After(time.Second):
			t.Fatal("并行请求未启动")
		}
	}
	_, err := srv.Service().SetSourceEnabled("blocked", false)
	baselineCheck(t, err)
	for i, r := range []*bufio.Reader{first, second} {
		result := browseLine(t, r, "sourceResult")
		if contexts[i].Err() != context.Canceled || result.SourceID != "blocked" || result.Status != "error" || !strings.Contains(result.Error, "停用") || len(result.Items) != 0 {
			t.Fatalf("已停用来源未取消或仍发布结果：%+v", result)
		}
	}
	browseLine(t, second, "done")
	close(allowOther)
	if result := browseLine(t, first, "sourceResult"); result.SourceID != "other" || result.Status != "empty" {
		t.Fatalf("误取消了其他来源：%+v", result)
	}
	browseLine(t, first, "done")
	if result := browsePage(t, srv, "kind=search&query=x&sourceIds=blocked"); result.Status != "error" || len(entered) != 0 {
		t.Fatal("停用后重复调用了上游")
	}
}

func TestBrowsePagingPartialRetryAndSanitizedFailures(t *testing.T) {
	var calls, attempts atomic.Int32
	fixture := &browseFixture{&stubSource{name: "feed"}, func(_ context.Context, kind, text string, page int) ([]sources.MangaCard, error) {
		calls.Add(1)
		item := sources.MangaCard{Title: fmt.Sprintf("%s-%d", kind, page), URL: "edition-1"}
		if page == 3 {
			return nil, nil
		}
		if kind == "latest" && page == 2 && attempts.Add(1) == 1 {
			return []sources.MangaCard{item}, sources.ErrPartialListing
		}
		if text == "secret" {
			return nil, errors.New("GET https://fixture.invalid/?q=" + text)
		}
		return []sources.MangaCard{item, item, {Title: item.Title, URL: "edition-2"}}, nil
	}}
	srv := browseServer(t, nil, fixture)
	popular := browsePage(t, srv, "kind=popular&sourceIds=feed,feed")
	if popular.Status != "ok" || len(popular.Items) != 2 || popular.NextCursor != "2" {
		t.Fatalf("来源或作品身份去重错误：%+v", popular)
	}
	next := browsePage(t, srv, "kind=popular&sourceIds=feed&cursor="+popular.NextCursor)
	if next.NextCursor != "3" || len(next.Items) != 2 || next.Items[0].Title != "popular-2" {
		t.Fatalf("榜单未取指定页：%+v", next)
	}
	if empty := browsePage(t, srv, "kind=popular&sourceIds=feed&cursor=3"); empty.Status != "empty" || empty.NextCursor != "" {
		t.Fatalf("空页继续翻页：%+v", empty)
	}
	partial := browsePage(t, srv, "kind=latest&sourceIds=feed&cursor=2")
	if partial.Status != "partial" || len(partial.Items) != 1 || partial.Items[0].Title != "latest-2" || partial.Error == "" {
		t.Fatalf("丢失残缺页可用结果或错误：%+v", partial)
	}
	retry := browsePage(t, srv, "kind=latest&sourceIds=feed&cursor=2")
	if retry.Status != "ok" || len(retry.Items) != 2 || retry.NextCursor != "3" || attempts.Load() != 2 {
		t.Fatalf("未按原游标单独重试残缺页：%+v", retry)
	}
	failure := browsePage(t, srv, "kind=search&sourceIds=feed&query=secret")
	if failure.Status != "error" || failure.Error == "" || strings.Contains(failure.Error, "secret") || strings.Contains(failure.Error, "https:") {
		t.Fatalf("失败未脱敏：%+v", failure)
	}
	for _, query := range []string{"search&cursor=2", "tag", "id"} {
		result := browsePage(t, srv, "sourceIds=feed&query=1234&kind="+query)
		if result.Status != "error" || result.NextCursor != "" {
			t.Fatalf("不支持的操作未拒绝：%+v", result)
		}
	}
	if calls.Load() != 6 {
		t.Fatalf("不支持的操作或重复来源也请求了上游：%d", calls.Load())
	}
}

func TestBrowseRetryOnlyFailedSource(t *testing.T) {
	var success, retries atomic.Int32
	good := &browseFixture{&stubSource{name: "good"}, func(context.Context, string, string, int) ([]sources.MangaCard, error) {
		success.Add(1)
		return []sources.MangaCard{{Title: "同名", URL: "book"}}, nil
	}}
	flaky := &browseFixture{&stubSource{name: "flaky"}, func(_ context.Context, _, query string, _ int) ([]sources.MangaCard, error) {
		if retries.Add(1) == 1 {
			panic("解析失败：" + query)
		}
		return []sources.MangaCard{{Title: "同名", URL: "book"}}, nil
	}}
	srv := browseServer(t, nil, good, flaky)
	_, r := openBrowse(t, srv, "kind=search&query=secret&sourceIds=good,flaky")
	got := map[string]browseResult{}
	for range 2 {
		result := browseLine(t, r, "sourceResult")
		got[result.SourceID] = result
	}
	browseLine(t, r, "done")
	if got["good"].Status != "ok" || got["flaky"].Status != "error" || strings.Contains(got["flaky"].Error, "secret") {
		t.Fatal("单源异常未隔离或未脱敏")
	}
	retry := browsePage(t, srv, "kind=search&query=secret&sourceIds=flaky")
	if retry.Status != "ok" || success.Load() != 1 || retries.Load() != 2 {
		t.Fatal("单独重试失败源时重复查询了其他来源")
	}
}

func TestBrowseJMExplicitIDTagAndNumericKeyword(t *testing.T) {
	var calls atomic.Int32
	srv := browseServer(t, func(req *http.Request) string {
		calls.Add(1)
		q := req.URL.Query()
		if req.URL.Path == "/album/1234/" {
			return `<b class="number">JM1234</b><h1 id="book-name">编号</h1>`
		}
		if req.URL.Path == "/search/photos" && q.Get("search_query") == "1234" {
			if q.Get("main_tag") == "0" && q.Get("page") == "1" {
				return `<div class="list-col"><a href="/album/5678/" title="关键词"></a></div>`
			}
			if q.Get("main_tag") == "3" && q.Get("page") == "2" {
				return `<div class="list-col"><a href="/album/6789/" title="标签"></a></div><div class="list-col"><a href="/album/bad/"></a></div>`
			}
		}
		return ""
	})
	for _, tc := range []struct{ params, title, status, cursor string }{
		{"search&query=1234", "关键词", "ok", "2"},
		{"id&query=JM1234", "编号", "ok", ""},
		{"tag&query=1234&cursor=2", "标签", "partial", ""},
	} {
		result := browsePage(t, srv, "sourceIds=JM&kind="+tc.params)
		if result.Status != tc.status || result.NextCursor != tc.cursor || len(result.Items) != 1 || result.Items[0].Title != tc.title {
			t.Fatalf("JM 查询分派不符：%+v", result)
		}
	}
	result := browsePage(t, srv, "sourceIds=JM&kind=id&query=1234&cursor=2")
	if result.Status != "error" || calls.Load() != 3 {
		t.Fatal("编号直查不应再次翻页")
	}
}

func TestBrowseTimeoutDoesNotWaitForLateSuccess(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		gate := make(chan struct{})
		fixture := &browseFixture{&stubSource{name: "late"}, func(context.Context, string, string, int) ([]sources.MangaCard, error) {
			<-gate
			return []sources.MangaCard{{Title: "迟到", URL: "late"}}, nil
		}}
		s := &Service{store: &LocalStore{}, generalMap: map[string]sources.Source{"late": fixture}}
		results := make(chan browseResult, 2)
		s.startBrowse(t.Context(), "late", browseQuery{kind: "popular", page: 1}, results)
		result := <-results
		close(gate)
		synctest.Wait()
		if result.Status != "error" || !strings.Contains(result.Error, "超时") || len(results) != 0 || len(s.browse.active) != 0 {
			t.Fatalf("超时仍有残留请求或迟到结果：%+v", result)
		}
	})
}

func TestBrowseRejectsInvalidRequests(t *testing.T) {
	srv := browseServer(t, nil)
	browseGET(t, srv, "browse/stream?requestId=q&kind=popular&sourceIds=JM", 401)
	for _, invalid := range []string{
		"kind=popular&sourceIds=JM", "requestId=q&kind=latest", "requestId=q&kind=search&sourceIds=JM",
		"requestId=q&kind=bad&sourceIds=JM", "requestId=q&kind=latest&sourceIds=JM,other&cursor=2",
		"requestId=q&kind=popular&sourceIds=JM&cursor=1", "requestId=q&kind=latest&sourceIds=JM&cursor=abc",
	} {
		browseGET(t, srv, "browse/stream?"+invalid, 400)
	}
}
