package sources

import (
	"context"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strings"
	"time"

	"github.com/PuerkitoBio/goquery"
	"jovecomic/internal/httpclient"
)

type MadaraSource struct {
	engine      *httpclient.Engine
	baseURL     string
	name        string
	icon        string
	remoteFavOK bool
}

func NewMadaraSource(engine *httpclient.Engine, baseURL, name, icon string, remoteFav bool) *MadaraSource {
	return &MadaraSource{
		engine:      engine,
		baseURL:     strings.TrimRight(baseURL, "/"),
		name:        name,
		icon:        icon,
		remoteFavOK: remoteFav,
	}
}

func (s *MadaraSource) Name() string                  { return s.name }
func (s *MadaraSource) BaseURL() string               { return s.baseURL }
func (s *MadaraSource) Icon() string                  { return s.icon }
func (s *MadaraSource) ProbePath() string             { return "/" }
func (s *MadaraSource) SupportsRemoteFavorites() bool { return s.remoteFavOK }

var wpThumbSuffixRe = regexp.MustCompile(`-\d+x\d+(\.[a-zA-Z0-9]+)$`)

// NormalizeCover rewrites multi-megabyte unresized WordPress GIF covers to their
// standard 193x278 thumbnail variant (~40KB, 40x faster). If a site lacks the
// thumbnail, AlternateCoverURL automatically falls back to the original GIF.
func (s *MadaraSource) NormalizeCover(u string) string {
	lower := strings.ToLower(u)
	if strings.Contains(lower, "/wp-content/uploads/") && strings.HasSuffix(lower, ".gif") && !wpThumbSuffixRe.MatchString(u) {
		return u[:len(u)-4] + "-193x278" + u[len(u)-4:]
	}
	return u
}

func (s *MadaraSource) AlternateCoverURL(u string) string {
	if wpThumbSuffixRe.MatchString(u) {
		return wpThumbSuffixRe.ReplaceAllString(u, "$1")
	}
	return ""
}

func (s *MadaraSource) parseSearchCards(doc *goquery.Document) []MangaCard {
	var out []MangaCard
	doc.Find(".c-tabs-item__content").Each(func(_ int, item *goquery.Selection) {
		titleEl := item.Find(".post-title a").First()
		href, ok := titleEl.Attr("href")
		if !ok || href == "" {
			return
		}
		var genres []string
		item.Find(".mg_genres .summary-content a").Each(func(_ int, g *goquery.Selection) {
			if t := strings.TrimSpace(g.Text()); t != "" {
				genres = append(genres, t)
			}
		})
		out = append(out, MangaCard{
			Title:  strings.TrimSpace(titleEl.Text()),
			URL:    absURL(s.baseURL, href),
			Cover:  s.NormalizeCover(absURL(s.baseURL, imgSrc(item.Find("img").First()))),
			Genres: strings.Join(genres, ", "),
			Source: s.name,
		})
	})
	return out
}

func (s *MadaraSource) parseGridCards(doc *goquery.Document) []MangaCard {
	var out []MangaCard
	seen := map[string]bool{}
	doc.Find(".page-item-detail").Each(func(_ int, item *goquery.Selection) {
		titleEl := item.Find(".post-title a, h3 a, h5 a").First()
		href, ok := titleEl.Attr("href")
		if !ok || href == "" || strings.Contains(strings.ToLower(href), "/chapter") {
			return
		}
		full := absURL(s.baseURL, href)
		title := strings.TrimSpace(titleEl.Text())
		if title == "" || seen[full] {
			return
		}
		seen[full] = true
		var genres []string
		item.Find(".mg_genres .summary-content a, .mg_genres a, .manga-genres a").Each(func(_ int, g *goquery.Selection) {
			if t := strings.TrimSpace(g.Text()); t != "" {
				genres = append(genres, t)
			}
		})
		out = append(out, MangaCard{
			Title:  title,
			URL:    full,
			Cover:  s.NormalizeCover(absURL(s.baseURL, imgSrc(item.Find("img").First()))),
			Genres: strings.Join(genres, ", "),
			Source: s.name,
		})
	})
	return out
}

func (s *MadaraSource) Search(ctx context.Context, keyword string) ([]MangaCard, error) {
	u := fmt.Sprintf("%s/?s=%s&post_type=wp-manga", s.baseURL, url.QueryEscape(keyword))
	doc, _, err := fetchDoc(ctx, s.engine, s.name, u, s.baseURL)
	if err != nil {
		return nil, err
	}
	return s.parseSearchCards(doc), nil
}

