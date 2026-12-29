package sources

import (
	"context"
	"fmt"
	"net/url"
	"strings"

	"github.com/PuerkitoBio/goquery"
	"jovecomic/internal/httpclient"
)

type MangaDNASource struct {
	engine  *httpclient.Engine
	baseURL string
}

func NewMangaDNASource(engine *httpclient.Engine) *MangaDNASource {
	return &MangaDNASource{
		engine:  engine,
		baseURL: "https://mangadna.com",
	}
}

func (s *MangaDNASource) Name() string                    { return "MangaDNA" }
func (s *MangaDNASource) BaseURL() string                 { return s.baseURL }
func (s *MangaDNASource) Icon() string                    { return "🧬" }
func (s *MangaDNASource) ProbePath() string               { return "/" }
func (s *MangaDNASource) SupportsRemoteFavorites() bool   { return true }
func (s *MangaDNASource) NormalizeCover(u string) string  { return u }
func (s *MangaDNASource) AlternateCoverURL(string) string { return "" }

func (s *MangaDNASource) mangaSlug(mangaURL string) string {
	idx := strings.Index(mangaURL, "/manga/")
	if idx < 0 {
		return ""
	}
	rest := strings.Trim(mangaURL[idx+len("/manga/"):], "/")
	if slash := strings.IndexByte(rest, '/'); slash >= 0 {
		return rest[:slash]
	}
	return rest
}

func (s *MangaDNASource) isUsableCover(raw string) bool {
	if raw == "" || strings.HasPrefix(raw, "data:") {
		return false
	}
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil {
		return false
	}
	p := strings.ToLower(u.Path)
	if p == "" || p == "/" {
		return false
	}
	for _, bad := range []string{"mangadna.png", "search-loading", "loading.gif"} {
		if strings.Contains(p, bad) {
			return false
		}
	}
	hasExt := strings.HasSuffix(p, ".jpg") || strings.HasSuffix(p, ".jpeg") || strings.HasSuffix(p, ".png") || strings.HasSuffix(p, ".webp")
	if strings.HasPrefix(p, "/manga/") && hasExt {
		return false
	}
	if strings.Contains(p, "/thumbnails/") {
		return true
	}
	return hasExt
}

func (s *MangaDNASource) coverFromImg(sel *goquery.Selection, mangaURL string) string {
	cover := absURL(s.baseURL, imgSrc(sel))
	if s.isUsableCover(cover) {
		return cover
	}
	if slug := s.mangaSlug(mangaURL); slug != "" {
		guessed := fmt.Sprintf("%s/thumbnails/%sm.jpg", s.baseURL, slug)
		if s.isUsableCover(guessed) {
			return guessed
		}
	}
	return ""
}

func (s *MangaDNASource) parseCards(doc *goquery.Document) []MangaCard {
	var results []MangaCard
	seen := map[string]bool{}
	doc.Find(".hthumb").Each(func(_ int, thumb *goquery.Selection) {
		a := thumb.Find("a[href*='/manga/']").First()
		href, ok := a.Attr("href")
		if !ok || href == "" {
			return
		}
		full := absURL(s.baseURL, href)
		if strings.Contains(full, "/chapter") || seen[full] {
			return
		}
		title := ""
		if p := thumb.Parent(); p != nil {
			tEl := p.Find(".htitle a, h3 a").First()
			if tEl.Length() > 0 {
				title, _ = tEl.Attr("title")
				if strings.TrimSpace(title) == "" {
					title = strings.TrimSpace(tEl.Text())
				}
			}
		}
		if strings.TrimSpace(title) == "" {
			title, _ = a.Attr("title")
			if strings.TrimSpace(title) == "" {
				title = strings.TrimSpace(a.Text())
			}
		}
		title = strings.TrimSpace(title)
		if title == "" {
			return
		}
		seen[full] = true
		results = append(results, MangaCard{
			Title:  title,
			URL:    full,
			Cover:  s.coverFromImg(a.Find("img").First(), full),
			Source: s.Name(),
		})
	})

	if len(results) == 0 {
		doc.Find("a[href*='/manga/']").Each(func(_ int, a *goquery.Selection) {
			href, _ := a.Attr("href")
			if href == "" || strings.Contains(href, "/chapter") {
				return
			}
			full := absURL(s.baseURL, href)
			if seen[full] {
				return
			}
			title, _ := a.Attr("title")
			if strings.TrimSpace(title) == "" {
				title = strings.TrimSpace(a.Text())
			}
			if len(title) <= 2 {
				return
			}
			seen[full] = true
			results = append(results, MangaCard{
				Title:  title,
				URL:    full,
				Cover:  s.coverFromImg(a.Find("img").First(), full),
				Source: s.Name(),
			})
		})
	}
	return results
}

