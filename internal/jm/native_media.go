package jm

import (
	"context"
	"fmt"
	"regexp"
	"time"

	"jmgo.invalid/jmgo"
)

var nativeKey = regexp.MustCompile(`^(?:nc-([1-9][0-9]{0,31})\.jpg|np-([1-9][0-9]{0,31})-([1-9][0-9]{0,31})-([1-9][0-9]{0,3})-[0-9a-f]{32}\.(?:jpg|jpeg|webp|png|gif))$`)

type nativePage struct {
	key  string
	page jmgo.Page
}

func (n *nativeClient) manifest(ctx context.Context, id, chapter string) ([]nativePage, error) {
	if !n.media {
		return nil, ErrUnsupported
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	return n.pages.Load(ctx, id+"/"+chapter, time.Minute, 14*time.Second, func(shared context.Context) ([]nativePage, error) {
		a, err := n.detail(shared, id)
		if err != nil {
			return nil, err
		}
		pages, err := n.sdk.Pages(shared, a, chapter)
		if err != nil {
			return nil, nativeError(err)
		}
		out := make([]nativePage, len(pages))
		for i, page := range pages {
			key := fmt.Sprintf("np-%s-%s-%d-%s%s", id, chapter, page.Index(), page.Version(), page.Extension())
			if page.Index() != i+1 || !nativeKey.MatchString(key) {
				return nil, ErrUnavailable
			}
			out[i] = nativePage{key: key, page: page}
		}
		return out, nil
	})
}
