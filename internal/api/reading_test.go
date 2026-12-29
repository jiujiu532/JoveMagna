package api

import (
	"bytes"
	"context"
	"encoding/json"
	"net/url"
	"testing"

	"jovecomic/internal/cache"
	"jovecomic/internal/config"
	"jovecomic/internal/httpclient"
	"jovecomic/internal/sources"
	"jovecomic/internal/store"
)

type partialSource struct{ baselineSource }

func (s partialSource) GetPopular(ctx context.Context, page int) ([]sources.MangaCard, error) {
	cards, _ := s.baselineSource.GetPopular(ctx, page)
	return cards, sources.ErrPartialListing
}

func TestPartialListingNotCached(t *testing.T) {
	o := newBaselineOrigin(t, "normal", nil)
	src := partialSource{baselineSource{o, "a"}}
	s := &Server{cfg: config.NewManagerAt(t.TempDir()), sources: []sources.Source{src}}
	for range 2 {
		b := s.fetchBrowse(t.Context(), browseQuery{kind: "popular", page: 1}, nil)
		if !b.Done || len(b.Items) != 1 || b.Failed != 1 || len(s.listCache) != 0 {
			t.Fatal("补充返回失败时须展示已知卡片，但不能写入完整缓存")
		}
	}
}

func TestReadCachesRespectSourceAndAccess(t *testing.T) {
	o := newBaselineOrigin(t, "normal", baselineImages(t))
	src := baselineSource{o, "a"}
	s := &Server{
		cfg: config.NewManagerAt(t.TempDir()), favs: store.NewFavoritesStore(t.TempDir()),
		engine: httpclient.NewEngine(4), imgCache: cache.NewImageCache(0, 0),
		sources: []sources.Source{src, baselineSource{o, "b"}}, prefetch: make(chan struct{}, 2),
	}
	b := baselineRun{src, s, s.businessRoutes()}
	manga := o.base + "/a"
	chapter := url.QueryEscape(o.chapters[0].URL)
	first := src.imageURL(0)
	image := "&reader=1&url=" + url.QueryEscape(first)
	load := func(favorite bool, sourceCalls, imageRequests int) {
		t.Helper()
		b.begin()
		var result struct {
			Favorited bool
			Chapters  []sources.Chapter
		}
		b.request(t, "/api/manga?source=a&url="+url.QueryEscape(manga), nil, &result)
		if result.Favorited != favorite || len(result.Chapters) != baselineChapters {
			t.Fatal("详情缓存不应覆盖实时收藏状态或丢失章节")
		}
		b.request(t, "/api/popular?page=1", nil, nil)
		b.request(t, "/api/chapter-images?source=a&url="+chapter, nil, nil)
		res := b.request(t, "/api/img-proxy?source=a"+image, nil, nil)
		if !bytes.Equal(res.Body.Bytes(), o.pages[0]) {
			t.Fatal("正文图片内容发生变化")
		}
		if c := o.snapshot(); c.SourceCalls != sourceCalls || c.Requests != imageRequests {
			t.Fatalf("回源次数：%+v，预期 %d 次解析、%d 次取图", c, sourceCalls, imageRequests)
		}
	}
	payload, _ := json.Marshal(map[string]any{"source": "a", "urls": []string{first}})
	o.begin()
	b.request(t, "/api/img-prefetch?wait=1", payload, nil)
	if o.snapshot().Requests != 1 {
		t.Fatal("预读未到达模拟图片源")
	}
	load(false, 5, 0)
	s.favs.Add("sample", manga, "", "a", "")
	load(true, 0, 0)
	b.request(t, "/api/chapter-images?source=b&url="+chapter, nil, nil)
	b.request(t, "/api/img-proxy?source=b"+image, nil, nil)
	if c := o.snapshot(); c.SourceCalls != 1 || c.Requests != 1 {
		t.Fatal("不同来源不能共享同地址的章节和图片")
	}
	job := s.downloadSource(src)
	if _, _, ok := job.CachedPage(first); !ok {
		t.Fatal("同来源未复用已读原图")
	}
	s.sourceEpoch.Add(1)
	if _, _, ok := job.CachedPage(first); ok {
		t.Fatal("授权变化后不能使用旧的正文缓存")
	}
	load(true, 5, 1)
}

// 与旧版数组回包共用离线样本。首批是首个非空响应写入，不是客户端已经绘制。
func TestOfflineFirstBatch(t *testing.T) {
	o := newBaselineOrigin(t, "slow_source", nil)
	src := baselineSource{o, "a"}
	s := &Server{
		cfg: config.NewManagerAt(t.TempDir()), sources: []sources.Source{src, baselineSource{o, "b"}},
		listCache: make(map[string]listingCacheEntry),
	}
	b := baselineRun{src, s, s.businessRoutes()}
	for _, kind := range []string{"search", "popular", "latest"} {
		b.begin()
		w := b.serve(t, "/api/"+kind+"?q=fixture&page=1&stream=1", nil)
		if w.Code != 200 || !w.Flushed || w.first.IsZero() {
			t.Fatal("未写出分批响应")
		}
		dec := json.NewDecoder(w.Body)
		var first, last browseSnapshot
		if dec.Decode(&first) != nil || len(first.Items) != 1 || first.Items[0].Source != "a" || first.Done {
			t.Fatalf("%s 首批未单独返回可用来源", kind)
		}
		if dec.Decode(&last) != nil || !last.Done || len(last.Items) != 2 || last.Failed != 0 {
			t.Fatalf("%s 最终覆盖不全", kind)
		}
		b.report(t, kind, "stream", map[string]any{
			"first_batch_us": w.first.Sub(b.start).Microseconds(), "route_us": w.since(b.start), "cards": len(last.Items),
		})
	}
}