func (s *MangaDNASource) Search(ctx context.Context, keyword string) ([]MangaCard, error) {
	u := fmt.Sprintf("%s/search?q=%s", s.baseURL, url.QueryEscape(keyword))
	doc, _, err := fetchDoc(ctx, s.engine, s.Name(), u, s.baseURL)
	if err != nil {
		return nil, err
	}
	return s.parseCards(doc), nil
}

func (s *MangaDNASource) parseHomepage(ctx context.Context) ([]MangaCard, error) {
	doc, _, err := fetchDoc(ctx, s.engine, s.Name(), s.baseURL, s.baseURL)
	if err != nil {
		return nil, err
	}
	var out []MangaCard
	seen := map[string]bool{}
	doc.Find(".slider__thumb, .story_item, .content-homepage-item, .list-story-item, .manga-item").Each(func(_ int, item *goquery.Selection) {
		if len(out) >= 24 {
			return
		}
		a := item.Find("a[title], h3 a, a").First()
		href, _ := a.Attr("href")
		full := absURL(s.baseURL, href)
		if !strings.Contains(full, "/manga/") || strings.Contains(full, "/chapter") || seen[full] {
			return
		}
		title, _ := a.Attr("title")
		if strings.TrimSpace(title) == "" {
			title = strings.TrimSpace(a.Text())
		}
		if len(title) <= 2 {
			return
		}
		seen[full] = true
		out = append(out, MangaCard{
			Title:  title,
			URL:    full,
			Cover:  s.coverFromImg(item.Find("img").First(), full),
			Source: s.Name(),
		})
	})
	if len(out) == 0 {
		out = s.parseCards(doc)
		if len(out) > 24 {
			out = out[:24]
		}
	}
	return out, nil
}

func (s *MangaDNASource) fetchCatalog(ctx context.Context, page int) ([]MangaCard, error) {
	u := s.baseURL + "/manga"
	if page > 1 {
		u = fmt.Sprintf("%s/manga/page/%d", s.baseURL, page)
	}
	doc, _, err := fetchDoc(ctx, s.engine, s.Name(), u, s.baseURL)
	if err != nil {
		return nil, err
	}
	return s.parseCards(doc), nil
}

func (s *MangaDNASource) GetPopular(ctx context.Context, page int) ([]MangaCard, error) {
	if page <= 1 {
		return s.parseHomepage(ctx)
	}
	return s.fetchCatalog(ctx, page)
}

func (s *MangaDNASource) GetLatest(ctx context.Context, page int) ([]MangaCard, error) {
	if page <= 1 {
		return s.parseHomepage(ctx)
	}
	return s.fetchCatalog(ctx, page)
}

func (s *MangaDNASource) getDetail(ctx context.Context, mangaURL string) (MangaInfo, []Chapter, error) {
	doc, _, err := fetchDoc(ctx, s.engine, s.Name(), mangaURL, s.baseURL)
	if err != nil {
		return detailInfoFailure(err)
	}
	return s.parseMangaInfo(doc, mangaURL), s.parseChapters(doc, mangaURL), nil
}

