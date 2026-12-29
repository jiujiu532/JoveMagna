package api

import (
	"bytes"
	"net/url"
	"testing"

	"jovecomic/internal/cache"
	"jovecomic/internal/config"
	"jovecomic/internal/downloader"
	"jovecomic/internal/httpclient"
	"jovecomic/internal/sources"
	"jovecomic/internal/store"
)

// 先从正式图片代理读完同一份清单，再计时。两条路径的缓存预置和文件夹均相互独立。
func TestReadThenDownload(t *testing.T) {
	for _, op := range []string{"disk", "zip"} {
		t.Run(op, func(t *testing.T) {
			o := newBaselineOrigin(t, "read_cache", baselineImages(t))
			src := baselineSource{o, "a"}
			cfg := config.NewManagerAt(t.TempDir())
			c := cfg.Get()
			engine := httpclient.NewEngine(c.PerHostConcurrency)
			s := &Server{
				cfg: cfg, engine: engine, favs: store.NewFavoritesStore(cfg.Dir()),
				dl:      downloader.NewManager(engine, c.ChapterConcurrency, c.ImageConcurrency),
				sources: []sources.Source{src}, imgCache: cache.NewImageCache(0, 0),
			}
			b := baselineRun{src, s, s.businessRoutes()}
			o.begin()
			for i, page := range o.pages {
				w := b.request(t, "/api/img-proxy?reader=1&source=a&url="+url.QueryEscape(src.imageURL(i)), nil, nil)
				if !bytes.Equal(w.Body.Bytes(), page) {
					t.Fatal("预置的正文原图与样本不符")
				}
			}
			if o.snapshot().Requests != len(o.pages) {
				t.Fatal("正文预置请求数不符")
			}
			b.download(t, op)
			if o.snapshot().Requests != 0 {
				t.Fatal("下载已读内容不应二次回源")
			}
		})
	}
}
