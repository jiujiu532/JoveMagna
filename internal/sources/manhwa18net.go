package sources

import (
	"context"
	"encoding/json"
	"fmt"
	"html"
	"net/url"
	"regexp"
	"strings"

	"github.com/PuerkitoBio/goquery"
	"jovecomic/internal/httpclient"
)

type Manhwa18NetSource struct {
	engine  *httpclient.Engine
	baseURL string
}

func NewManhwa18NetSource(engine *httpclient.Engine) *Manhwa18NetSource {
	return &Manhwa18NetSource{
		engine:  engine,
		baseURL: "https://manhwa18.net",
	}
}

func (s *Manhwa18NetSource) Name() string                    { return "Manhwa18Net" }
func (s *Manhwa18NetSource) BaseURL() string                 { return s.baseURL }
func (s *Manhwa18NetSource) Icon() string                    { return "📘" }
func (s *Manhwa18NetSource) ProbePath() string               { return "/" }
func (s *Manhwa18NetSource) SupportsRemoteFavorites() bool   { return false }
func (s *Manhwa18NetSource) NormalizeCover(u string) string  { return u }
func (s *Manhwa18NetSource) AlternateCoverURL(string) string { return "" }

var (
	dataPageRe = regexp.MustCompile(`data-page="([^"]+)"`)
	imgURLRe   = regexp.MustCompile(`(?i)https?://[^"']+\.(?:jpg|jpeg|png|webp)`)
)

func (s *Manhwa18NetSource) inertiaProps(rawHTML string) map[string]any {
	m := dataPageRe.FindStringSubmatch(rawHTML)
	if len(m) < 2 {
		return nil
	}
	unescaped := html.UnescapeString(m[1])
	var page struct {
		Props map[string]any `json:"props"`
	}
	if err := json.Unmarshal([]byte(unescaped), &page); err != nil {
		return nil
	}
	return page.Props
}

func (s *Manhwa18NetSource) cardsFromAny(raw any) []MangaCard {
	arr, ok := raw.([]any)
	if !ok {
		return nil
	}
	var out []MangaCard
	for _, it := range arr {
		m, ok := it.(map[string]any)
		if !ok {
			continue
		}
		slug, _ := m["slug"].(string)
		name, _ := m["name"].(string)
		if slug == "" {
			continue
		}
		if strings.TrimSpace(name) == "" {
			name = slug
		}
		cover := firstStr(m, "cover_url", "cover", "thumbnail")
		var genres []string
		if gs, ok := m["genres"].([]any); ok {
			for _, g := range gs {
				if gm, ok := g.(map[string]any); ok {
					if gn, ok := gm["name"].(string); ok && strings.TrimSpace(gn) != "" {
						genres = append(genres, strings.TrimSpace(gn))
					}
				}
			}
		}
		out = append(out, MangaCard{
			Title:  strings.TrimSpace(name),
			URL:    fmt.Sprintf("%s/manga/%s", s.baseURL, slug),
			Cover:  absURL(s.baseURL, cover),
			Genres: strings.Join(genres, ", "),
			Source: s.Name(),
		})
	}
	return out
}

func firstStr(m map[string]any, keys ...string) string {
	for _, k := range keys {
		if v, ok := m[k].(string); ok && strings.TrimSpace(v) != "" {
			return v
		}
	}
	return ""
}

func (s *Manhwa18NetSource) Search(ctx context.Context, keyword string) ([]MangaCard, error) {
	u := fmt.Sprintf("%s/action/search?q=%s", s.baseURL, url.QueryEscape(keyword))
	body, _, code, err := fetchBody(ctx, s.engine, s.Name(), u, s.baseURL)
	if err != nil {
		return nil, err
	}
	if code >= 400 {
		return nil, fmt.Errorf("http %d", code)
	}
	var payload any
	if err := json.Unmarshal([]byte(body), &payload); err != nil {
		return nil, fmt.Errorf("搜索结果无法解析")
	}
	if m, ok := payload.(map[string]any); ok {
		payload = m["data"]
	}
	return s.listCards(payload)
}

