package jmgo

import (
	"cmp"
	"context"
	"errors"
	"net/url"
	"regexp"
	"slices"
	"strconv"
	"strings"

	"github.com/PuerkitoBio/goquery"
)

// Search 按关键词搜索，纯数字也走搜索页。按编号直查请用 Album 或 Kind 为 id 的 Browse。
func (c *Client) Search(ctx context.Context, keyword string, page int) ([]Card, error) {
	return c.Browse(ctx, Query{Kind: "search", Text: keyword, Page: page})
}

// Browse 读取一页公开目录。ErrPartialListing 时仍返回已确认的作品，不应缓存这一页。
func (c *Client) Browse(ctx context.Context, q Query) ([]Card, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if q.Page == 0 {
		q.Page = 1
	}
	q.Text = strings.TrimSpace(q.Text)
	span, ok := map[string]string{"": "w", "week": "w", "day": "t", "month": "m", "all": "a"}[q.Period]
	if c == nil || c.web == nil || !ok || q.Page < 1 || len(q.Text) > 1024 ||
		(q.Kind == "search" && q.Text == "") || (q.Kind == "id" && number(q.Text) == "") {
		return nil, ErrInvalid
	}
	if (q.Kind == "weekly" || q.Kind == "id") && q.Page > 1 {
		return []Card{}, nil
	}
	single := func(id string) ([]Card, error) {
		a, err := c.Album(ctx, id)
		if err != nil {
			return nil, err
		}
		return []Card{a.card()}, nil
	}
	if q.Kind == "id" {
		return single(q.Text)
	}
	path, params, err := catalogQuery(q, span)
	if err != nil {
		return nil, err
	}
	doc, id, err := c.document(ctx, path, params)
	if ctx.Err() != nil {
		return nil, ctx.Err()
	}
	if err != nil {
		return nil, err
	}
	if id != "" {
		if q.Page > 1 {
			return []Card{}, nil
		}
		if expected := number(q.Text); expected != "" && expected != id {
			return nil, ErrUnavailable
		}
		return single(id)
	}
	items, err := parseCatalogList(doc)
	if err != nil && err != ErrPartialListing {
		return nil, err
	}
	// 每页最多补查一部，不能因补题失败丢掉其他作品或吞掉调用方取消。
	out := items[:0]
	tried := false
	for _, it := range items {
		if it.Name == "" && !tried {
			tried = true
			a, err := c.Album(ctx, it.ID)
			if ctx.Err() != nil {
				return nil, ctx.Err()
			}
			// 补查可有自己的超时，不能连带丢弃同页其他已确认作品。
			if len(items) == 1 && (errors.Is(err, context.Canceled) || errors.Is(err, context.DeadlineExceeded)) {
				return nil, err
			}
			if err == nil {
				it.fill(a.card())
			}
		}
		if it.Name != "" {
			out = append(out, it)
		}
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if err == ErrPartialListing || len(out) < len(items) {
		if len(out) == 0 {
			return nil, ErrUnavailable
		}
		return out, ErrPartialListing
	}
	return out, nil
}

func catalogQuery(q Query, span string) (string, url.Values, error) {
	params := url.Values{"page": {strconv.Itoa(q.Page)}, "o": {"mr"}, "t": {"a"}}
	switch q.Kind {
	case "search", "tag":
		if q.Text == "" { // 空标签与空分类均浏览全部。
			return "/albums", params, nil
		}
		params.Set("main_tag", "0")
		if q.Kind == "tag" {
			params.Set("main_tag", "3")
		}
		params.Set("search_query", q.Text)
		return "/search/photos", params, nil
	case "popular", "ranking":
		params.Set("o", "mv")
		if q.Kind == "ranking" {
			params.Set("t", span)
		}
	case "latest": // 默认按全部时间倒序。
	case "category":
		// 只拼接固定分类，不能把用户输入当作路径。
		var category string
		switch strings.ToLower(q.Text) {
		case "", "all", "0", "全部":
			return "/albums", params, nil
		case "doujin", "同人", "同人志", "同人誌":
			category = "doujin"
		case "single", "单本", "單本", "单行本", "單行本":
			category = "single"
		case "short", "短篇":
			category = "short"
		case "another", "其他", "其它":
			category = "another"
		case "hanman", "韩漫", "韓漫":
			category = "hanman"
		case "meiman", "english_site", "美漫", "英文站":
			category = "meiman"
		case "3d":
			category = "3D"
		case "cosplay", "another_cosplay", "doujin_cosplay", "角色扮演":
			category = "another/sub/cosplay"
		default:
			return "", nil, ErrInvalid
		}
		return "/albums/" + category, params, nil
	case "weekly":
		return "/week", url.Values{"type": {"manga"}}, nil
	default:
		return "", nil, ErrInvalid
	}
	return "/albums", params, nil
}

func (a Album) card() Card {
	return Card{ID: a.ID, Name: a.Name, Author: strings.Join(a.Authors, ", "), Tags: a.Tags, Restricted: a.Restricted}
}

func (it *Card) fill(other Card) {
	it.Name = cmp.Or(it.Name, other.Name)
	it.Author = cmp.Or(it.Author, other.Author)
	if len(it.Tags) == 0 {
		it.Tags = other.Tags
	}
	it.Restricted = it.Restricted || other.Restricted
}

func catalogLinkID(link *goquery.Selection, prefix string) string {
	u, err := url.Parse(strings.TrimSpace(link.AttrOr("href", "")))
	if err != nil || (u.Scheme != "" && u.Scheme != "https" && u.Scheme != "http") {
		return ""
	}
	path, ok := strings.CutPrefix(u.EscapedPath(), prefix)
	if !ok {
		return ""
	}
	id, _, _ := strings.Cut(path, "/")
	return number(id)
}

func catalogCard(card *goquery.Selection) Card {
	var it Card
	cover := card.Find(".thumb-overlay-albums").First()
	if cover.Length() == 0 {
		cover = card
	}
	for _, link := range cover.Filter("a[href]").AddSelection(cover.Find("a[href]")).EachIter() {
		it.ID = catalogLinkID(link, "/album/")
		if it.ID != "" {
			it.Name = strings.TrimSpace(link.Find("img[title]").AttrOr("title", link.AttrOr("title", "")))
			break
		}
	}
	if name := catalogText(card.Find(".video-title").First()); name != "" {
		it.Name = name
	}
	// 周选作者与标签都使用 title-truncate；只有 tags 区域提供来源标签。
	var authors, tags []string
	for _, a := range card.Find(".title-truncate:not(.video-title) a, .tags a, [data-type=author] a").EachIter() {
		u, err := url.Parse(a.AttrOr("href", ""))
		if err != nil || strings.HasPrefix(u.Path, "/album/") {
			continue
		}
		switch {
		case u.Query().Get("main_tag") == "2", a.Closest("[data-type=author], .author").Length() != 0:
			authors = append(authors, catalogText(a))
		case a.Closest(".tags").Length() != 0:
			tags = append(tags, catalogText(a))
		case a.Closest("p.title-truncate").Length() != 0:
			authors = append(authors, catalogText(a))
		}
	}
	it.Author = strings.Join(labels(authors), ", ")
	it.Tags = labels(tags)
	it.Restricted = catalogRestricted(card)
	return it
}

var catalogEmpty = regexp.MustCompile(`共\s*0\s*部|(?:^|\D)0\s*(?:A漫|搜[索尋寻][結结]果)|沒有資料|没有资料|沒有找到|没有找到`)

func parseCatalogList(doc *goquery.Document) ([]Card, error) {
	root := catalogPage(doc)
	if root == nil || root.Find("fieldset > legend + div, .alert-danger, .error-page, #book-name").Length() != 0 {
		return nil, ErrUnavailable
	}
	cards := root.Find(".list-col, .video-text-block").Not(".list-col .video-text-block")
	items := make([]Card, 0, cards.Length())
	seen := make(map[string]int)
	var incomplete bool
	add := func(card *goquery.Selection) {
		it := catalogCard(card)
		if it.ID == "" {
			// 广告等非作品节点不是残缺卡片。明确指向作品却无法识别编号时不可缓存整页。
			const albumLink = `a[href*="/album/"]`
			if card.Is(albumLink) || card.Find(albumLink).Length() != 0 {
				incomplete = true
			}
			return
		}
		if i, ok := seen[it.ID]; ok {
			items[i].fill(it)
			return
		}
		seen[it.ID] = len(items)
		items = append(items, it)
	}
	for _, card := range cards.EachIter() {
		add(card)
	}
	if cards.Length() == 0 {
		// 旧版搜索和分类以相邻的封面或 clearfix 为界。
		cards = root.Find(`.well-sm a[href*="/album/"], .thumb-overlay-albums a[href*="/album/"]`).
			AddSelection(root.Find(".label-loveicon").PrevFiltered(`a[href*="/album/"]`))
		for _, link := range cards.EachIter() {
			add(link.AddSelection(link.NextUntil(`a[href*="/album/"], .clearfix`)))
		}
	}
	if len(items) == 0 {
		// 仅明确的零结果或空列表骨架能视为正常空页。
		summary := root.Find(".search-pagination-total, .well-sm")
		empty := summary.Length() > 0 && (catalogText(summary) == "" || catalogEmpty.MatchString(catalogText(summary)))
		empty = empty || catalogEmpty.MatchString(catalogText(root.Find("span.text-white").Parent()))
		weekly := root.Find(`.week-time-item a[href^="/week/"] .week-title`).Length() > 0
		if cards.Length() != 0 || (!empty && !weekly) {
			return nil, ErrUnavailable
		}
	}
	if incomplete {
		return items, ErrPartialListing
	}
	return items, nil
}

// Album 按编号获取一次作品快照。默认不缓存；可通过 Options.CacheAlbum 复用完整快照。
func (c *Client) Album(ctx context.Context, id string) (Album, error) {
	if err := ctx.Err(); err != nil {
		return Album{}, err
	}
	id = number(id)
	if c == nil || c.web == nil || id == "" {
		return Album{}, ErrInvalid
	}
	fetch := func(shared context.Context) (Album, error) {
		doc, _, err := c.document(shared, "/album/"+id+"/", nil)
		if err != nil {
			return Album{}, err
		}
		album, err := parseCatalogAlbum(doc, id)
		if err != nil {
			return Album{}, err
		}
		if err := shared.Err(); err != nil {
			return Album{}, err
		}
		album.source = &albumRef{client: c, id: album.ID, episodes: slices.Clone(album.Episodes), count: album.PageCount, restricted: album.Restricted}
		return album, nil
	}
	var album Album
	var err error
	if c.cacheAlbum == nil {
		album, err = fetch(ctx)
	} else {
		album, err = c.cacheAlbum(ctx, id, fetch)
	}
	if ctx.Err() != nil {
		return Album{}, ctx.Err()
	}
	if err != nil {
		return Album{}, err
	}
	if album.source == nil || album.source.client != c || album.source.id != id || album.ID != id {
		return Album{}, ErrUnavailable
	}
	if c.cacheAlbum != nil {
		// 即使首次回源，缓存也可能同时保留 fetch 返回的切片。
		album.Authors = slices.Clone(album.Authors)
		album.Originals = slices.Clone(album.Originals)
		album.Characters = slices.Clone(album.Characters)
		album.Tags = slices.Clone(album.Tags)
		album.Categories = slices.Clone(album.Categories)
		album.Episodes = slices.Clone(album.Episodes)
	}
	return album, nil
}

var (
	catalogAlbumNumber = regexp.MustCompile(`(?i)(?:^|[:：]\s*)JM\s*([0-9]+)$`)
	catalogCount       = regexp.MustCompile(`[0-9][0-9,]*`)
	catalogEpisode     = regexp.MustCompile(`^第\s*([0-9]+)\s*[话話](.*)$`)
	catalogDate        = regexp.MustCompile(`[0-9]{4}[-/][0-9]{1,2}[-/][0-9]{1,2}(?:[ T][0-9]{2}:[0-9]{2}(?::[0-9]{2})?)?$`)
)

func catalogLabels(nodes *goquery.Selection) []string {
	return labels(nodes.Map(func(_ int, n *goquery.Selection) string { return catalogText(n) }))
}

func catalogInt(s *goquery.Selection) int {
	n, err := strconv.Atoi(strings.ReplaceAll(catalogCount.FindString(s.First().Text()), ",", ""))
	if err != nil {
		return 0
	}
	return n
}

func parseCatalogAlbum(doc *goquery.Document, id string) (Album, error) {
	root := catalogPage(doc)
	if root == nil {
		return Album{}, ErrUnavailable
	}
	name := catalogText(root.Find("#book-name").First())
	found := false
	for _, node := range root.Find(".number").EachIter() {
		if match := catalogAlbumNumber.FindStringSubmatch(catalogText(node)); match != nil {
			if number(match[1]) != id {
				return Album{}, ErrUnavailable
			}
			found = true
		}
	}
	if !found || name == "" {
		return Album{}, ErrUnavailable
	}
	album := Album{ID: id, Name: name}
	// 原作、角色、作者共用 itemprop=author，按 data-type 分开取值。
	album.Authors = catalogLabels(root.Find("[data-type=author] a"))
	album.Characters = catalogLabels(root.Find("[data-type=actor] a"))
	album.Originals = catalogLabels(root.Find("[data-type=works] a"))
	album.Tags = catalogLabels(root.Find("[data-type=tags] a"))
	album.Categories = catalogLabels(root.Find(`.label-category, .label-sub, [data-type=category] a, [data-type=categories] a, .category a[href^="/albums/"]`))
	album.PageCount = catalogInt(root.Find(".pagecount"))
	album.CommentCount = catalogInt(root.Find("#total_video_comments"))
	album.Likes = catalogText(root.Find("#albim_likes_" + id))
	for _, n := range root.Find("h2, span").EachIter() {
		text := catalogText(n)
		key, value, _ := strings.Cut(strings.Replace(text, "：", ":", 1), ":")
		switch strings.TrimSpace(key) {
		case "敘述", "叙述", "简介", "簡介":
			album.Description = strings.TrimSpace(value)
		case "上架日期":
			album.PubDate = strings.TrimSpace(value)
		case "更新日期":
			album.UpdateDate = strings.TrimSpace(value)
		case "次觀看", "观看次数", "次观看次数":
			album.Views = catalogText(n.Prev())
		}
	}
	album.Restricted = catalogRestricted(root)
	album.Episodes = catalogEpisodes(root, album)
	return album, nil
}

// 目录缺失或相互冲突时只保留详情，不能降级为部分目录或把第一章当成单话。
func catalogEpisodes(root *goquery.Selection, album Album) []Episode {
	var episodes []Episode
	seen := make(map[string]Episode)
	for _, row := range root.Find("[data-album]").EachIter() {
		text := catalogText(row)
		match := catalogEpisode.FindStringSubmatch(text)
		if match == nil {
			if strings.HasPrefix(text, "第") || row.Closest(".episode, .episode-list").Length() != 0 {
				return nil
			}
			continue
		}
		pid := number(row.AttrOr("data-album", ""))
		index, err := strconv.Atoi(match[1])
		if pid == "" || err != nil {
			return nil
		}
		for _, link := range row.Closest(`a[href*="/photo/"]`).AddSelection(row.Find(`a[href*="/photo/"]`)).EachIter() {
			if catalogLinkID(link, "/photo/") != pid {
				return nil
			}
		}
		title := strings.TrimSpace(match[2])
		date := row.AttrOr("data-pub-date", row.AttrOr("data-date", row.Find("time").AttrOr("datetime", "")))
		if suffix := catalogDate.FindString(title); suffix != "" {
			title = strings.TrimSpace(strings.TrimSuffix(title, suffix))
			if date == "" {
				date = suffix
			}
		}
		if title == "" {
			title = "第" + match[1] + "话"
		}
		ep := Episode{PhotoID: pid, Index: index, Title: title, PubDate: date}
		if prev, ok := seen[pid]; ok {
			if prev != ep {
				return nil
			}
			continue
		}
		seen[pid] = ep
		episodes = append(episodes, ep)
	}
	links := root.Find(`a[href*="/photo/"]`)
	for _, link := range links.EachIter() {
		pid := catalogLinkID(link, "/photo/")
		if len(episodes) == 0 {
			if pid != album.ID || number(link.Closest("[data-album]").AttrOr("data-album", pid)) != pid {
				return nil
			}
			continue
		}
		// 部分章节没有 data-album 时，不能只交付其余解析成功的章节。
		if _, ok := seen[pid]; !ok && (link.Closest(".episode, .episode-list").Length() != 0 || catalogEpisode.MatchString(catalogText(link))) {
			return nil
		}
	}
	if len(episodes) == 0 && links.Length() != 0 {
		return []Episode{{PhotoID: album.ID, Index: 1, Title: album.Name, PubDate: album.PubDate}}
	}
	slices.SortFunc(episodes, func(a, b Episode) int { return cmp.Compare(a.Index, b.Index) })
	for i := 1; i < len(episodes); i++ {
		if episodes[i].Index == episodes[i-1].Index {
			return nil
		}
	}
	return episodes
}
