package api

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"runtime"
	"slices"
	"testing"
	"time"

	"jovecomic/internal/cache"
	"jovecomic/internal/config"
	"jovecomic/internal/downloader"
	"jovecomic/internal/httpclient"
	"jovecomic/internal/sources"
	"jovecomic/internal/store"
)

func TestOfflineBaseline(t *testing.T) {
	pages := baselineImages(t)
	raw := bytes.Join(pages, nil)
	cfg := config.NewManagerAt(t.TempDir()).Get()
	baselineLog(t, map[string]any{
		"operation": "manifest", "chapters": baselineChapters, "pages_per_chapter": baselinePages,
		"original_bytes": len(raw), "sha256": fmt.Sprintf("%x", sha256.Sum256(raw)), "delay_ms": baselineDelay.Milliseconds(),
		"app": cfg.AppVersion, "go": runtime.Version(), "platform": runtime.GOOS + "/" + runtime.GOARCH,
		"chapter_slots": cfg.ChapterConcurrency, "image_slots": cfg.ImageConcurrency, "host_slots": cfg.PerHostConcurrency,
		"prewarm": false, "samples_per_case": 1,
	})

	// 下载器会启动常驻采样器，整轮串行共用一个；每个场景使用独立数据目录和应用缓存。
	engine := httpclient.NewEngine(cfg.PerHostConcurrency)
	dl := downloader.NewManager(engine, cfg.ChapterConcurrency, cfg.ImageConcurrency)
	run := func(op, scenario string) {
		t.Run(op+"/"+scenario, func(t *testing.T) {
			o := newBaselineOrigin(t, scenario, pages)
			src := baselineSource{o, "a"}
			cfg := config.NewManagerAt(t.TempDir())
			s := &Server{
				cfg: cfg, engine: engine, dl: dl, favs: store.NewFavoritesStore(cfg.Dir()),
				sources:  []sources.Source{src, baselineSource{o, "b"}},
				imgCache: cache.NewImageCache(0, 0), listCache: make(map[string]listingCacheEntry),
			}
			// 离线计时只覆盖业务处理；生产入口的站主校验由独立集成测试覆盖。
			b := baselineRun{src, s, s.businessRoutes()}
			if op == "read" {
				b.read(t)
			} else {
				b.download(t, op)
				if op == "disk" && scenario == "missing" {
					// 在下载计时和流量记录结束后再检查追更，避免多算目录请求。
					b.checkFailedUpdate(t)
				}
			}
		})
	}
	for _, scenario := range []string{"normal", "slow_source", "slow_first"} {
		run("read", scenario)
	}
	for _, scenario := range []string{"normal", "slow_first", "slow_last", "missing"} {
		run("disk", scenario)
		run("zip", scenario)
	}
	for _, scenario := range []string{"existing", "fragment", "mixed", "cancel"} {
		run("disk", scenario)
	}
}

type baselineRun struct {
	baselineSource
	server  *Server
	handler http.Handler
}

func baselineLog(t *testing.T, fields map[string]any) {
	t.Helper()
	fields["fixture"] = "offline-v1"
	raw, err := json.Marshal(fields)
	if err != nil {
		t.Fatal("基线指标编码失败")
	}
	t.Logf("BASELINE %s", raw)
}

func (b baselineRun) report(t *testing.T, op, state string, fields map[string]any) {
	t.Helper()
	fields["operation"], fields["scenario"], fields["cache"] = op, b.scenario, state
	fields["origin"] = b.snapshot()
	baselineLog(t, fields)
}

// 只记录处理器首次写正文和返回的时刻，不将它们视为终端接收或解码时间。
type baselineResponse struct {
	*httptest.ResponseRecorder
	start, first time.Time
	elapsed      time.Duration
}

// 与来源计时共用 begin 的零点，避免短请求里来源就绪偏移量超过整个操作耗时。
func (w *baselineResponse) since(start time.Time) int64 {
	return (w.start.Sub(start) + w.elapsed).Microseconds()
}

func (w *baselineResponse) Write(p []byte) (int, error) {
	if w.first.IsZero() && len(p) > 0 {
		w.first = time.Now()
	}
	return w.ResponseRecorder.Write(p)
}

