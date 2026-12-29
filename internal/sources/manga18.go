package sources

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/url"
	"regexp"
	"strings"
	"sync"
	"time"

	"github.com/PuerkitoBio/goquery"
	"jovecomic/internal/httpclient"
)

type Manga18Source struct {
	engine  *httpclient.Engine
	baseURL string

	mu        sync.Mutex
	cacheURL  string
	cacheHTML string
	cacheAt   time.Time
}

func NewManga18Source(engine *httpclient.Engine) *Manga18Source {
	return &Manga18Source{
		engine:  engine,
		baseURL: "https://manga18.club",
	}
}

func (s *Manga18Source) Name() string                  { return "Manga18" }
func (s *Manga18Source) BaseURL() string               { return s.baseURL }
func (s *Manga18Source) Icon() string                  { return "🔞" }
func (s *Manga18Source) ProbePath() string             { return "/favicon.ico" }
func (s *Manga18Source) SupportsRemoteFavorites() bool { return true }

var (
	coverThumbRe = regexp.MustCompile(`(?i)/cover_thumb(_|\.|$)`)
	coverFullRe  = regexp.MustCompile(`(?i)/cover(_|\.|$)`)
	slidesRe     = regexp.MustCompile(`(?s)slides_p_path\s*=\s*\[(.*?)\];`)
	quotedStrRe  = regexp.MustCompile(`"([^"]+)"`)
)

func (s *Manga18Source) NormalizeCover(raw string) string {
	uStr := absURL(s.baseURL, raw)
	if uStr == "" || strings.HasPrefix(uStr, "data:") {
		return ""
	}
	u, err := url.Parse(uStr)
	if err != nil {
		return uStr
	}
	if !strings.Contains(strings.ToLower(u.Hostname()), "manga18.club") || !strings.Contains(strings.ToLower(u.Path), "/cover/") {
		return uStr
	}
	if !strings.Contains(strings.ToLower(u.Path), "_thumb") {
		return uStr
	}
	u.Path = coverThumbRe.ReplaceAllString(u.Path, "/cover$1")
	return u.String()
}

func (s *Manga18Source) AlternateCoverURL(raw string) string {
	uStr := absURL(s.baseURL, raw)
	if uStr == "" {
		return ""
	}
	u, err := url.Parse(uStr)
	if err != nil {
		return ""
	}
	if !strings.Contains(strings.ToLower(u.Hostname()), "manga18.club") || !strings.Contains(strings.ToLower(u.Path), "/cover/") {
		return ""
	}
	if strings.Contains(strings.ToLower(u.Path), "_thumb") {
		return ""
	}
	np := coverFullRe.ReplaceAllString(u.Path, "/cover_thumb$1")
	if np == u.Path {
		return ""
	}
	u.Path = np
	return u.String()
}

func (s *Manga18Source) getPageCached(ctx context.Context, pageURL string) (string, error) {
	s.mu.Lock()
	if s.cacheURL == pageURL && time.Since(s.cacheAt) < 45*time.Second && s.cacheHTML != "" {
		h := s.cacheHTML
		s.mu.Unlock()
		return h, nil
	}
	s.mu.Unlock()

	html, _, code, err := fetchBody(ctx, s.engine, s.Name(), pageURL, s.baseURL)
	if err != nil {
		return "", err
	}
	if code >= 400 {
		return "", fmt.Errorf("http %d", code)
	}
	s.mu.Lock()
	s.cacheURL = pageURL
	s.cacheHTML = html
	s.cacheAt = time.Now()
	s.mu.Unlock()
	return html, nil
}

func (s *Manga18Source) parseStoryCards(doc *goquery.Document) []MangaCard {
	var out []MangaCard
	seen := map[string]bool{}
	doc.Find(".story_item, .list-story-item, .search-story-item, .story-item").Each(func(_ int, item *goquery.Selection) {
		a := item.Find("a[title], h3 a, a").First()
		href, _ := a.Attr("href")
		full := absURL(s.baseURL, href)
		if (!strings.Contains(full, "/manhwa/") && !strings.Contains(full, "/manga/")) || strings.Contains(full, "/chapter") || seen[full] {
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
			Cover:  s.NormalizeCover(imgSrc(item.Find("img").First())),
			Source: s.Name(),
		})
	})
	return out
}

