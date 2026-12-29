// Package jmgo 提供受限的 JM 网页客户端。构造客户端不会发起请求、创建服务或读写用户文件。
// 零值选项仅允许公开目录读取；媒体和账号写入分别显式启用。仅用于已获授权的服务和内容。
package jmgo

import (
	"bytes"
	"context"
	"crypto/tls"
	"encoding/base64"
	"errors"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/PuerkitoBio/goquery"
)

// Version 是库版本，与消费方版本无关。
const Version = "0.1.0"

const (
	webOrigin = "https://18comic.vip"
	htmlLimit = 2 << 20
)

// Options 在构造时读取一次。Transport 仅用于可信传输实现或离线测试，不得自行重试写操作。
// CacheAlbum 可选，须按客户端隔离，保留完整快照，仅缓存成功结果；默认不缓存。
type Options struct {
	Media      bool
	AllowWrite []string
	Transport  http.RoundTripper
	CacheAlbum func(ctx context.Context, id string, fetch func(context.Context) (Album, error)) (Album, error)
}

// Client 可并发读取公开数据。应通过 NewClient 创建并复用；不持有任何登录会话。
type Client struct {
	web, images *http.Client
	media       bool
	writes      map[string]bool
	cacheAlbum  func(context.Context, string, func(context.Context) (Album, error)) (Album, error)
}

// NewClient 使用独立连接池，不自动跳转。写白名单只接受 checkin、favorite、unfavorite、comment、reply。
func NewClient(opts Options) (*Client, error) {
	writes := make(map[string]bool, len(opts.AllowWrite))
	for _, action := range opts.AllowWrite {
		switch action {
		case "checkin", "favorite", "unfavorite", "comment", "reply":
			writes[action] = true
		default:
			return nil, ErrInvalid
		}
	}
	tr := opts.Transport
	if tr == nil {
		tr = &http.Transport{ForceAttemptHTTP2: true, MaxIdleConnsPerHost: 16, MaxConnsPerHost: 24, IdleConnTimeout: 90 * time.Second, TLSHandshakeTimeout: 6 * time.Second, TLSClientConfig: &tls.Config{MinVersion: tls.VersionTLS12}}
	}
	httpClient := func(timeout time.Duration) *http.Client {
		return &http.Client{Transport: tr, Timeout: timeout, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	}
	return &Client{web: httpClient(8 * time.Second), images: httpClient(25 * time.Second), media: opts.Media, writes: writes, cacheAlbum: opts.CacheAlbum}, nil
}

// Allows 只反映配置的写权限，不代表账号有效，也不触发网络请求。
func (c *Client) Allows(action string) bool { return c != nil && c.writes[action] }

// CloseIdleConnections 释放共享传输的空闲连接，不中断进行中的操作，也不关闭账号会话。
func (c *Client) CloseIdleConnections() {
	if c != nil && c.web != nil {
		c.web.CloseIdleConnections()
	}
}

var (
	decimal          = regexp.MustCompile(`^[0-9]{1,32}$`)
	token            = regexp.MustCompile(`^[A-Za-z0-9._:-]{1,128}$`)
	accountChallenge = regexp.MustCompile(`(?i)<title>\s*Just a moment\.\.\.\s*</title>|\bid\s*=\s*["']challenge-form["']`)
	wrappedHTML      = regexp.MustCompile(`const\s+html\s*=\s*base64DecodeUtf8\("([A-Za-z0-9+/=]+)"\)`)
)

func number(s string) string {
	if !decimal.MatchString(s) {
		return ""
	}
	return strings.TrimLeft(s, "0")
}

func labels(values []string) []string {
	out := make([]string, 0, len(values))
	seen := make(map[string]bool, len(values))
	for _, v := range values {
		v = strings.TrimSpace(v)
		if v != "" && !seen[v] {
			out = append(out, v)
			seen[v] = true
		}
	}
	return out
}

// 传输错误可能包含请求地址。仅保留取消和超时语义，不返回底层错误文本。
func transportError(ctx context.Context, err error) error {
	if ctx.Err() != nil {
		return ctx.Err()
	}
	if errors.Is(err, context.Canceled) {
		return context.Canceled
	}
	if errors.Is(err, context.DeadlineExceeded) {
		return context.DeadlineExceeded
	}
	return ErrUnavailable
}

func nativeBody(ctx context.Context, res *http.Response, limit int64, shortBody error) ([]byte, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if res.StatusCode != http.StatusOK || res.Header.Get("Content-Range") != "" || res.ContentLength > limit || strings.EqualFold(res.Header.Get("Cf-Mitigated"), "challenge") {
		return nil, ErrUnavailable
	}
	data, err := io.ReadAll(io.LimitReader(res.Body, limit+1))
	if ctx.Err() != nil {
		return nil, ctx.Err()
	}
	if errors.Is(err, io.ErrUnexpectedEOF) || (err == nil && int64(len(data)) < res.ContentLength) {
		return nil, shortBody
	}
	if err != nil {
		return nil, transportError(ctx, err)
	}
	if len(data) == 0 || int64(len(data)) > limit || (res.ContentLength >= 0 && int64(len(data)) != res.ContentLength) {
		return nil, ErrUnavailable
	}
	return data, nil
}

// 仅接受搜索页转至同站具体作品。提取编号后另行构造固定路径；不访问 Location 指定的地址。
func (c *Client) document(ctx context.Context, path string, q url.Values) (*goquery.Document, string, error) {
	if err := ctx.Err(); err != nil {
		return nil, "", err
	}
	target := webOrigin + path
	if len(q) > 0 {
		target += "?" + q.Encode()
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, target, nil)
	if err != nil {
		return nil, "", ErrInvalid
	}
	req.Header.Set("Accept", "text/html")
	res, err := c.web.Do(req)
	if err != nil {
		return nil, "", transportError(ctx, err)
	}
	defer res.Body.Close()
	if path == "/search/photos" && res.Header.Get("Cf-Mitigated") == "" {
		switch res.StatusCode {
		case 301, 302, 303, 307, 308:
			u, err := req.URL.Parse(res.Header.Get("Location"))
			if err == nil && u.Scheme == "https" && u.Host == req.URL.Host && u.User == nil {
				rest, ok := strings.CutPrefix(u.EscapedPath(), "/album/")
				id, _, _ := strings.Cut(rest, "/")
				if ok && number(id) != "" {
					return nil, number(id), nil
				}
			}
			return nil, "", ErrUnavailable
		}
	}
	raw, err := nativeBody(ctx, res, htmlLimit, ErrUnavailable)
	if err != nil {
		return nil, "", err
	}
	doc, err := nativeHTML(raw)
	return doc, "", err
}

// 仅解开公开文档的静态正文包装，不执行页面脚本。
func nativeHTML(raw []byte) (*goquery.Document, error) {
	if accountChallenge.Match(raw) {
		return nil, ErrUnavailable
	}
	if m := wrappedHTML.FindSubmatch(raw); m != nil {
		var err error
		raw, err = base64.StdEncoding.DecodeString(string(m[1]))
		if err != nil || accountChallenge.Match(raw) {
			return nil, ErrUnavailable
		}
	}
	if !utf8.Valid(raw) {
		return nil, ErrUnavailable
	}
	doc, err := goquery.NewDocumentFromReader(bytes.NewReader(raw))
	if err != nil || doc.Find("#challenge-form").Length() != 0 {
		return nil, ErrUnavailable
	}
	return doc, nil
}
