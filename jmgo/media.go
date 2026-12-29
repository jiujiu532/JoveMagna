package jmgo

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"net/url"
	"regexp"
	"slices"
	"strconv"
	"strings"
)

const (
	coverHost     = "cdn-msp.jmapiproxy1.cc"
	maxImageBytes = 32 << 20
	maxPages      = 4096
)

var (
	pageName     = regexp.MustCompile(`^[a-zA-Z0-9_-]{1,128}\.(?i:jpg|jpeg|webp|png|gif)$`)
	versionQuery = regexp.MustCompile(`^v=[0-9]{1,32}$`)
	photoFields  = regexp.MustCompile(`\bvar\s+(series_id|scramble_id|page_arr)\s*=\s*([^;]+);`)
)

// 仅接受 jmapi-go v0.1.0 和 Python 2.7.16 明列的公开图床，不根据页面动态扩充。
func imageHost(host string) bool {
	switch host {
	case coverHost, "cdn-msp.jmapiproxy2.cc", "cdn-msp2.jmapiproxy2.cc", "cdn-msp3.jmapiproxy2.cc",
		"cdn-msp.jmapinodeudzn.net", "cdn-msp3.jmapinodeudzn.net",
		"cdn-msp.jmdanjonproxy.vip", "cdn-msp2.jmdanjonproxy.vip", "cdn-msp.jmdanjonproxy.xyz",
		"cdn-msp12.jmdanjonproxy.xyz", "cdn-msp.jmapiproxy3.cc", "cdn-msp2.jmapiproxy3.cc":
		return true
	}
	return false
}

// Page 是原客户端签发的只读页。可复制或调整返回切片的顺序，不会改变页码或取图目标。
type Page struct {
	index   int
	version string
	image   *pageImage
}

type pageImage struct {
	client      *Client
	target, ext string
	pieces      int
}

// Index 返回从 1 开始的原始页码。
func (p Page) Index() int { return p.index }

// Extension 返回交付图片的后缀（含点），重新排版后为 .png。
func (p Page) Extension() string {
	if p.image == nil {
		return ""
	}
	if p.image.pieces > 0 {
		return ".png"
	}
	return p.image.ext
}

// Version 返回整章清单的 32 位小写十六进制摘要，不是图片内容摘要。
func (p Page) Version() string { return p.version }