func (s *Manga18Source) Search(ctx context.Context, keyword string) ([]MangaCard, error) {
	// Fast JSON search API first
	u := fmt.Sprintf("%s/search?search=%s", s.baseURL, url.QueryEscape(keyword))
	if body, _, code, err := fetchBody(ctx, s.engine, s.Name(), u, s.baseURL); err == nil && code < 400 {
		var payload struct {
			Data []struct {
				Slug     string `json:"slug"`
				Name     string `json:"name"`
				CoverURL string `json:"cover_url"`
			} `json:"data"`
		}
		if json.Unmarshal([]byte(body), &payload) == nil && len(payload.Data) > 0 {
			out := make([]MangaCard, 0, len(payload.Data))
			for _, it := range payload.Data {
				if it.Slug == "" {
					continue
				}
				name := strings.TrimSpace(it.Name)
				if name == "" {
					name = it.Slug
				}
				out = append(out, MangaCard{
					Title:  name,
					URL:    fmt.Sprintf("%s/manhwa/%s", s.baseURL, it.Slug),
					Cover:  s.NormalizeCover(it.CoverURL),
					Source: s.Name(),
				})
			}
			return out, nil
		}
	}

	// HTML fallback
	u2 := fmt.Sprintf("%s/list-manga?search=%s", s.baseURL, url.QueryEscape(keyword))
	doc, _, err := fetchDoc(ctx, s.engine, s.Name(), u2, s.baseURL)
	if err != nil {
		return nil, err
	}
	return s.parseStoryCards(doc), nil
}

func (s *Manga18Source) fetchList(ctx context.Context, page int, orderBy string) ([]MangaCard, error) {
	if page < 1 {
		page = 1
	}
	u := fmt.Sprintf("%s/list-manga?order_by=%s", s.baseURL, orderBy)
	if page > 1 {
		u = fmt.Sprintf("%s/list-manga/%d?order_by=%s", s.baseURL, page, orderBy)
	}
	doc, _, err := fetchDoc(ctx, s.engine, s.Name(), u, s.baseURL)
	if err != nil {
		return nil, err
	}
	return s.parseStoryCards(doc), nil
}

func (s *Manga18Source) GetPopular(ctx context.Context, page int) ([]MangaCard, error) {
	return s.fetchList(ctx, page, "views")
}

func (s *Manga18Source) GetLatest(ctx context.Context, page int) ([]MangaCard, error) {
	return s.fetchList(ctx, page, "lastest")
}

func (s *Manga18Source) getDetail(ctx context.Context, mangaURL string) (MangaInfo, []Chapter, error) {
	// 同页请求不读写旧分步接口仅按 URL 索引的缓存，以免切换身份后复用旧页面。
	doc, _, err := fetchDoc(ctx, s.engine, s.Name(), mangaURL, s.baseURL)
	if err != nil {
		return detailInfoFailure(err)
	}
	return s.parseMangaInfo(doc, mangaURL), s.parseChapters(doc), nil
}

func (s *Manga18Source) GetMangaInfo(ctx context.Context, mangaURL string) (MangaInfo, error) {
	html, err := s.getPageCached(ctx, mangaURL)
	if err != nil {
		return MangaInfo{}, err
	}
	doc, err := goquery.NewDocumentFromReader(strings.NewReader(html))
	if err != nil {
		return MangaInfo{}, err
	}
	return s.parseMangaInfo(doc, mangaURL), nil
}

func (s *Manga18Source) parseMangaInfo(doc *goquery.Document, mangaURL string) MangaInfo {
	title := strings.TrimSpace(doc.Find("h1, h2.manga-title, .manga-info h1").First().Text())
	if title == "" {
		title = "Unknown"
	}
	cover := s.NormalizeCover(imgSrc(doc.Find(".manga-info img, .info-image img, img.manga-thumb, .detail-info img").First()))
	if cover == "" {
		if og, ok := doc.Find(`meta[property="og:image"]`).First().Attr("content"); ok {
			cover = s.NormalizeCover(og)
		}
	}
	desc := strings.TrimSpace(doc.Find(".manga-description, .description-summary, .story-info p, .detail-content").First().Text())
	if len([]rune(desc)) > 300 {
		desc = string([]rune(desc)[:300])
	}
	parts := strings.Split(strings.TrimRight(mangaURL, "/"), "/")
	slug := parts[len(parts)-1]
	return MangaInfo{
		Title:       title,
		MangaID:     slug,
		URL:         mangaURL,
		Cover:       cover,
		Description: desc,
		Source:      s.Name(),
	}
}

