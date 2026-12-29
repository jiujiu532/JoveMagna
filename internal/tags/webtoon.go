package tags

import (
	"bytes"
	"context"
	"errors"
	"io"
	"mime"
	"net/http"
	"regexp"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/PuerkitoBio/goquery"
)

// 白名单匹配完整原始链接，不接受端口、用户信息、编码分隔符、额外参数或章节链接。
var workURL = regexp.MustCompile(`^https://www\.webtoons\.com/(en|fr|es|de|id|th|zh-hant)/[a-z][a-z-]{0,39}/[a-z0-9][a-z0-9_-]{0,199}/list\?title_no=[1-9][0-9]{0,9}$`)

const pageLimit = 2 << 20

var (
	ErrURL         = errors.New("请填写 WEBTOON 公开作品页链接（https://www.webtoons.com/en/分类/作品/list?title_no=数字）")
	ErrDisabled    = errors.New("官网预览已停用")
	ErrMissing     = errors.New("官网未找到该作品")
	ErrUnavailable = errors.New("无法读取官网作品信息，请稍后重试或核对链接")
)

type page struct {
	URL       string    `json:"url"`
	Title     string    `json:"title"`
	Raw       []string  `json:"raw"`
	HasGenres bool      `json:"has_genres"`
	UpdatedAt time.Time `json:"updated_at"`
}

func (p *page) valid() bool {
	if p == nil || !workURL.MatchString(p.URL) || strings.TrimSpace(p.Title) == "" ||
		utf8.RuneCountInString(p.Title) > 300 || p.UpdatedAt.IsZero() || len(p.Raw) > 64 || (!p.HasGenres && len(p.Raw) > 0) {
		return false
	}
	for _, raw := range p.Raw {
		if !validTerm(raw) {
			return false
		}
	}
	return true
}

// 仅 preview 调用。独立客户端没有 CookieJar，不复制入站请求头，也不经过来源会话。
func (s *Store) fetch(ctx context.Context, rawURL string) (*page, error) {
	if !workURL.MatchString(rawURL) {
		return nil, ErrURL
	}
	if s.client == nil {
		return nil, ErrDisabled
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, rawURL, nil)
	if err != nil {
		return nil, ErrURL
	}
	req.Header.Set("Accept", "text/html")
	res, err := s.client.Do(req)
	if err != nil {
		return nil, ErrUnavailable
	}
	defer res.Body.Close()
	if res.StatusCode == http.StatusNotFound || res.StatusCode == http.StatusGone {
		return nil, ErrMissing
	}
	kind, params, err := mime.ParseMediaType(res.Header.Get("Content-Type"))
	if res.StatusCode != http.StatusOK || err != nil || kind != "text/html" || res.ContentLength > pageLimit ||
		(params["charset"] != "" && !strings.EqualFold(params["charset"], "utf-8")) {
		return nil, ErrUnavailable
	}
	body, err := io.ReadAll(io.LimitReader(res.Body, pageLimit+1))
	if err != nil || len(body) > pageLimit || !utf8.Valid(body) {
		return nil, ErrUnavailable
	}
	return parsePage(rawURL, body)
}

func parsePage(rawURL string, body []byte) (*page, error) {
	doc, err := goquery.NewDocumentFromReader(bytes.NewReader(body))
	if err != nil {
		return nil, ErrUnavailable
	}
	// 页面若声明作品地址，必须与预览目标一致；不跟随页面里的任何链接。
	identity := doc.Find(`head link[rel="canonical"], head meta[property="og:url"]`)
	for i := range identity.Length() {
		n := identity.Eq(i)
		if n.AttrOr("href", n.AttrOr("content", "")) != rawURL {
			return nil, ErrUnavailable
		}
	}
	header := doc.Find(".detail_header").First()
	title := header.Find("h1.subj, .info .subj").First().Text()
	if strings.TrimSpace(title) == "" && identity.Length() != 0 {
		title = doc.Find(`head meta[property="og:title"]`).First().AttrOr("content", "")
	}
	// 只读作品头部的分类和作品元数据，不把相关推荐、导航、关键词当成官方标签。
	genres := header.Find(".genre").AddSelection(doc.Find(`head meta[property="og:genre"], head meta[property="book:tag"]`))
	var raw []string
	genres.Each(func(_ int, n *goquery.Selection) {
		raw = append(raw, n.AttrOr("content", n.Text()))
	})
	p := &page{URL: rawURL, Title: strings.Join(strings.Fields(title), " "), Raw: terms(strings.Join(raw, ",")),
		HasGenres: genres.Length() > 0, UpdatedAt: time.Now().UTC()}
	// 有原文但无法解析，不得声称官网明确给出了空列表。
	if !p.valid() || (len(p.Raw) == 0 && strings.TrimSpace(strings.Join(raw, "")) != "") {
		return nil, ErrUnavailable
	}
	return p, nil
}