func (s *MadaraSource) listingFor(ctx context.Context, orderby string, page int) ([]MangaCard, error) {
	if page < 1 {
		page = 1
	}
	qs := fmt.Sprintf("?s=&post_type=wp-manga&m_orderby=%s", orderby)
	u := s.baseURL + "/" + qs
	if page > 1 {
		u = fmt.Sprintf("%s/page/%d/%s", s.baseURL, page, qs)
	}
	doc, _, err := fetchDoc(ctx, s.engine, s.name, u, s.baseURL)
	var items []MangaCard
	if err == nil {
		items = s.parseSearchCards(doc)
	}
	// 给已有卡片留出返回时间，补充接口不能耗尽整个来源预算。
	if deadline, ok := ctx.Deadline(); ok && len(items) < 5 {
		var cancel context.CancelFunc
		ctx, cancel = context.WithDeadline(ctx, deadline.Add(-min(time.Until(deadline)/4, 100*time.Millisecond)))
		defer cancel()
	}
	if page > 1 && len(items) < 5 {
		alt := fmt.Sprintf("%s/?s=&post_type=wp-manga&m_orderby=%s&paged=%d", s.baseURL, orderby, page)
		if d2, _, e2 := fetchDoc(ctx, s.engine, s.name, alt, s.baseURL); e2 == nil {
			if got := s.parseSearchCards(d2); len(got) > len(items) {
				items, err = got, nil
			}
		} else {
			err = e2
		}
	}
	if len(items) < 5 {
		gu := fmt.Sprintf("%s/manga/?m_orderby=%s", s.baseURL, orderby)
		if page > 1 {
			gu = fmt.Sprintf("%s/manga/page/%d/?m_orderby=%s", s.baseURL, page, orderby)
		}
		if d3, _, e3 := fetchDoc(ctx, s.engine, s.name, gu, s.baseURL); e3 == nil {
			if grid := s.parseGridCards(d3); len(grid) > len(items) {
				items, err = grid, nil
			}
		} else {
			err = e3
		}
	}
	if err != nil && len(items) > 0 {
		return items, ErrPartialListing
	}
	return items, err
}

func (s *MadaraSource) GetPopular(ctx context.Context, page int) ([]MangaCard, error) {
	return s.listingFor(ctx, "views", page)
}

func (s *MadaraSource) GetLatest(ctx context.Context, page int) ([]MangaCard, error) {
	return s.listingFor(ctx, "latest", page)
}

var madaraIDRe = regexp.MustCompile(`"manga_id"\s*:\s*"(\d+)"`)

func (s *MadaraSource) GetMangaInfo(ctx context.Context, mangaURL string) (MangaInfo, error) {
	doc, html, err := fetchDoc(ctx, s.engine, s.name, mangaURL, s.baseURL)
	if err != nil {
		return MangaInfo{}, err
	}
	titleEl := doc.Find(".post-title h1").First()
	titleEl.Find(".manga-title-badges").Remove()
	title := strings.TrimSpace(titleEl.Text())
	if title == "" {
		title = "Unknown"
	}

	mangaID, _ := doc.Find("[data-id]").First().Attr("data-id")
	if mangaID == "" {
		if m := madaraIDRe.FindStringSubmatch(html); len(m) > 1 {
			mangaID = m[1]
		}
	}
	cover := absURL(s.baseURL, imgSrc(doc.Find(".summary_image img").First()))
	desc := strings.TrimSpace(doc.Find(".summary__content p").First().Text())
	var genres []string
	doc.Find(".genres-content a").Each(func(_ int, a *goquery.Selection) {
		if t := strings.TrimSpace(a.Text()); t != "" {
			genres = append(genres, t)
		}
	})
	return MangaInfo{
		Title:       title,
		MangaID:     mangaID,
		URL:         mangaURL,
		Cover:       cover,
		Description: desc,
		Genres:      strings.Join(genres, ", "),
		Source:      s.name,
	}, nil
}

