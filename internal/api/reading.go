package api

import (
	"context"
	"errors"
	"strconv"
	"strings"
	"time"

	"jovecomic/internal/httpclient"
	"jovecomic/internal/sources"
)

// 源站授权变化后旧结果只存在于过期命名空间，不会覆盖新身份读取的内容。
func (s *Server) resourceKey(src sources.Source, raw string) string {
	var name string
	if src != nil {
		name = src.Name()
	}
	return strconv.FormatUint(s.sourceEpoch.Load(), 10) + "\x00" + name + "\x00" + raw
}

func (s *Server) image(ctx context.Context, src sources.Source, raw string, cover, visible bool) ([]byte, string, error) {
	if s.jm.Enabled() && raw != "" && s.jm.NormalizeCover(raw) == raw {
		src = s.jm
	}
	if src != nil && src.Name() == "JMComic" && (raw == "" || src.NormalizeCover(raw) != raw) {
		return nil, "", errors.New("JM 图片不属于当前提供方")
	}
	key := s.resourceKey(src, raw)
	if cover {
		key = "cover:" + key
	}
	return s.imgCache.GetOrFetch(ctx, key, visible, func(shared context.Context, promote <-chan struct{}) ([]byte, string, error) {
		shared = httpclient.WithReaderPriority(shared, promote)
		var referer string
		if src != nil {
			referer = strings.TrimRight(src.BaseURL(), "/") + "/"
		}
		data, ct, err := s.engine.DownloadBytes(shared, raw, referer)
		if err != nil && cover && src != nil && shared.Err() == nil {
			if alt := src.AlternateCoverURL(raw); alt != "" && alt != raw {
				return s.engine.DownloadBytes(shared, alt, referer)
			}
		}
		return data, ct, err
	})
}

// 下载仍取最新的章节清单，只从本次授权的正文缓存复用清单中完全相同的 URL。
type downloadOrigin struct {
	sources.Source
	prefix string
	server *Server
}

func (s *Server) downloadSource(src sources.Source) downloadOrigin {
	return downloadOrigin{src, s.resourceKey(src, ""), s}
}

func (d downloadOrigin) CachedPage(raw string) ([]byte, string, bool) {
	if d.server.imgCache == nil || d.server.resourceKey(d.Source, "") != d.prefix {
		return nil, "", false
	}
	return d.server.imgCache.Get(d.prefix + raw)
}

// 首页封面与章节预读共用后台预算，不能每个标签页各起一组并发。
func (s *Server) warmImage(ctx context.Context, src sources.Source, raw string, cover bool) {
	if s.prefetch != nil {
		select {
		case s.prefetch <- struct{}{}:
			defer func() { <-s.prefetch }()
		case <-ctx.Done():
			return
		}
	}
	ctx, cancel := context.WithTimeout(ctx, 18*time.Second)
	defer cancel()
	_, _, _ = s.image(ctx, src, raw, cover, false)
}
