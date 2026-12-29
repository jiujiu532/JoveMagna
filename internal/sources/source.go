package sources

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"

	"github.com/PuerkitoBio/goquery"
	"jovecomic/internal/httpclient"
)

type MangaCard struct {
	Title  string `json:"title"`
	URL    string `json:"url"`
	Cover  string `json:"cover"`
	Genres string `json:"genres"`
	Source string `json:"source"`
}

type MangaInfo struct {
	Title         string `json:"title"`
	MangaID       string `json:"manga_id"`
	URL           string `json:"url"`
	Cover         string `json:"cover"`
	Description   string `json:"description"`
	Genres        string `json:"genres"`
	Source        string `json:"source"`
	MediaDisabled bool   `json:"media_disabled,omitempty"`
}

type Chapter struct {
	Title string `json:"title"`
	URL   string `json:"url"`
	Date  string `json:"date"`
}

type RemoteFavoritesResult struct {
	OK        bool        `json:"ok"`
	Items     []MangaCard `json:"items"`
	Error     string      `json:"error,omitempty"`
	Warning   string      `json:"warning,omitempty"`
	Supported bool        `json:"supported"`
}

type Source interface {
	Name() string
	BaseURL() string
	Icon() string
	ProbePath() string
	SupportsRemoteFavorites() bool
	NormalizeCover(rawURL string) string
	AlternateCoverURL(rawURL string) string

	Search(ctx context.Context, keyword string) ([]MangaCard, error)
	GetPopular(ctx context.Context, page int) ([]MangaCard, error)
	GetLatest(ctx context.Context, page int) ([]MangaCard, error)
	GetMangaInfo(ctx context.Context, mangaURL string) (MangaInfo, error)
	GetChapters(ctx context.Context, mangaURL, mangaID string) ([]Chapter, error)
	GetChapterImages(ctx context.Context, chapterURL string) ([]string, error)
	GetRemoteFavorites(ctx context.Context) RemoteFavoritesResult
}

// 同页源按需实现，避免要求依赖作品 ID 的源或旧适配器改动。
type detailSource interface {
	getDetail(ctx context.Context, mangaURL string) (MangaInfo, []Chapter, error)
}

var (
	ErrPartialListing = errors.New("补充列表失败，已保留可用结果")
	ErrMangaInfo      = errors.New("获取漫画信息失败")
	ErrChapters       = errors.New("获取章节列表失败")
)

// FetchDetail 成功时目录始终为非 nil 切片。失败时用 errors.Is 区分
// ErrMangaInfo 和 ErrChapters；后者保留已取得的作品信息，但不返回残缺目录。
func FetchDetail(ctx context.Context, src Source, mangaURL string) (MangaInfo, []Chapter, error) {
	var info MangaInfo
	var chapters []Chapter
	var err error
	if samePage, ok := src.(detailSource); ok {
		info, chapters, err = samePage.getDetail(ctx, mangaURL)
	} else {
		info, err = src.GetMangaInfo(ctx, mangaURL)
		if err != nil {
			return detailInfoFailure(err)
		}
		chapters, err = src.GetChapters(ctx, mangaURL, info.MangaID)
		if err != nil {
			return info, nil, fmt.Errorf("%w: %w", ErrChapters, err)
		}
	}
	if err == nil && chapters == nil {
		chapters = []Chapter{}
	}
	return info, chapters, err
}

func detailInfoFailure(err error) (MangaInfo, []Chapter, error) {
	return MangaInfo{}, nil, fmt.Errorf("%w: %w", ErrMangaInfo, err)
}

func AllSources(engine *httpclient.Engine) []Source {
	return []Source{
		NewMadaraSource(engine, "https://manhwaclub.net", "ManhwaClub", "📘", true),
		NewMadaraSource(engine, "https://www.mangaread.org", "MangaRead", "📙", false),
		NewMangaDNASource(engine),
		NewManga18Source(engine),
		NewWebtoonCmsSource(engine, "https://manhwa18.cc", "Manhwa18CC", "📒", "webtoon", true),
		NewManhwa18NetSource(engine),
	}
}

func absURL(base, href string) string {
	href = strings.TrimSpace(href)
	if href == "" {
		return ""
	}
	if strings.HasPrefix(href, "//") {
		return "https:" + href
	}
	if strings.HasPrefix(href, "http://") || strings.HasPrefix(href, "https://") {
		return href
	}
	bu, err := url.Parse(strings.TrimRight(base, "/") + "/")
	if err != nil {
		return href
	}
	ru, err := url.Parse(href)
	if err != nil {
		return href
	}
	return bu.ResolveReference(ru).String()
}

func fetchBody(ctx context.Context, engine *httpclient.Engine, sourceName, rawURL, referer string) (string, string, int, error) {
	resp, err := engine.DoHTML(ctx, sourceName, http.MethodGet, rawURL, referer, nil, nil)
	if err != nil {
		return "", "", 0, err
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 8<<20))
	if err != nil {
		return "", resp.Request.URL.String(), resp.StatusCode, err
	}
	return string(raw), resp.Request.URL.String(), resp.StatusCode, nil
}

func fetchDoc(ctx context.Context, engine *httpclient.Engine, sourceName, rawURL, referer string) (*goquery.Document, string, error) {
	html, _, code, err := fetchBody(ctx, engine, sourceName, rawURL, referer)
	if err != nil {
		return nil, "", err
	}
	if code >= 400 {
		return nil, html, fmt.Errorf("http %d", code)
	}
	doc, err := goquery.NewDocumentFromReader(strings.NewReader(html))
	if err != nil {
		return nil, html, err
	}
	return doc, html, nil
}

func reverseChapters(chs []Chapter) []Chapter {
	for i, j := 0, len(chs)-1; i < j; i, j = i+1, j-1 {
		chs[i], chs[j] = chs[j], chs[i]
	}
	return chs
}

func imgSrc(sel *goquery.Selection) string {
	if sel == nil || sel.Length() == 0 {
		return ""
	}
	for _, attr := range []string{"data-src", "data-lazy-src", "data-original", "src"} {
		if v, ok := sel.Attr(attr); ok {
			v = strings.TrimSpace(v)
			if v != "" && !strings.HasPrefix(v, "data:") {
				return v
			}
		}
	}
	return ""
}