func (s *MadaraSource) GetChapters(ctx context.Context, mangaURL, mangaID string) ([]Chapter, error) {
	if mangaID == "" {
		if info, err := s.GetMangaInfo(ctx, mangaURL); err == nil {
			mangaID = info.MangaID
		}
	}
	var chapters []Chapter
	if mangaID != "" {
		form := url.Values{"action": {"manga_get_chapters"}, "manga": {mangaID}}
		resp, err := s.engine.DoHTML(
			ctx, s.name, http.MethodPost,
			s.baseURL+"/wp-admin/admin-ajax.php",
			mangaURL,
			strings.NewReader(form.Encode()),
			map[string]string{
				"Content-Type":     "application/x-www-form-urlencoded",
				"X-Requested-With": "XMLHttpRequest",
			},
		)
		if err == nil {
			raw, _ := io.ReadAll(io.LimitReader(resp.Body, 4<<20))
			_ = resp.Body.Close()
			if doc, derr := goquery.NewDocumentFromReader(strings.NewReader(string(raw))); derr == nil {
				chapters = s.extractChapterList(doc)
			}
		}
	}
	if len(chapters) == 0 {
		doc, _, err := fetchDoc(ctx, s.engine, s.name, mangaURL, s.baseURL)
		if err != nil {
			return nil, err
		}
		chapters = s.extractChapterList(doc)
	}
	return reverseChapters(chapters), nil
}

func (s *MadaraSource) extractChapterList(doc *goquery.Document) []Chapter {
	var out []Chapter
	doc.Find("li.wp-manga-chapter").Each(func(_ int, li *goquery.Selection) {
		a := li.Find("a").First()
		href, ok := a.Attr("href")
		if !ok || href == "" {
			return
		}
		out = append(out, Chapter{
			Title: strings.TrimSpace(a.Text()),
			URL:   absURL(s.baseURL, href),
			Date:  strings.TrimSpace(li.Find(".chapter-release-date i").First().Text()),
		})
	})
	return out
}

func (s *MadaraSource) GetChapterImages(ctx context.Context, chapterURL string) ([]string, error) {
	doc, _, err := fetchDoc(ctx, s.engine, s.name, chapterURL, s.baseURL)
	if err != nil {
		return nil, err
	}
	var images []string
	seen := map[string]bool{}
	doc.Find("img.wp-manga-chapter-img, .page-break img, .reading-content img").Each(func(_ int, img *goquery.Selection) {
		src := imgSrc(img)
		if src == "" || strings.HasSuffix(strings.ToLower(src), ".gif") || strings.Contains(strings.ToLower(src), "logo") {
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

func (s *MadaraSource) GetRemoteFavorites(ctx context.Context) RemoteFavoritesResult {
	if !s.remoteFavOK {
		return RemoteFavoritesResult{OK: false, Error: "该源暂不支持同步书架，请使用 URL 导入", Supported: false}
	}
	html, finalURL, code, err := fetchBody(ctx, s.engine, s.name, s.baseURL+"/user-settings/?tab=bookmark", s.baseURL)
	if err != nil {
		return RemoteFavoritesResult{OK: false, Error: "无法连接源站书架页，请稍后重试", Supported: true}
	}
	if code == 401 || code == 403 || strings.Contains(strings.ToLower(finalURL), "wp-login.php") {
		return RemoteFavoritesResult{OK: false, Error: "Cookie 无效或已过期，请重新粘贴", Supported: true}
	}
	doc, err := goquery.NewDocumentFromReader(strings.NewReader(html))
	if err != nil {
		return RemoteFavoritesResult{OK: false, Error: "解析书架页失败", Supported: true}
	}
	scope := doc.Find("#bookmark, .list-bookmark").First()
	if scope.Length() == 0 {
		return RemoteFavoritesResult{OK: true, Items: []MangaCard{}, Supported: true}
	}
	var out []MangaCard
	seen := map[string]bool{}
	scope.Find(".page-item-detail, .c-tabs-item__content, .bookmark-item").Each(func(_ int, item *goquery.Selection) {
		a := item.Find(".post-title a, h3 a, h5 a, a").First()
		href, _ := a.Attr("href")
		full := absURL(s.baseURL, href)
		if full == "" || strings.Contains(strings.ToLower(full), "/chapter") || seen[full] {
			return
		}
		title, _ := a.Attr("title")
		if strings.TrimSpace(title) == "" {
			title = strings.TrimSpace(a.Text())
		}
		if title == "" {
			return
		}
		seen[full] = true
		out = append(out, MangaCard{
			Title:  title,
			URL:    full,
			Cover:  s.NormalizeCover(absURL(s.baseURL, imgSrc(item.Find("img").First()))),
			Source: s.name,
		})
	})
	return RemoteFavoritesResult{OK: true, Items: out, Supported: true}
}
