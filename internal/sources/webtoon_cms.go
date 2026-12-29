package sources

import (
	"context"
	"fmt"
	"net/url"
	"strings"

	"github.com/PuerkitoBio/goquery"
	"jovecomic/internal/httpclient"
)

type WebtoonCmsSource struct {
	engine      *httpclient.Engine
	baseURL     string
	name        string
	icon        string
	pathPrefix  string
	remoteFavOK bool
}

func NewWebtoonCmsSource(engine *httpclient.Engine, baseURL, name, icon, pathPrefix string, remoteFav bool) *WebtoonCmsSource {
	return &WebtoonCmsSource{
		engine:      engine,
		baseURL:     strings.TrimRight(baseURL, "/"),
		name:        name,
		icon:        icon,
		pathPrefix:  strings.Trim(pathPrefix, "/"),
		remoteFavOK: remoteFav,
	}
}

func (s *WebtoonCmsSource) Name() string                    { return s.name }
func (s *WebtoonCmsSource) BaseURL() string                 { return s.baseURL }
func (s *WebtoonCmsSource) Icon() string                    { return s.icon }
func (s *WebtoonCmsSource) ProbePath() string               { return "/" }
func (s *WebtoonCmsSource) SupportsRemoteFavorites() bool   { return s.remoteFavOK }
func (s *WebtoonCmsSource) NormalizeCover(u string) string  { return u }
func (s *WebtoonCmsSource) AlternateCoverURL(string) string { return "" }

func (s *WebtoonCmsSource) isSeriesURL(raw string) bool {
	marker := "/" + s.pathPrefix + "/"
	if !strings.Contains(raw, marker) || strings.Contains(strings.ToLower(raw), "/chapter") {
		return false
	}
	clean := strings.TrimRight(strings.SplitN(raw, "?", 2)[0], "/")
	idx := strings.Index(clean, marker)
	if idx < 0 {
		return false
	}
	rest := clean[idx+len(marker):]
	return rest != "" && !strings.Contains(rest, "/")
}

func (s *WebtoonCmsSource) parseCards(doc *goquery.Document) []MangaCard {
	var out []MangaCard
	seen := map[string]bool{}
	selector := fmt.Sprintf(`a[href*="/%s/"]`, s.pathPrefix)

	items := doc.Find(".manga-item, .page-item, .bsx-item")
	if items.Length() > 0 {
		items.Each(func(_ int, item *goquery.Selection) {
			a := item.Find(selector).First()
			href, _ := a.Attr("href")
			full := absURL(s.baseURL, href)
			if !s.isSeriesURL(full) || seen[full] {
				return
			}
			title, _ := a.Attr("title")
			if strings.TrimSpace(title) == "" {
				title = strings.TrimSpace(a.Text())
			}
			if title == "" {
				tt := item.Find(".tt a, h3 a, h3.tt").First()
				title, _ = tt.Attr("title")
				if strings.TrimSpace(title) == "" {
					title = strings.TrimSpace(tt.Text())
				}
			}
			if len(title) < 2 {
				return
			}
			seen[full] = true
			out = append(out, MangaCard{
				Title:  title,
				URL:    full,
				Cover:  absURL(s.baseURL, imgSrc(item.Find("img").First())),
				Source: s.name,
			})
		})
		return out
	}

	doc.Find(selector).Each(func(_ int, a *goquery.Selection) {
		href, _ := a.Attr("href")
		full := absURL(s.baseURL, href)
		if !s.isSeriesURL(full) || seen[full] {
			return
		}
		title, _ := a.Attr("title")
		if strings.TrimSpace(title) == "" {
			title = strings.TrimSpace(a.Text())
		}
		if len(title) < 2 {
			return
		}
		seen[full] = true
		out = append(out, MangaCard{
			Title:  title,
			URL:    full,
			Cover:  absURL(s.baseURL, imgSrc(a.Find("img").First())),
			Source: s.name,
		})
	})
	return out
}

func (s *WebtoonCmsSource) Search(ctx context.Context, keyword string) ([]MangaCard, error) {
	u := fmt.Sprintf("%s/search?q=%s", s.baseURL, url.QueryEscape(keyword))
	doc, _, err := fetchDoc(ctx, s.engine, s.name, u, s.baseURL)
	if err != nil {
		return nil, err
	}
	return s.parseCards(doc), nil
}

func (s *WebtoonCmsSource) listPage(ctx context.Context, page int) ([]MangaCard, error) {
	u := s.baseURL + "/"
	if page > 1 {
		u = fmt.Sprintf("%s/page/%d", s.baseURL, page)
	}
	doc, _, err := fetchDoc(ctx, s.engine, s.name, u, s.baseURL)
	if err != nil {
		return nil, err
	}
	return s.parseCards(doc), nil
}

func (s *WebtoonCmsSource) GetPopular(ctx context.Context, page int) ([]MangaCard, error) {
	return s.listPage(ctx, page)
}

