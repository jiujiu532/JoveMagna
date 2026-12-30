package jm

import (
	"context"
	"net/url"
	"regexp"
	"strconv"
	"strings"

	"jovecomic/internal/sources"
)

const (
	origin = "https://jmcomic.invalid"
	albums = origin + "/album/"
)

var (
	_        sources.Source = (*Client)(nil)
	decimal                 = regexp.MustCompile(`^[0-9]{1,32}$`)
	mediaKey                = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._-]{0,255}$`)
)

func (*Client) Name() string                    { return "JMComic" }
func (*Client) BaseURL() string                 { return origin }
func (*Client) Icon() string                    { return "JM" }
func (*Client) ProbePath() string               { return "/v1/status" }
func (*Client) AlternateCoverURL(string) string { return "" }

// 通用同步没有代次与预览，不能把 JM 本人的收藏暴露给旧入口。
func (*Client) SupportsRemoteFavorites() bool { return false }
func (*Client) GetRemoteFavorites(context.Context) sources.RemoteFavoritesResult {
	return sources.RemoteFavoritesResult{Error: "请从 JM 专区预览并确认导入"}
}

// 作品和章节是不同命名空间；.invalid 只作标识，绝不作为网络请求目标。
func number(s string) string {
	if !decimal.MatchString(s) {
		return ""
	}
	return strings.TrimLeft(s, "0")
}

func albumID(raw string) string {
	s, ok := strings.CutPrefix(raw, albums)
	if !ok || number(s) != s {
		return ""
	}
	return s
}

// 提供方只能给出本站配置下的资源键，不能通过清单指定任意图片主机或路径。
func (c *Client) NormalizeCover(raw string) string {
	if !c.Enabled() {
		return ""
	}
	prefix := c.base + "/media/"
	key := strings.TrimPrefix(raw, prefix)
	if !mediaKey.MatchString(key) || (c.native != nil && (!c.native.media || !nativeKey.MatchString(key))) {
		return ""
	}
	return prefix + key
}

func labels(in []string) []string {
	out := make([]string, 0, len(in))
	seen := make(map[string]bool, len(in))
	for _, label := range in {
		label = strings.TrimSpace(label)
		if label != "" && !seen[label] {
			out = append(out, label)
			seen[label] = true
		}
	}
	return out
}

type entry struct {
	ID    string   `json:"id"`
	Title string   `json:"title"`
	Cover string   `json:"cover"`
	Tags  []string `json:"tags"`
	State string   `json:"state"`
}

func (c *Client) card(it entry) (sources.MangaCard, bool) {
	id, title := number(it.ID), strings.TrimSpace(it.Title)
	if id == "" || title == "" || (it.State != "" && it.State != "available") {
		return sources.MangaCard{}, false
	}
	return sources.MangaCard{
		Title: title, URL: albums + id, Cover: c.NormalizeCover(it.Cover),
		Genres: strings.Join(labels(it.Tags), ", "), Source: c.Name(),
	}, true
}

func (c *Client) Search(ctx context.Context, keyword string) ([]sources.MangaCard, error) {
	return c.list(ctx, "search", strings.TrimSpace(keyword), "", 1)
}

func (c *Client) GetPopular(ctx context.Context, page int) ([]sources.MangaCard, error) {
	return c.list(ctx, "popular", "", "", page)
}

func (c *Client) GetLatest(ctx context.Context, page int) ([]sources.MangaCard, error) {
	return c.list(ctx, "latest", "", "", page)
}

// Browse 仅供专区；普通搜索（包括纯数字）仍按关键词发送。
func (c *Client) Browse(ctx context.Context, kind, q, period string, page int) ([]sources.MangaCard, error) {
	q = strings.TrimSpace(q)
	switch kind {
	case "id":
		q = number(q)
		if q == "" {
			return nil, ErrInvalid
		}
	case "category", "tag", "ranking", "weekly":
	default:
		return nil, ErrInvalid
	}
	switch period {
	case "":
		period = "week"
	case "day", "week", "month", "all":
	default:
		return nil, ErrInvalid
	}
	return c.list(ctx, kind, q, period, page)
}

func (c *Client) list(ctx context.Context, kind, q, period string, page int) ([]sources.MangaCard, error) {
	if page < 1 || len(q) > 1024 || (kind == "search" && q == "") {
		return nil, ErrInvalid
	}
	params := url.Values{"kind": {kind}, "q": {q}, "page": {strconv.Itoa(page)}}
	if period != "" {
		params.Set("period", period)
	}
	var res struct {
		Items []entry `json:"items"`
	}
	var err error
	if c.IsNative() {
		res.Items, err = c.native.browse(ctx, kind, q, period, page)
	} else {
		err = c.request(ctx, "/browse", params, nil, &res)
	}
	if err != nil && err != sources.ErrPartialListing {
		return nil, err
	}
	if res.Items == nil {
		return nil, ErrUnavailable
	}
	out := make([]sources.MangaCard, 0, len(res.Items))
	seen := make(map[string]bool, len(res.Items))
	for _, it := range res.Items {
		card, ok := c.card(it)
		if !ok || (kind == "id" && card.URL != albums+q) {
			return nil, ErrUnavailable
		}
		if !seen[card.URL] {
			seen[card.URL] = true
			out = append(out, card)
		}
	}
	return out, err
}

func (c *Client) GetMangaInfo(ctx context.Context, raw string) (sources.MangaInfo, error) {
	id := albumID(raw)
	if id == "" {
		return sources.MangaInfo{}, ErrInvalid
	}
	var res struct {
		entry
		Description   string `json:"description"`
		MediaDisabled bool   `json:"media_disabled"`
	}
	if c.IsNative() {
		a, err := c.native.detail(ctx, id)
		if err != nil {
			return sources.MangaInfo{}, err
		}
		res.entry, res.Description = nativeEntry(a.ID, a.Name, a.Tags, a.Restricted), a.Description
		res.MediaDisabled = !c.native.media || a.Restricted
	} else if err := c.request(ctx, "/detail", url.Values{"id": {id}}, nil, &res); err != nil {
		return sources.MangaInfo{}, err
	}
	card, ok := c.card(res.entry)
	if !ok || card.URL != raw {
		return sources.MangaInfo{}, ErrUnavailable
	}
	return sources.MangaInfo{
		MangaID: id, URL: card.URL, Source: card.Source, Title: card.Title,
		Cover: card.Cover, Description: strings.TrimSpace(res.Description), Genres: card.Genres,
		MediaDisabled: res.MediaDisabled,
	}, nil
}

func (c *Client) GetChapters(ctx context.Context, raw, mangaID string) ([]sources.Chapter, error) {
	id := albumID(raw)
	if id == "" || (mangaID != "" && number(mangaID) != id) {
		return nil, ErrInvalid
	}
	type chapter struct {
		ID    string `json:"id"`
		Title string `json:"title"`
		Date  string `json:"date"`
	}
	var res struct {
		ID       string    `json:"id"`
		Chapters []chapter `json:"chapters"`
	}
	if c.IsNative() {
		a, err := c.native.detail(ctx, id)
		if err != nil {
			return nil, err
		}
		res.ID = a.ID
		for _, ep := range a.Episodes {
			title := ep.Title
			// 下载目录与追更读取标题中的首个数字，不能只保留可能重名的副标题。
			if len(a.Episodes) > 1 || ep.PhotoID != a.ID {
				prefix := "第" + strconv.Itoa(ep.Index) + "话"
				if title != prefix {
					title = prefix + " " + title
				}
			}
			res.Chapters = append(res.Chapters, chapter{ep.PhotoID, title, ep.PubDate})
		}
	} else if err := c.request(ctx, "/chapters", url.Values{"id": {id}}, nil, &res); err != nil {
		return nil, err
	}
	if number(res.ID) != id || len(res.Chapters) == 0 {
		return nil, ErrUnavailable
	}
	// 提供方按阅读正序给出完整目录；不猜测单话、不混入系列号或相关推荐。
	out := make([]sources.Chapter, 0, len(res.Chapters))
	seen := make(map[string]bool, len(res.Chapters))
	for _, item := range res.Chapters {
		ch, title := number(item.ID), strings.TrimSpace(item.Title)
		if ch == "" || title == "" || seen[ch] {
			return nil, ErrUnavailable
		}
		seen[ch] = true
		out = append(out, sources.Chapter{Title: title, URL: raw + "/chapter/" + ch, Date: item.Date})
	}
	return out, nil
}

func (c *Client) GetChapterImages(ctx context.Context, raw string) ([]string, error) {
	album, chapter, ok := strings.Cut(raw, "/chapter/")
	id := albumID(album)
	if !ok || id == "" || chapter == "" || number(chapter) != chapter {
		return nil, ErrInvalid
	}
	params := url.Values{"id": {id}, "chapter_id": {chapter}}
	var res struct {
		ID        string   `json:"id"`
		ChapterID string   `json:"chapter_id"`
		Images    []string `json:"images"`
	}
	if c.IsNative() {
		pages, err := c.native.manifest(ctx, id, chapter)
		if err != nil {
			return nil, err
		}
		res.ID, res.ChapterID = id, chapter
		for _, page := range pages {
			res.Images = append(res.Images, page.key)
		}
	} else if err := c.request(ctx, "/images", params, nil, &res); err != nil {
		return nil, err
	}
	if number(res.ID) != id || number(res.ChapterID) != chapter || len(res.Images) == 0 {
		return nil, ErrUnavailable
	}
	seen := make(map[string]bool, len(res.Images))
	for i, key := range res.Images {
		if !mediaKey.MatchString(key) || seen[key] {
			return nil, ErrUnavailable
		}
		seen[key] = true
		res.Images[i] = c.NormalizeCover(key)
	}
	return res.Images, nil
}
