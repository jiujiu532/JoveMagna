package jm

import (
	"context"
	"crypto/rand"
	"net/url"
	"slices"
	"strconv"
	"strings"
	"time"

	"jovecomic/internal/sources"
	"jovecomic/internal/store"
)

type Folder struct {
	ID   string `json:"id"`
	Name string `json:"name"`
}

type Favorites struct {
	Folders []Folder            `json:"folders"`
	Items   []sources.MangaCard `json:"items"`
}

type favoritePage struct {
	Epoch   string   `json:"epoch"`
	Folders []Folder `json:"folders"`
	Items   []entry  `json:"items"`
}

func (c *Client) favoritesLocked(ctx context.Context, folder string, page int) (favoritePage, error) {
	if page < 1 || (folder != "" && !token.MatchString(folder)) {
		return favoritePage{}, ErrInvalid
	}
	q := url.Values{"folder": {folder}, "page": {strconv.Itoa(page)}, "epoch": {c.identity.remote}}
	var res favoritePage
	var err error
	if c.native != nil {
		res, err = c.native.account.favorites(ctx, folder, page, c.identity.remote)
	} else {
		err = c.request(ctx, "/favorites", q, nil, &res)
	}
	if err != nil {
		return favoritePage{}, err
	}
	if res.Epoch != c.identity.remote {
		return favoritePage{}, ErrIdentity
	}
	if res.Folders == nil || res.Items == nil {
		return favoritePage{}, ErrUnavailable
	}
	seen := make(map[string]bool)
	for _, f := range res.Folders {
		if !token.MatchString(f.ID) || strings.TrimSpace(f.Name) == "" || seen[f.ID] {
			return favoritePage{}, ErrUnavailable
		}
		seen[f.ID] = true
	}
	if folder != "" && !seen[folder] {
		return favoritePage{}, ErrInvalid
	}
	return res, nil
}

func (c *Client) Favorites(ctx context.Context, folder string, page int) (Favorites, error) {
	if !c.Enabled() {
		return Favorites{}, ErrDisabled
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	s := c.statusLocked(ctx)
	if err := s.allows("favorites", s.Epoch); err != nil {
		return Favorites{}, err
	}
	res, err := c.favoritesLocked(ctx, folder, page)
	if err != nil {
		return Favorites{}, err
	}
	return Favorites{Folders: res.Folders, Items: c.candidates(res.Items, nil).Items}, nil
}

type ImportRequest struct {
	Action    string `json:"action"`
	Epoch     string `json:"epoch"`
	Folder    string `json:"folder"`
	Group     string `json:"group"`
	Page      int    `json:"page"`
	PreviewID string `json:"preview_id,omitempty"`
}

type ImportResult struct {
	PreviewID   string              `json:"preview_id"`
	Added       int                 `json:"added"`
	Duplicate   int                 `json:"duplicate"`
	Review      int                 `json:"review"`
	Unavailable int                 `json:"unavailable"`
	Items       []sources.MangaCard `json:"items"`
}

type preview struct {
	confirm ImportRequest
	result  ImportResult
	expires time.Time
}

// 远端列表仅按规范地址去重。导入预览还需核对本站书架已确认的作品身份。
func (c *Client) candidates(entries []entry, shelf *store.FavoritesStore) ImportResult {
	out := ImportResult{Items: []sources.MangaCard{}}
	seen := make(map[string]bool)
	if shelf != nil {
		for _, item := range shelf.GetAll("") {
			seen[shelf.Identity(item.Source, item.URL)] = true
		}
	}
	for _, item := range entries {
		card, ok := c.card(item)
		switch {
		case item.State == "unavailable":
			out.Unavailable++
		case !ok:
			out.Review++
		case seen[shelf.Identity(card.Source, card.URL)]:
			out.Duplicate++
		default:
			seen[shelf.Identity(card.Source, card.URL)] = true
			out.Items = append(out.Items, card)
			out.Added++
		}
	}
	return out
}

// Import 只允许确认原先预览过的一页。客户端不能提交自选作品或用别的分组消费预览。
func (c *Client) Import(ctx context.Context, req ImportRequest, shelf *store.FavoritesStore) (ImportResult, error) {
	if !c.Enabled() {
		return ImportResult{}, ErrDisabled
	}
	if !token.MatchString(req.Epoch) || req.Page < 1 || strings.TrimSpace(req.Group) == "" ||
		!((req.Action == "preview" && req.PreviewID == "") || (req.Action == "confirm" && token.MatchString(req.PreviewID))) {
		return ImportResult{}, ErrInvalid
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if err := c.statusLocked(ctx).allows("favorites", req.Epoch); err != nil {
		return ImportResult{}, err
	}
	if shelf == nil || !slices.Contains(shelf.GetGroups(), req.Group) {
		return ImportResult{}, ErrInvalid
	}
	for key, p := range c.previews {
		if !time.Now().Before(p.expires) {
			delete(c.previews, key)
		}
	}
	if req.Action == "preview" {
		page, err := c.favoritesLocked(ctx, req.Folder, req.Page)
		if err != nil {
			return ImportResult{}, err
		}
		res := c.candidates(page.Items, shelf)
		res.PreviewID = rand.Text()
		req.Action, req.PreviewID = "confirm", res.PreviewID
		// 数量和期限都有限制，不落盘；多个设备可以各自保留待确认预览。
		if len(c.previews) >= 8 {
			var oldest string
			for key, p := range c.previews {
				if oldest == "" || p.expires.Before(c.previews[oldest].expires) {
					oldest = key
				}
			}
			delete(c.previews, oldest)
		}
		c.previews[res.PreviewID] = preview{req, res, time.Now().Add(5 * time.Minute)}
		res.Items = slices.Clone(res.Items)
		return res, nil
	}
	p, ok := c.previews[req.PreviewID]
	if !ok || p.confirm != req {
		return ImportResult{}, ErrPreview
	}
	if ctx.Err() != nil {
		return ImportResult{}, ErrUnavailable
	}
	items := make([]store.FavoriteItem, 0, len(p.result.Items))
	for _, card := range p.result.Items {
		items = append(items, store.FavoriteItem{Title: card.Title, URL: card.URL, Cover: card.Cover, Source: card.Source})
	}
	// AddMany 在书架锁内再次判重，覆盖预览后另一端先行收藏的情况。
	added := shelf.AddMany(items, req.Group)
	if added.Failed > 0 {
		// 本地写入已回滚，不消费预览，也不能把磁盘故障记成远端作品不可用。
		return ImportResult{}, ErrShelf
	}
	delete(c.previews, req.PreviewID)
	p.result.Added = added.Added
	p.result.Duplicate += added.Skipped
	return p.result, nil
}