func (s *WebtoonCmsSource) GetLatest(ctx context.Context, page int) ([]MangaCard, error) {
	return s.listPage(ctx, page)
}

func (s *WebtoonCmsSource) getDetail(ctx context.Context, mangaURL string) (MangaInfo, []Chapter, error) {
	doc, _, err := fetchDoc(ctx, s.engine, s.name, mangaURL, s.baseURL)
	if err != nil {
		return detailInfoFailure(err)
	}
	return s.parseMangaInfo(doc, mangaURL), s.parseChapters(doc), nil
}

func (s *WebtoonCmsSource) GetMangaInfo(ctx context.Context, mangaURL string) (MangaInfo, error) {
	doc, _, err := fetchDoc(ctx, s.engine, s.name, mangaURL, s.baseURL)
	if err != nil {
		return MangaInfo{}, err
	}
	return s.parseMangaInfo(doc, mangaURL), nil
}

func (s *WebtoonCmsSource) parseMangaInfo(doc *goquery.Document, mangaURL string) MangaInfo {
	title := strings.TrimSpace(doc.Find("h1").First().Text())
	title = strings.TrimSpace(strings.ReplaceAll(title, "18+", ""))
	if title == "" {
		title = "Unknown"
	}
	cover := absURL(s.baseURL, imgSrc(doc.Find(".summary_image img, .tab-summary img, .manga-info img, .thumb img, img.img-responsive").First()))
	desc := strings.TrimSpace(doc.Find(".summary_content .dsct, .summary__content, .panel-story-description").First().Text())
	var genres []string
	doc.Find(".genres-content a, .manga-genres a, a[href*='genre']").Each(func(i int, a *goquery.Selection) {
		if i >= 12 {
			return
		}
		if t := strings.TrimSpace(a.Text()); t != "" {
			genres = append(genres, t)
		}
	})
	parts := strings.Split(strings.TrimRight(mangaURL, "/"), "/")
	return MangaInfo{
		Title:       title,
		MangaID:     parts[len(parts)-1],
		URL:         mangaURL,
		Cover:       cover,
		Description: desc,
		Genres:      strings.Join(genres, ", "),
		Source:      s.name,
	}
}

func (s *WebtoonCmsSource) GetChapters(ctx context.Context, mangaURL, _ string) ([]Chapter, error) {
	doc, _, err := fetchDoc(ctx, s.engine, s.name, mangaURL, s.baseURL)
	if err != nil {
		return nil, err
	}
	return s.parseChapters(doc), nil
}

func (s *WebtoonCmsSource) parseChapters(doc *goquery.Document) []Chapter {
	var out []Chapter
	seen := map[string]bool{}
	doc.Find("ul.row-content-chapter a.chapter-name, ul.row-content-chapter a, a.chapter-name").Each(func(_ int, a *goquery.Selection) {
		href, _ := a.Attr("href")
		full := absURL(s.baseURL, href)
		if full == "" || !strings.Contains(strings.ToLower(full), "/chapter") || seen[full] {
			return
		}
		title := strings.TrimSpace(a.Text())
		if title == "" {
			title, _ = a.Attr("title")
		}
		if title == "" {
			parts := strings.Split(strings.TrimRight(full, "/"), "/")
			title = parts[len(parts)-1]
		}
		seen[full] = true
		out = append(out, Chapter{Title: title, URL: full})
	})
	return reverseChapters(out)
}

func (s *WebtoonCmsSource) GetChapterImages(ctx context.Context, chapterURL string) ([]string, error) {
	doc, _, err := fetchDoc(ctx, s.engine, s.name, chapterURL, s.baseURL)
	if err != nil {
		return nil, err
	}
	var images []string
	seen := map[string]bool{}
	doc.Find("img.loading, .read-content img, .chapter-content img, .page-chapter img, img[class*='p']").Each(func(_ int, img *goquery.Selection) {
		src := imgSrc(img)
		low := strings.ToLower(src)
		if src == "" || strings.HasSuffix(low, ".gif") || strings.Contains(low, "logo") {
			return
		}
		okExt := strings.Contains(low, ".jpg") || strings.Contains(low, ".jpeg") || strings.Contains(low, ".png") ||
			strings.Contains(low, ".webp") || strings.Contains(low, "/uploads/") || strings.Contains(low, "/online/")
		if !okExt {
			return
		}
		full := absURL(s.baseURL, src)
		if !seen[full] {
			seen[full] = true
			images = append(images, full)
		}
	})
	return images, nil
}

func (s *WebtoonCmsSource) GetRemoteFavorites(ctx context.Context) RemoteFavoritesResult {
	return RemoteFavoritesResult{
		OK:        true,
		Items:     []MangaCard{},
		Warning:   "已保存会话，请使用 URL 导入或确认该站书架接口",
		Supported: s.remoteFavOK,
	}
}
