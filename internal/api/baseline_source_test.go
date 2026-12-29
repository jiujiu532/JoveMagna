package api

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"image"
	"image/png"
	"net/http"
	"net/http/httptest"
	"slices"
	"sync"
	"testing"
	"time"

	"jovecomic/internal/sources"
)

const (
	baselineChapters = 3
	baselinePages    = 6
	baselineFault    = baselinePages + 2 // 第二章第三页，索引从 0 开始
	baselineDelay    = 40 * time.Millisecond
)

// 无压缩 PNG，像素随页序变化。清单不依赖回环端口、时间或随机数。
func baselineImages(t *testing.T) [][]byte {
	pages := make([][]byte, baselineChapters*baselinePages)
	enc := png.Encoder{CompressionLevel: png.NoCompression}
	for i := range pages {
		img := image.NewGray(image.Rect(0, 0, 32, 32))
		for p := range img.Pix {
			img.Pix[p] = byte(i*13 + p)
		}
		var buf bytes.Buffer
		if err := enc.Encode(&buf, img); err != nil {
			t.Fatal("生成基线图片失败")
		}
		pages[i] = buf.Bytes()
	}
	return pages
}

type baselineCounters struct {
	SourceCalls int   `json:"source_calls"`
	FirstReady  int64 `json:"first_source_ready_us"`
	LastReady   int64 `json:"last_source_ready_us"`
	Requests    int   `json:"image_requests"`
	FirstImage  int64 `json:"first_image_request_us"`
	Bytes       int   `json:"image_bytes"`
	Errors      int   `json:"image_errors"`
}

type baselineOrigin struct {
	scenario string
	base     string
	chapters []sources.Chapter
	pages    [][]byte
	blocked  chan struct{}
	release  chan struct{}

	mu     sync.Mutex
	start  time.Time
	counts baselineCounters
}

func newBaselineOrigin(t *testing.T, scenario string, pages [][]byte) *baselineOrigin {
	o := &baselineOrigin{scenario: scenario, pages: pages, blocked: make(chan struct{}, 1), release: make(chan struct{}, 1)}
	mux := http.NewServeMux()
	for i := range pages {
		mux.HandleFunc(fmt.Sprintf("GET /%d.png", i), func(w http.ResponseWriter, r *http.Request) {
			o.serveImage(w, r, i)
		})
	}
	host := httptest.NewServer(mux)
	t.Cleanup(host.Close)
	t.Cleanup(func() { close(o.release) })
	o.base = host.URL
	for n := 1; n <= baselineChapters; n++ {
		o.chapters = append(o.chapters, sources.Chapter{Title: fmt.Sprintf("c%d", n), URL: fmt.Sprintf("%s/c%d", o.base, n)})
	}
	return o
}

func (o *baselineOrigin) begin() {
	o.mu.Lock()
	defer o.mu.Unlock()
	o.counts = baselineCounters{}
	o.start = time.Now()
}

func (o *baselineOrigin) snapshot() baselineCounters {
	o.mu.Lock()
	defer o.mu.Unlock()
	return o.counts
}

func (o *baselineOrigin) ready() {
	o.mu.Lock()
	defer o.mu.Unlock()
	o.counts.SourceCalls++
	o.counts.LastReady = time.Since(o.start).Microseconds()
	if o.counts.SourceCalls == 1 {
		o.counts.FirstReady = o.counts.LastReady
	}
}

func (o *baselineOrigin) serveImage(w http.ResponseWriter, r *http.Request, i int) {
	o.mu.Lock()
	o.counts.Requests++
	if o.counts.Requests == 1 {
		o.counts.FirstImage = time.Since(o.start).Microseconds()
	}
	missing := o.scenario == "missing" && i == baselineFault
	if missing {
		o.counts.Errors++
	}
	o.mu.Unlock()
	if missing {
		w.WriteHeader(http.StatusNotFound)
		return
	}
	if o.scenario == "slow_first" && i == 0 {
		time.Sleep(baselineDelay)
	}
	// 混合负载留住最后一页；取消时留住整章，避免并发顺序改变落盘清单。
	if (o.scenario == "mixed" && i == len(o.pages)-1) || (o.scenario == "cancel" && i >= len(o.pages)-baselinePages) {
		select {
		case o.blocked <- struct{}{}:
		default:
		}
		select {
		case <-o.release:
		case <-r.Context().Done():
			return
		}
	}
	w.Header().Set("Content-Type", "image/png")
	n, _ := w.Write(o.pages[i])
	o.mu.Lock()
	o.counts.Bytes += n
	o.mu.Unlock()
}

type baselineSource struct {
	*baselineOrigin
	id string
}

func (s baselineSource) Name() string                     { return s.id }
func (s baselineSource) BaseURL() string                  { return s.base }
func (s baselineSource) Icon() string                     { return "" }
func (s baselineSource) ProbePath() string                { return "/" }
func (s baselineSource) SupportsRemoteFavorites() bool    { return false }
func (s baselineSource) NormalizeCover(raw string) string { return raw }
func (s baselineSource) AlternateCoverURL(string) string  { return "" }
func (s baselineSource) GetRemoteFavorites(context.Context) sources.RemoteFavoritesResult {
	return sources.RemoteFavoritesResult{}
}

func (s baselineSource) cards() ([]sources.MangaCard, error) {
	if s.scenario == "slow_source" && s.id == "b" {
		time.Sleep(baselineDelay)
	}
	s.ready()
	return []sources.MangaCard{{Title: "fixture" + s.id, URL: s.base + "/" + s.id, Source: s.id}}, nil
}

func (s baselineSource) Search(context.Context, string) ([]sources.MangaCard, error) {
	return s.cards()
}
func (s baselineSource) GetPopular(context.Context, int) ([]sources.MangaCard, error) {
	return s.cards()
}
func (s baselineSource) GetLatest(context.Context, int) ([]sources.MangaCard, error) {
	return s.cards()
}

func (s baselineSource) GetMangaInfo(_ context.Context, raw string) (sources.MangaInfo, error) {
	s.ready()
	return sources.MangaInfo{URL: raw, MangaID: s.id, Source: s.id}, nil
}

func (s baselineSource) GetChapters(_ context.Context, raw, id string) ([]sources.Chapter, error) {
	s.ready()
	if id != s.id || raw != s.base+"/"+s.id {
		return nil, errors.New("作品与来源不匹配")
	}
	return slices.Clone(s.chapters), nil
}

func (s baselineSource) imageURL(i int) string { return fmt.Sprintf("%s/%d.png", s.base, i) }

func (s baselineSource) GetChapterImages(_ context.Context, raw string) ([]string, error) {
	ch := slices.IndexFunc(s.chapters, func(c sources.Chapter) bool { return c.URL == raw })
	if ch < 0 {
		return nil, errors.New("未知章节")
	}
	if s.scenario == "slow_last" && ch == len(s.chapters)-1 {
		time.Sleep(baselineDelay)
	}
	urls := make([]string, baselinePages)
	for p := range urls {
		urls[p] = s.imageURL(ch*baselinePages + p)
	}
	s.ready()
	return urls, nil
}