func (s *MangaDNASource) GetMangaInfo(ctx context.Context, mangaURL string) (MangaInfo, error) {
	doc, _, err := fetchDoc(ctx, s.engine, s.Name(), mangaURL, s.baseURL)
	if err != nil {
		return MangaInfo{}, err
	}
	return s.parseMangaInfo(doc, mangaURL), nil
}

func (s *MangaDNASource) parseMangaInfo(doc *goquery.Document, mangaURL string) MangaInfo {
	title := strings.TrimSpace(doc.Find("h1, .manga-title, .story-info-right h1").First().Text())
	if title == "" {
		title = "Unknown"
	}
	cover := s.coverFromImg(doc.Find(".manga-info img, .info-image img, img.manga-thumb, .story-info-left img, img.img-loading").First(), mangaURL)
	if cover == "" {
		if og, ok := doc.Find(`meta[property="og:image"]`).First().Attr("content"); ok {
			cand := absURL(s.baseURL, og)
			if s.isUsableCover(cand) {
				cover = cand
			}
		}
	}
	desc := strings.TrimSpace(doc.Find(".manga-description, .description-summary, #panel-story-info-description").First().Text())
	if len([]rune(desc)) > 300 {
		desc = string([]rune(desc)[:300])
	}
	return MangaInfo{
		Title:       title,
		URL:         mangaURL,
		Cover:       cover,
		Description: desc,
		Source:      s.Name(),
	}
}

func (s *MangaDNASource) GetChapters(ctx context.Context, mangaURL, _ string) ([]Chapter, error) {
	doc, _, err := fetchDoc(ctx, s.engine, s.Name(), mangaURL, s.baseURL)
	if err != nil {
		return nil, err
	}
	return s.parseChapters(doc, mangaURL), nil
}

func (s *MangaDNASource) parseChapters(doc *goquery.Document, mangaURL string) []Chapter {
	slug := s.mangaSlug(mangaURL)
	var out []Chapter
	seen := map[string]bool{}
	doc.Find("li.a-h a").Each(func(_ int, a *goquery.Selection) {
		href, ok := a.Attr("href")
		if !ok || href == "" {
			return
		}
		full := absURL(s.baseURL, href)
		if slug != "" && !strings.Contains(full, slug) {
			return
		}
		if seen[full] {
			return
		}
		text := strings.TrimSpace(a.Text())
		if text == "" || len(text) >= 60 {
			return
		}
		seen[full] = true
		out = append(out, Chapter{Title: text, URL: full})
	})
	return reverseChapters(out)
}

func (s *MangaDNASource) GetChapterImages(ctx context.Context, chapterURL string) ([]string, error) {
	doc, _, err := fetchDoc(ctx, s.engine, s.Name(), chapterURL, s.baseURL)
	if err != nil {
		return nil, err
	}
	var images []string
	seen := map[string]bool{}
	doc.Find(".read-content img, img.myx01").Each(func(_ int, img *goquery.Selection) {
		src := imgSrc(img)
		if strings.HasPrefix(src, "http") && !strings.Contains(src, "logo") && !strings.Contains(src, "mangadna.png") && !seen[src] {
			seen[src] = true
			images = append(images, src)
		}
	})
	if len(images) == 0 {
		doc.Find("img").Each(func(_ int, img *goquery.Selection) {
			src := imgSrc(img)
			if strings.Contains(src, "img001.mangadna.com") && !seen[src] {
				seen[src] = true
				images = append(images, src)
			}
		})
	}
	return images, nil
}

func (s *MangaDNASource) GetRemoteFavorites(ctx context.Context) RemoteFavoritesResult {
	return RemoteFavoritesResult{
		OK:        true,
		Items:     []MangaCard{},
		Warning:   "已保存会话，请确认该站书架页可用或使用 URL 导入",
		Supported: true,
	}
}