func (s *Manhwa18NetSource) listFromMangaList(ctx context.Context, page int, sort string) ([]MangaCard, error) {
	u := fmt.Sprintf("%s/manga-list?sort=%s&page=%d", s.baseURL, sort, page)
	body, _, code, err := fetchBody(ctx, s.engine, s.Name(), u, s.baseURL)
	if err != nil {
		return nil, err
	}
	if code >= 400 {
		return nil, fmt.Errorf("http %d", code)
	}
	props := s.inertiaProps(body)
	pag, _ := props["paginate"].(map[string]any)
	return s.listCards(pag["data"], props["mangas"], props["data"])
}

func (s *Manhwa18NetSource) listCards(values ...any) ([]MangaCard, error) {
	empty := false
	for _, v := range values {
		if rows, ok := v.([]any); ok {
			if len(rows) == 0 {
				empty = true
			} else if cards := s.cardsFromAny(rows); len(cards) > 0 {
				return cards, nil
			}
		}
	}
	if empty {
		return []MangaCard{}, nil
	}
	return nil, fmt.Errorf("无法解析漫画列表")
}

func (s *Manhwa18NetSource) GetPopular(ctx context.Context, page int) ([]MangaCard, error) {
	if page <= 1 {
		if body, _, code, err := fetchBody(ctx, s.engine, s.Name(), s.baseURL+"/", s.baseURL); err == nil && code < 400 {
			if props := s.inertiaProps(body); props != nil {
				if cards := s.cardsFromAny(props["popularManga"]); len(cards) > 0 {
					return cards, nil
				}
			}
		}
	}
	return s.listFromMangaList(ctx, page, "top")
}

func (s *Manhwa18NetSource) GetLatest(ctx context.Context, page int) ([]MangaCard, error) {
	if page <= 1 {
		if body, _, code, err := fetchBody(ctx, s.engine, s.Name(), s.baseURL+"/", s.baseURL); err == nil && code < 400 {
			if props := s.inertiaProps(body); props != nil {
				if cards := s.cardsFromAny(props["latestManhwaMain"]); len(cards) > 0 {
					return cards, nil
				}
			}
		}
	}
	return s.listFromMangaList(ctx, page, "update")
}

func (s *Manhwa18NetSource) fetchDetailProps(ctx context.Context, mangaURL string) (map[string]any, error) {
	body, _, code, err := fetchBody(ctx, s.engine, s.Name(), mangaURL, s.baseURL)
	if err != nil {
		return nil, err
	}
	if code >= 400 {
		return nil, fmt.Errorf("http %d", code)
	}
	props := s.inertiaProps(body)
	if props == nil {
		return nil, fmt.Errorf("无法解析作品页 data-page")
	}
	return props, nil
}

func (s *Manhwa18NetSource) getDetail(ctx context.Context, mangaURL string) (MangaInfo, []Chapter, error) {
	props, err := s.fetchDetailProps(ctx, mangaURL)
	if err != nil {
		return detailInfoFailure(err)
	}
	info, err := s.parseMangaInfo(props, mangaURL)
	if err != nil {
		return detailInfoFailure(err)
	}
	chapters, err := s.parseChapters(props, info.MangaID)
	if err != nil {
		return info, nil, fmt.Errorf("%w: %w", ErrChapters, err)
	}
	return info, chapters, nil
}

func (s *Manhwa18NetSource) GetMangaInfo(ctx context.Context, mangaURL string) (MangaInfo, error) {
	props, err := s.fetchDetailProps(ctx, mangaURL)
	if err != nil {
		return MangaInfo{}, err
	}
	return s.parseMangaInfo(props, mangaURL)
}

func (s *Manhwa18NetSource) mangaSlug(manga map[string]any, mangaURL string) string {
	if slug := firstStr(manga, "slug"); slug != "" {
		return slug
	}
	parts := strings.Split(strings.TrimRight(mangaURL, "/"), "/")
	return parts[len(parts)-1]
}

