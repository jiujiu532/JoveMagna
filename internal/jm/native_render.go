package jm

import (
	"context"
	"strconv"
	"strings"
)

// ReadMedia 只接受本站资源标识。清单过期时重新核对整个键，绝不把调用方地址传给 SDK。
func (c *Client) ReadMedia(ctx context.Context, raw string) ([]byte, error) {
	if !c.IsNative() || !c.native.media {
		return nil, ErrUnsupported
	}
	key, ok := strings.CutPrefix(raw, origin+"/v1/media/")
	parts := nativeKey.FindStringSubmatch(key)
	if !ok || parts == nil {
		return nil, ErrInvalid
	}
	if id := parts[1]; id != "" {
		data, err := c.native.sdk.Cover(ctx, id)
		return data, nativeError(err)
	}
	pages, err := c.native.manifest(ctx, parts[2], parts[3])
	if err != nil {
		return nil, err
	}
	i, _ := strconv.Atoi(parts[4])
	if i > len(pages) || pages[i-1].key != key {
		return nil, ErrRejected
	}
	data, err := c.native.sdk.ReadImage(ctx, pages[i-1].page)
	return data, nativeError(err)
}
