package jm

import (
	"context"
	"fmt"
	"time"

	"jmgo.invalid/jmgo"
)

func nativeEntry(id, name string, tags []string, restricted bool) entry {
	it := entry{ID: id, Title: name, Tags: tags}
	if !restricted {
		it.Cover = "nc-" + id + ".jpg"
	}
	return it
}

func (n *nativeClient) detail(ctx context.Context, id string) (jmgo.Album, error) {
	a, err := n.sdk.Album(ctx, id)
	return a, nativeError(err)
}

func (n *nativeClient) browse(ctx context.Context, kind, q, period string, page int) ([]entry, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	query := jmgo.Query{Kind: kind, Text: q, Period: period, Page: page}
	fetch := func(shared context.Context) ([]entry, error) {
		cards, err := n.sdk.Browse(shared, query)
		items := make([]entry, len(cards))
		for i, card := range cards {
			items[i] = nativeEntry(card.ID, card.Name, card.Tags, card.Restricted)
		}
		// 不丢弃残缺页中已确认的作品；Loader 收到错误不会缓存这一页。
		return items, nativeError(err)
	}
	if kind == "id" || (kind == "weekly" && page > 1) {
		return fetch(ctx) // 编号直查已经复用详情缓存，周选没有下一页。
	}
	key := fmt.Sprintf("%q/%q/%q/%d", kind, q, period, page)
	return n.lists.Load(ctx, key, 20*time.Second, 10*time.Second, fetch)
}