// Pages 读取当前作品的一话。归属、页数及开放状态只认原客户端保存的作品快照。
func (c *Client) Pages(ctx context.Context, album Album, chapterID string) ([]Page, error) {
	if c == nil || !c.media {
		return nil, ErrUnsupported
	}
	a := album.source
	chapterID = number(chapterID)
	if a == nil || a.client != c || a.id == "" || a.id != album.ID || number(a.id) != a.id || chapterID == "" {
		return nil, ErrInvalid
	}
	if a.restricted {
		return nil, ErrUnsupported
	}
	if !slices.ContainsFunc(a.episodes, func(ep Episode) bool { return ep.PhotoID == chapterID }) {
		return nil, ErrRejected
	}
	doc, _, err := c.document(ctx, "/photo/"+chapterID+"/", nil)
	if err != nil {
		return nil, err
	}
	root := catalogPage(doc)
	if catalogRestricted(root) {
		return nil, ErrUnsupported
	}
	// og:url 只核对话号，不跟随其中的链接。
	meta := root.Find(`meta[property="og:url"]`)
	u, err := url.Parse(meta.AttrOr("content", ""))
	if err != nil || meta.Length() != 1 || !strings.HasPrefix(u.EscapedPath()+"/", "/photo/"+chapterID+"/") || strings.Contains(u.Path+"/", "/../") {
		return nil, ErrUnavailable
	}
	fields := make(map[string]string)
	for _, script := range doc.Find("script:not([src])").EachIter() {
		for _, m := range photoFields.FindAllStringSubmatch(script.Text(), -1) {
			value := strings.TrimSpace(m[2])
			if old, ok := fields[m[1]]; ok && old != value {
				return nil, ErrUnavailable
			}
			fields[m[1]] = value
		}
	}
	series := fields["series_id"]
	if series == "0" && len(a.episodes) == 1 {
		series = chapterID
	}
	id, idErr := strconv.ParseUint(chapterID, 10, 64)
	threshold, err := strconv.ParseUint(fields["scramble_id"], 10, 64)
	if series != a.id || idErr != nil || err != nil || !decimal.MatchString(fields["scramble_id"]) {
		return nil, ErrUnavailable
	}
	names := pageNames(fields["page_arr"])
	if len(names) == 0 || (len(a.episodes) == 1 && a.count > 0 && a.count != len(names)) {
		return nil, ErrUnavailable
	}
	first := root.Find(`[id^="album_photo"][data-page="0"][data-original]`)
	firstURL := first.AttrOr("data-original", "")
	u, err = url.Parse(firstURL)
	base := "/media/photos/" + chapterID + "/"
	if err != nil || first.Length() != 1 || u.Scheme != "https" || !imageHost(u.Host) || u.User != nil ||
		strings.Contains(firstURL, "#") || u.ForceQuery || u.EscapedPath() != base+names[0] || (u.RawQuery != "" && !versionQuery.MatchString(u.RawQuery)) {
		return nil, ErrUnavailable
	}
	// 沿用原清单摘要。缺版本时保留空查询，不用临时时间戳；换图床不改变版本。
	raw, _ := json.Marshal([]any{a.id, chapterID, u.RawQuery, fields["scramble_id"], names})
	hash := sha256.Sum256(raw)
	version := hex.EncodeToString(hash[:16])
	pages := make([]Page, len(names))
	for i, name := range names {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		target := url.URL{Scheme: "https", Host: u.Host, Path: base + name, RawQuery: u.RawQuery}
		stem, suffix, _ := strings.Cut(name, ".")
		img := &pageImage{client: c, target: target.String(), ext: "." + strings.ToLower(suffix)}
		if img.ext != ".gif" {
			img.pieces = pagePieces(id, threshold, stem)
		}
		pages[i] = Page{index: i + 1, version: version, image: img}
	}
	return pages, nil
}

func pageNames(raw string) []string {
	// 文件名不含逗号；先限制元素数量，避免为超长数组分配大量字符串。
	if strings.Count(raw, ",") >= maxPages {
		return nil
	}
	var names []string
	if json.Unmarshal([]byte(raw), &names) != nil {
		// 旧页的单引号数组只接受简单字面量，不解释表达式或脚本。
		if strings.ContainsAny(raw, `"\`) || json.Unmarshal([]byte(strings.ReplaceAll(raw, "'", `"`)), &names) != nil {
			return nil
		}
	}
	seen := make(map[string]bool, len(names))
	for _, name := range names {
		if !pageName.MatchString(name) || seen[name] {
			return nil
		}
		seen[name] = true
	}
	return names
}

// ReadImage 只读取本客户端生成的页，不接受外部地址。
func (c *Client) ReadImage(ctx context.Context, page Page) ([]byte, error) {
	if c == nil || !c.media {
		return nil, ErrUnsupported
	}
	if page.image == nil || page.image.client != c {
		return nil, ErrInvalid
	}
	return page.image.read(ctx)
}

// Cover 按作品编号读取公开 JPEG 封面。
func (c *Client) Cover(ctx context.Context, id string) ([]byte, error) {
	if c == nil || !c.media {
		return nil, ErrUnsupported
	}
	if id = number(id); id == "" {
		return nil, ErrInvalid
	}
	img := pageImage{client: c, target: "https://" + coverHost + "/media/albums/" + id + "_3x4.jpg", ext: ".jpg"}
	return img.read(ctx)
}

func (p *pageImage) read(ctx context.Context) ([]byte, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, p.target, nil)
	if err != nil || req.URL.Scheme != "https" || !imageHost(req.URL.Host) || req.URL.User != nil {
		return nil, ErrInvalid
	}
	req.Header.Set("Referer", webOrigin+"/")
	res, err := p.client.images.Do(req)
	if err != nil {
		return nil, transportError(ctx, err)
	}
	defer res.Body.Close()
	data, err := nativeBody(ctx, res, maxImageBytes, ErrBrokenImage)
	if err != nil {
		return nil, err
	}
	return p.render(ctx, data)
}