func (s *Manhwa18NetSource) parseMangaInfo(props map[string]any, mangaURL string) (MangaInfo, error) {
	manga, ok := props["manga"].(map[string]any)
	if !ok {
		return MangaInfo{}, fmt.Errorf("作品页缺少 manga 数据")
	}
	title := firstStr(manga, "name")
	if title == "" {
		title = "Unknown"
	}
	cover := absURL(s.baseURL, firstStr(manga, "cover_url", "cover"))
	desc := firstStr(manga, "pilot", "description", "note")
	if strings.Contains(desc, "<") {
		if d, err := goquery.NewDocumentFromReader(strings.NewReader(desc)); err == nil {
			desc = strings.TrimSpace(d.Text())
		}
	}
	if len([]rune(desc)) > 500 {
		desc = string([]rune(desc)[:500])
	}
	var genres []string
	if gs, ok := manga["genres"].([]any); ok {
		for _, g := range gs {
			if gm, ok := g.(map[string]any); ok {
				if gn, ok := gm["name"].(string); ok && strings.TrimSpace(gn) != "" {
					genres = append(genres, strings.TrimSpace(gn))
				}
			}
		}
	}
	return MangaInfo{
		Title:       title,
		MangaID:     s.mangaSlug(manga, mangaURL),
		URL:         mangaURL,
		Cover:       cover,
		Description: desc,
		Genres:      strings.Join(genres, ", "),
		Source:      s.Name(),
	}, nil
}

func (s *Manhwa18NetSource) GetChapters(ctx context.Context, mangaURL, _ string) ([]Chapter, error) {
	props, err := s.fetchDetailProps(ctx, mangaURL)
	if err != nil {
		return nil, err
	}
	manga, _ := props["manga"].(map[string]any)
	return s.parseChapters(props, s.mangaSlug(manga, mangaURL))
}

func (s *Manhwa18NetSource) parseChapters(props map[string]any, mangaSlug string) ([]Chapter, error) {
	rawChs, ok := props["chapters"].([]any)
	if !ok {
		return nil, fmt.Errorf("作品页缺少有效的 chapters 数组")
	}
	var out []Chapter
	for _, item := range rawChs {
		ch, ok := item.(map[string]any)
		if !ok {
			continue
		}
		slug := firstStr(ch, "slug")
		if slug == "" {
			continue
		}
		name := firstStr(ch, "name")
		if name == "" {
			name = slug
		}
		created := firstStr(ch, "created_at")
		if len(created) > 10 {
			created = created[:10]
		}
		out = append(out, Chapter{
			Title: strings.TrimSpace(name),
			URL:   fmt.Sprintf("%s/manga/%s/%s", s.baseURL, mangaSlug, slug),
			Date:  created,
		})
	}
	if len(rawChs) > 0 && len(out) == 0 {
		return nil, fmt.Errorf("章节列表中没有有效的 slug")
	}
	return reverseChapters(out), nil
}

func (s *Manhwa18NetSource) GetChapterImages(ctx context.Context, chapterURL string) ([]string, error) {
	body, _, code, err := fetchBody(ctx, s.engine, s.Name(), chapterURL, s.baseURL)
	if err != nil {
		return nil, err
	}
	if code >= 400 {
		return nil, fmt.Errorf("http %d", code)
	}
	props := s.inertiaProps(body)
	var images []string
	seen := map[string]bool{}
	if content, ok := props["chapterContent"].(string); ok && content != "" {
		if doc, err := goquery.NewDocumentFromReader(strings.NewReader(content)); err == nil {
			doc.Find("img").Each(func(_ int, img *goquery.Selection) {
				src := imgSrc(img)
				if src == "" {
					return
				}
				full := absURL(s.baseURL, src)
				if !seen[full] {
					seen[full] = true
					images = append(images, full)
				}
			})
		}
	}
	if len(images) > 0 {
		return images, nil
	}
	for _, u := range imgURLRe.FindAllString(body, -1) {
		low := strings.ToLower(u)
		if strings.Contains(low, "logo") || strings.Contains(low, "avatar") || strings.Contains(low, "cover") || strings.Contains(low, "icon") {
			continue
		}
		if !seen[u] {
			seen[u] = true
			images = append(images, u)
		}
	}
	return images, nil
}

func (s *Manhwa18NetSource) GetRemoteFavorites(context.Context) RemoteFavoritesResult {
	return RemoteFavoritesResult{
		OK:        false,
		Error:     "Manhwa18Net 暂不支持远程书架同步，请使用 URL 导入",
		Supported: false,
	}
}
