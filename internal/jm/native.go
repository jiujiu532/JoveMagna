package jm

import (
	"context"
	"errors"
	"net/http"
	"strings"
	"time"

	"jmgo.invalid/jmgo"

	"jovecomic/internal/cache"
	"jovecomic/internal/httpclient"
	"jovecomic/internal/sources"
)

// NativeOptions 只在启动时使用。Transport 供离线合成测试注入，不从请求或业务配置读取。
type NativeOptions struct {
	Media      bool
	AllowWrite string
	Transport  http.RoundTripper `json:"-"`
}

type nativeClient struct {
	sdk     *jmgo.Client
	media   bool
	account *nativeAccount
	details cache.Loader[jmgo.Album]
	lists   cache.Loader[[]entry]
	pages   cache.Loader[[]nativePage]
}

// NewNative 只构造进程内客户端。缓存与身份关联归本站，来源协议由独立库处理。
func NewNative(opts NativeOptions) (*Client, error) {
	var actions []string
	if opts.AllowWrite != "" {
		actions = strings.Split(opts.AllowWrite, ",")
	}
	n := &nativeClient{media: opts.Media}
	sdk, err := jmgo.NewClient(jmgo.Options{
		Media: opts.Media, AllowWrite: actions, Transport: opts.Transport,
		CacheAlbum: func(ctx context.Context, id string, fetch func(context.Context) (jmgo.Album, error)) (jmgo.Album, error) {
			return n.details.Load(ctx, id, time.Minute, 8*time.Second, fetch)
		},
	})
	if err != nil {
		return nil, errors.New("--jm-allow-write 仅接受 checkin,comment,reply,favorite,unfavorite 的逗号分隔子集")
	}
	n.sdk, n.account = sdk, newNativeAccount(sdk)
	return &Client{base: origin + "/v1", native: n}, nil
}

// Login 在服务器启动时使用一次；登录成功后仍须在已登录的本站设备上确认关联。
func (c *Client) Login(ctx context.Context, username string, password []byte) error {
	if !c.IsNative() {
		return ErrDisabled
	}
	return c.native.account.login(ctx, username, password)
}

// 旧提供方和站点路由按本站哨兵错误判断；发送后取消也必须优先保留写入未知。
func nativeError(err error) error {
	switch {
	case err == nil:
		return nil
	case errors.Is(err, jmgo.ErrUnknown):
		return ErrUnknown
	case errors.Is(err, jmgo.ErrIdentity):
		return ErrIdentity
	case errors.Is(err, jmgo.ErrCheckin):
		return ErrCheckin
	case errors.Is(err, jmgo.ErrRejected):
		return ErrRejected
	case errors.Is(err, jmgo.ErrUnsupported):
		return ErrUnsupported
	case errors.Is(err, jmgo.ErrInvalid):
		return ErrInvalid
	case errors.Is(err, jmgo.ErrPartialListing):
		return sources.ErrPartialListing
	case errors.Is(err, jmgo.ErrBrokenImage):
		return httpclient.ErrBrokenImage
	case errors.Is(err, context.Canceled):
		return context.Canceled
	case errors.Is(err, context.DeadlineExceeded):
		return context.DeadlineExceeded
	default:
		return ErrUnavailable
	}
}