func (s *Manga18Source) GetChapters(ctx context.Context, mangaURL, _ string) ([]Chapter, error) {
	html, err := s.getPageCached(ctx, mangaURL)
	if err != nil {
		return nil, err
	}
	doc, err := goquery.NewDocumentFromReader(strings.NewReader(html))
	if err != nil {
		return nil, err
	}
	return s.parseChapters(doc), nil
}

func (s *Manga18Source) parseChapters(doc *goquery.Document) []Chapter {
	var out []Chapter
	seen := map[string]bool{}
	doc.Find("a[href*='chapter']").Each(func(_ int, a *goquery.Selection) {
		href, _ := a.Attr("href")
		if !strings.Contains(href, "/chapter-") && !strings.Contains(href, "/chapter/") {
			return
		}
		full := absURL(s.baseURL, href)
		if seen[full] {
			return
		}
		text := strings.TrimSpace(a.Text())
		if text == "" || len(text) > 80 {
			parts := strings.Split(strings.TrimRight(full, "/"), "/")
			text = parts[len(parts)-1]
		}
		seen[full] = true
		out = append(out, Chapter{Title: text, URL: full})
	})
	return reverseChapters(out)
}

func (s *Manga18Source) GetChapterImages(ctx context.Context, chapterURL string) ([]string, error) {
	html, _, code, err := fetchBody(ctx, s.engine, s.Name(), chapterURL, s.baseURL)
	if err != nil {
		return nil, err
	}
	if code >= 400 {
		return nil, fmt.Errorf("http %d", code)
	}
	var images []string
	seen := map[string]bool{}
	if m := slidesRe.FindStringSubmatch(html); len(m) > 1 {
		for _, sub := range quotedStrRe.FindAllStringSubmatch(m[1], -1) {
			raw, decErr := base64.StdEncoding.DecodeString(sub[1])
			if decErr != nil {
				continue
			}
			u := strings.TrimSpace(string(raw))
			if strings.HasPrefix(u, "http") && !seen[u] {
				seen[u] = true
				images = append(images, u)
			}
		}
		if len(images) > 0 {
			return images, nil
		}
	}

	doc, err := goquery.NewDocumentFromReader(strings.NewReader(html))
	if err != nil {
		return nil, err
	}
	doc.Find("img.image-chapter, .chapter-content img, .read-content img").Each(func(_ int, img *goquery.Selection) {
		src := imgSrc(img)
		if strings.HasPrefix(src, "http") && !strings.Contains(src, "logo") && !seen[src] {
			seen[src] = true
			images = append(images, src)
		}
	})
	return images, nil
}

func (s *Manga18Source) GetRemoteFavorites(ctx context.Context) RemoteFavoritesResult {
	html, finalURL, code, err := fetchBody(ctx, s.engine, s.Name(), s.baseURL+"/bookmarks", s.baseURL)
	if err != nil {
		return RemoteFavoritesResult{OK: false, Error: "无法连接源站书架页，请稍后重试", Supported: true}
	}
	if code == 401 || code == 403 || strings.Contains(strings.ToLower(finalURL), "/login") {
		return RemoteFavoritesResult{OK: false, Error: "Cookie 无效或已过期，请重新粘贴", Supported: true}
	}
	doc, err := goquery.NewDocumentFromReader(strings.NewReader(html))
	if err != nil {
		return RemoteFavoritesResult{OK: false, Error: "解析书架页失败", Supported: true}
	}
	scope := doc.Find("#mgBookmarkList, .bookmark_list, .bookmark-list, .up-list").First()
	if scope.Length() == 0 {
		scope = doc.Selection
	}
	var out []MangaCard
	seen := map[string]bool{}
	scope.Find(".up-item, .story_item, .list-story-item, .search-story-item, .story-item").Each(func(_ int, item *goquery.Selection) {
		a := item.Find("a.up-item-name, a[title], h3 a, a").First()
		href, _ := a.Attr("href")
		full := absURL(s.baseURL, href)
		if (!strings.Contains(full, "/manhwa/") && !strings.Contains(full, "/manga/")) || strings.Contains(full, "/chapter") || seen[full] {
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
			Cover:  s.NormalizeCover(imgSrc(item.Find("img").First())),
			Source: s.Name(),
		})
	})
	return RemoteFavoritesResult{OK: true, Items: out, Supported: true}
}