func (b baselineRun) serve(t *testing.T, path string, payload []byte) *baselineResponse {
	t.Helper()
	method := http.MethodGet
	if payload != nil {
		method = http.MethodPost
	}
	r := httptest.NewRequestWithContext(t.Context(), method, path, bytes.NewReader(payload))
	if payload != nil {
		r.Header.Set("Content-Type", "application/json")
	}
	w := &baselineResponse{ResponseRecorder: httptest.NewRecorder(), start: time.Now()}
	b.handler.ServeHTTP(w, r)
	w.elapsed = time.Since(w.start)
	return w
}

func (b baselineRun) request(t *testing.T, path string, payload []byte, dst any) *baselineResponse {
	t.Helper()
	w := b.serve(t, path, payload)
	if w.Code != http.StatusOK {
		t.Fatalf("基线路由返回 HTTP %d", w.Code)
	}
	if dst != nil && json.Unmarshal(w.Body.Bytes(), dst) != nil {
		t.Fatal("基线路由未返回预期 JSON")
	}
	return w
}

func (b baselineRun) read(t *testing.T) {
	if b.scenario != "slow_first" {
		b.browse(t)
	}
	if b.scenario == "slow_source" {
		return
	}
	for _, state := range []string{"cold", "hot"} {
		for ch, op := range []string{"first", "switch"} {
			b.begin()
			fields := b.firstPage(t, ch)
			want := 1
			if state == "hot" {
				want = 0
			}
			if counts := b.snapshot(); counts.SourceCalls != want || counts.Requests != want {
				t.Fatal("地址或图片回源次数与分组不符")
			}
			b.report(t, op, state, fields)
		}
	}
}

func (b baselineRun) browse(t *testing.T) {
	for _, op := range []string{"search", "popular", "latest"} {
		path := "/api/" + op + "?page=1"
		states := []string{"cold", "hot"}
		if op == "search" {
			path, states = "/api/search?q=fixture", []string{"uncached"}
		}
		for _, state := range states {
			b.begin()
			var cards []sources.MangaCard
			w := b.request(t, path, nil, &cards)
			if len(cards) != 2 || cards[0].Source == cards[1].Source {
				t.Fatal("搜索或列表缺少来源")
			}
			for _, c := range cards {
				if (c.Source != "a" && c.Source != "b") || c.URL != b.base+"/"+c.Source || c.Title == "" {
					t.Fatal("卡片与来源不匹配")
				}
			}
			calls := b.snapshot().SourceCalls
			if (state == "hot" && calls != 0) || (state != "hot" && calls != 2) {
				t.Fatal("列表回源次数与分组不符")
			}
			b.report(t, op, state, map[string]any{"route_us": w.since(b.start), "cards": len(cards)})
		}
	}
	b.begin()
	var detail struct {
		Info     sources.MangaInfo
		Chapters []sources.Chapter
	}
	w := b.request(t, "/api/manga?source=a&url="+url.QueryEscape(b.base+"/a"), nil, &detail)
	if detail.Info.Source != b.id || !slices.Equal(detail.Chapters, b.chapters) {
		t.Fatal("详情章节清单不符")
	}
	b.report(t, "detail", "uncached", map[string]any{"route_us": w.since(b.start), "chapters": len(detail.Chapters)})
}

func (b baselineRun) firstPage(t *testing.T, ch int) map[string]any {
	t.Helper()
	var listing struct{ Images []string }
	start := b.start
	if b.scenario == "mixed" {
		// 混合场景中下载已开始，并行阅读有独立起点。
		start = time.Now()
	}
	urls := b.request(t, "/api/chapter-images?source=a&url="+url.QueryEscape(b.chapters[ch].URL), nil, &listing)
	if len(listing.Images) != baselinePages {
		t.Fatal("章节页数不符")
	}
	for i, raw := range listing.Images {
		if raw != b.imageURL(ch*baselinePages+i) {
			t.Fatal("章节图片地址或顺序不符")
		}
	}
	img := b.request(t, "/api/img-proxy?source=a&reader=1&url="+url.QueryEscape(listing.Images[0]), nil, nil)
	elapsed := time.Since(start)
	if !bytes.Equal(img.Body.Bytes(), b.pages[ch*baselinePages]) {
		t.Fatal("首图字节与目标章节不符")
	}
	return map[string]any{"addresses_us": urls.elapsed.Microseconds(), "proxy_us": img.elapsed.Microseconds(),
		"server_bytes_us": elapsed.Microseconds(), "valid_bytes": img.Body.Len()}
}
