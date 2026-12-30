// Package jm 支持进程内的公开网页适配器和旧回环提供方。两者都不使用其他来源或本站的登录材料。
package jm

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/netip"
	"net/url"
	"path"
	"strconv"
	"strings"
	"sync"
	"time"
)

var (
	ErrDisabled    = errors.New("未启用 JM 来源")
	ErrInvalid     = errors.New("JM 请求参数无效")
	ErrUnavailable = errors.New("JM 提供方暂时不可用或返回了无效数据")
	ErrUnsupported = errors.New("JM 提供方未开放此项能力")
	ErrIdentity    = errors.New("JM 身份已变化或未关联，请刷新后核对账号")
	ErrOperation   = errors.New("JM 操作号冲突或重复投稿，请先核对结果")
	ErrCheckin     = errors.New("JM 今日已签到或签到状态尚未核实，请刷新后核对")
	ErrUnknown     = errors.New("JM 操作结果待核实，请先查看当前状态，不要重复提交")
	ErrRejected    = errors.New("JM 提供方未接受此次操作")
	ErrPreview     = errors.New("JM 预览已失效或选择已变化，请重新预览")
	ErrShelf       = errors.New("无法保存本站书架，请检查磁盘空间后重新确认")
)

// Client 由同一站主的各台设备共享。账号操作串行，普通来源读取不经过账号锁。
type Client struct {
	native *nativeClient
	base   string
	key    string
	http   *http.Client

	mu       sync.Mutex
	identity identity
	epoch    string
	attempts map[string]attempt
	previews map[string]preview
}

// New 不探测网络。localhost 固定到回环地址，禁止通过名称解析或系统代理改道。
func New(endpoint string) (*Client, error) {
	return NewWithKey(endpoint, "")
}

func parseProvider(endpoint string) (*url.URL, error) {
	endpoint = strings.TrimSpace(endpoint)
	bad := errors.New("JM 提供方必须是无凭据、查询参数或片段的本机回环 HTTP(S) 地址")
	u, err := url.Parse(endpoint)
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.User != nil ||
		strings.ContainsAny(endpoint, "?#%\\") || strings.HasSuffix(u.Host, ":") {
		return nil, bad
	}
	if strings.EqualFold(u.Hostname(), "localhost") {
		u.Host = "127.0.0.1" + u.Host[len("localhost"):]
	}
	addr, err := netip.ParseAddr(u.Hostname())
	if err != nil || !addr.IsLoopback() || addr.Zone() != "" {
		return nil, bad
	}
	if p := u.Port(); p != "" {
		if n, err := strconv.ParseUint(p, 10, 16); err != nil || n == 0 {
			return nil, bad
		}
	}
	u.Path = strings.TrimSuffix(u.Path, "/")
	if u.Path != "" && (u.Path == "/" || path.Clean(u.Path) != u.Path || u.EscapedPath() != u.Path) {
		return nil, bad
	}
	return u, nil
}

// NewWithKey 的空密钥只用于未指定密钥文件的旧提供方。
func NewWithKey(endpoint, key string) (*Client, error) {
	if strings.TrimSpace(endpoint) == "" && key == "" {
		return &Client{}, nil
	}
	u, err := parseProvider(endpoint)
	if err != nil {
		return nil, err
	}
	if key != "" && !providerKey.MatchString(key) {
		return nil, errProviderKey
	}
	return &Client{
		base: u.String() + "/v1",
		key:  key,
		http: &http.Client{
			Transport: &http.Transport{IdleConnTimeout: 30 * time.Second},
			Timeout:   8 * time.Second,
			CheckRedirect: func(*http.Request, []*http.Request) error {
				return http.ErrUseLastResponse
			},
		},
	}, nil
}

func (c *Client) IsNative() bool     { return c != nil && c.native != nil }
func (c *Client) Enabled() bool      { return c != nil && (c.http != nil || c.native != nil) }
func (c *Client) MediaEnabled() bool { return c.Enabled() && (!c.IsNative() || c.native.media) }

func (c *Client) authorize(h http.Header) {
	if c.key != "" {
		h.Set("Authorization", "Bearer "+c.key)
	}
}

// AuthorizeMedia 比对原始地址，避免解析时丢失转义、空查询或片段，且只接受一个合法资源键。
func (c *Client) AuthorizeMedia(raw string, h http.Header) bool {
	if c.IsNative() || raw == "" || c.NormalizeCover(raw) != raw {
		return false
	}
	c.authorize(h)
	return true
}

// 路径只用内部常量，参数重新编码；不透传头、响应体、地址或网络错误。
func (c *Client) request(ctx context.Context, route string, query url.Values, body []byte, dst any) error {
	if c == nil || c.http == nil {
		return ErrDisabled
	}
	target := c.base + route
	if len(query) != 0 {
		target += "?" + query.Encode()
	}
	method := http.MethodGet
	if body != nil {
		method = http.MethodPost
	}
	req, err := http.NewRequestWithContext(ctx, method, target, bytes.NewReader(body))
	if err != nil {
		return ErrInvalid
	}
	c.authorize(req.Header)
	req.Header.Set("Accept", "application/json")
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
		req.GetBody = nil // 不提供可重放的投稿正文。
	}
	res, err := c.http.Do(req)
	if err != nil {
		return ErrUnavailable
	}
	defer res.Body.Close()
	switch res.StatusCode {
	case http.StatusOK:
	case http.StatusUnauthorized, http.StatusForbidden, http.StatusConflict:
		return ErrIdentity
	case http.StatusNotFound, http.StatusMethodNotAllowed, http.StatusNotImplemented:
		return ErrUnsupported
	case http.StatusBadRequest, http.StatusUnprocessableEntity:
		return ErrRejected
	default:
		return ErrUnavailable
	}
	const maxResponse = 2 << 20
	raw, err := io.ReadAll(io.LimitReader(res.Body, maxResponse+1))
	if err != nil || len(raw) > maxResponse || json.Unmarshal(raw, dst) != nil {
		return ErrUnavailable
	}
	return nil
}
