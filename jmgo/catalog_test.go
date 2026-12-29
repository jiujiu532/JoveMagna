package jmgo

import (
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"slices"
	"strings"
	"testing"

	"github.com/PuerkitoBio/goquery"
)

type catalogTransport http.HandlerFunc

func (serve catalogTransport) RoundTrip(r *http.Request) (*http.Response, error) {
	w := httptest.NewRecorder()
	serve(w, r)
	return w.Result(), nil
}

func catalogClient(t *testing.T, opts Options, serve http.HandlerFunc) *Client {
	t.Helper()
	opts.Transport = catalogTransport(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != "GET" || r.URL.Scheme+"://"+r.URL.Host != webOrigin || r.Header.Get("Cookie") != "" || r.Header.Get("Authorization") != "" {
			t.Error("公开目录请求目标或身份不正确")
		}
		serve(w, r)
	})
	c, err := NewClient(opts)
	if err != nil {
		t.Fatal(err)
	}
	return c
}

func catalogDoc(t *testing.T, html string) *goquery.Document {
	t.Helper()
	doc, err := nativeHTML([]byte(html))
	if err != nil {
		t.Fatal(err)
	}
	return doc
}

func TestCatalogQuery(t *testing.T) {
	var path string
	c := catalogClient(t, Options{}, func(w http.ResponseWriter, r *http.Request) {
		path = r.URL.RequestURI()
		fmt.Fprint(w, `<div class="well-sm"></div>`)
	})
	for _, tc := range []struct {
		q    Query
		want string
	}{
		{Query{"search", "007", "", 2}, "/search/photos?main_tag=0&o=mr&page=2&search_query=007&t=a"},
		{Query{"tag", " 章节 &t=m ", "week", 2}, "/search/photos?main_tag=3&o=mr&page=2&search_query=" + url.QueryEscape("章节 &t=m") + "&t=a"},
		{Query{"tag", "", "week", 2}, "/albums?o=mr&page=2&t=a"},
		{Query{Kind: "popular", Page: 2}, "/albums?o=mv&page=2&t=a"},
		{Query{Kind: "latest"}, "/albums?o=mr&page=1&t=a"},
		{Query{Kind: "ranking", Period: "day", Page: 2}, "/albums?o=mv&page=2&t=t"},
		{Query{Kind: "ranking", Page: 2}, "/albums?o=mv&page=2&t=w"},
		{Query{Kind: "ranking", Period: "week", Page: 2}, "/albums?o=mv&page=2&t=w"},
		{Query{Kind: "ranking", Period: "month", Page: 2}, "/albums?o=mv&page=2&t=m"},
		{Query{Kind: "ranking", Period: "all", Page: 2}, "/albums?o=mv&page=2&t=a"},
		{Query{"category", "全部", "week", 2}, "/albums?o=mr&page=2&t=a"},
		{Query{"category", " DouJin ", "week", 2}, "/albums/doujin?o=mr&page=2&t=a"},
		{Query{"category", "韓漫", "week", 2}, "/albums/hanman?o=mr&page=2&t=a"},
		{Query{"category", "单本", "week", 2}, "/albums/single?o=mr&page=2&t=a"},
		{Query{"category", "短篇", "week", 2}, "/albums/short?o=mr&page=2&t=a"},
		{Query{"category", "其他", "week", 2}, "/albums/another?o=mr&page=2&t=a"},
		{Query{"category", "english_site", "week", 2}, "/albums/meiman?o=mr&page=2&t=a"},
		{Query{"category", "3d", "week", 2}, "/albums/3D?o=mr&page=2&t=a"},
		{Query{"category", "another_cosplay", "week", 2}, "/albums/another/sub/cosplay?o=mr&page=2&t=a"},
		{Query{Kind: "weekly", Period: "week"}, "/week?type=manga"},
		{Query{Kind: "weekly", Page: 2}, ""}, {Query{Kind: "id", Text: "12", Page: 2}, ""},
	} {
		path = ""
		got, err := c.Browse(t.Context(), tc.q)
		if err != nil || got == nil || len(got) != 0 || path != tc.want {
			t.Errorf("%+v: %s, %+v, %v", tc.q, path, got, err)
		}
	}
	path = ""
	for _, q := range []Query{
		{Kind: "category", Text: "../photo/2"}, {Kind: "category", Text: "doujin%2fsub%2fCG"},
		{Kind: "category", Text: "single?x"}, {Kind: "category", Text: "未知"}, {Kind: "ranking", Period: "year"},
		{Kind: "search", Text: " "}, {Kind: "tag", Text: strings.Repeat("信", 342)}, {Kind: "latest", Page: -1},
		{Kind: "id", Text: "12/"}, {Kind: "id", Text: "0"}, {Kind: "id", Text: "12", Page: -1}, {},
	} {
		if _, err := c.Browse(t.Context(), q); !errors.Is(err, ErrInvalid) || path != "" {
			t.Errorf("非法查询不应请求：%+v, %s, %v", q, path, err)
		}
	}
	for _, id := range []string{"", "0", "12?q", "../12", strings.Repeat("1", 33)} {
		if _, err := c.Album(t.Context(), id); !errors.Is(err, ErrInvalid) || path != "" {
			t.Errorf("非法编号不应请求：%s, %s, %v", id, path, err)
		}
	}
}

func TestCatalogList(t *testing.T) {
	doc := catalogDoc(t, `<div class="search-pagination-total">共 1,234 部</div>
		<div class="list-col"><a href="/album/999">非封面</a>
		  <div class="thumb-overlay-albums"><a href="https://example.invalid/album/0012/slug?q=9"><img title="备用"></a></div>
		  <div class="video-text-block"><div class="video-title title-truncate">作品 <b>A &amp; B</b></div>
		    <span class="label-category">分类</span><div class="title-truncate"><a href="?main_tag=2">作者</a></div>
		    <div class="title-truncate tags"><a> 来源 </a><a>来源</a><a href="?main_tag=2">作者</a><span data-type="author"><a>作者</a></span></div>
		  </div>
		</div>
		<div class="list-col"><a href="/album/12">重复</a></div>
		<div class="list-col"><a href="/album/13"><img title=" 备用 &amp; 标题 "></a></div>
		<div class="list-col"><a href="/album/14/"></a></div>
		<div class="list-col"><a href="/album/15"></a></div>
		<div class="list-col"><a href="/album/015" title="后补"></a><div class="tags"><a>补全标签</a></div><div class="paid"></div></div>
		<div class="list-col"><a href="/album/16x"><img title="非法"></a></div>
		<div id="related_comics"><div class="list-col"><a href="/album/17"></a></div></div>`)
	items, err := parseCatalogList(doc)
	if err != ErrPartialListing || len(items) != 4 {
		t.Fatalf("编号 16x 损坏时应保留有效作品并提示残缺：%+v, %v", items, err)
	}
	if first := items[0]; first.ID != "12" || first.Name != "作品 A & B" || first.Author != "作者" || !slices.Equal(first.Tags, []string{"来源"}) || first.Restricted {
		t.Errorf("卡片字段混淆：%+v", first)
	}
	if items[1].Name != "备用 & 标题" || items[2].ID != "14" || items[2].Name != "" || items[3].Name != "后补" || !slices.Equal(items[3].Tags, []string{"补全标签"}) || !items[3].Restricted {
		t.Errorf("空标题或重复项处理有误：%+v", items)
	}
}

func TestCatalogWeeklyAndLegacy(t *testing.T) {
	weekly := `<li class="week-time-item"><a href="/week/7"><p class="week-title">第七期</p></a></li>
		<div class="video-text-block"><div><a href="/album/22/new"><p class="video-title">周选</p></a></div>
		<p class="title-truncate"><a>甲</a><a>乙</a></p><div class="title-truncate tags"><a>周选标签</a></div></div>`
	items, err := parseCatalogList(catalogDoc(t, weekly))
	if err != nil || len(items) != 1 || items[0].ID != "22" || items[0].Name != "周选" || items[0].Author != "甲, 乙" || !slices.Equal(items[0].Tags, []string{"周选标签"}) {
		t.Fatalf("周选：%+v, %v", items, err)
	}
	legacy := `<div class="well well-sm"><a href="/album/23/a"><img title="旧搜索"></a>
		<div class="title-truncate tags"><a>甲</a></div><div class="clearfix"></div></div>
		<a href="/album/24/b"><img title="旧分类"></a><div class="label-loveicon"></div>
		<div class="title-truncate tags"><a>乙</a></div><div class="clearfix"></div>`
	items, err = parseCatalogList(catalogDoc(t, legacy))
	if err != nil || len(items) != 2 || items[0].Name != "旧搜索" || items[1].Name != "旧分类" || !slices.Equal(items[0].Tags, []string{"甲"}) || !slices.Equal(items[1].Tags, []string{"乙"}) {
		t.Fatalf("旧版卡片应各自取标签：%+v, %v", items, err)
	}
}

func TestCatalogEmptyAndError(t *testing.T) {
	for _, html := range []string{`<div class="well well-sm"></div>`, `<div class="search-pagination-total">共 0 部</div>`, `<span class="text-white">0</span> 搜尋結果`} {
		if got, err := parseCatalogList(catalogDoc(t, html)); err != nil || got == nil || len(got) != 0 {
			t.Errorf("合法空页 %s：%v, %v", html, got, err)
		}
	}
	for _, html := range []string{
		`<a href="/album/12/">未知页面</a>`, `<span class="text-white"></span>`, `<div class="search-pagination-total">共 21 部</div>`,
		`<div class="well-sm"></div><fieldset><legend>錯誤</legend><div>關鍵字過短</div></fieldset>`,
		`<div class="list-col"><a href="/album/0000"></a></div>`, `<div class="alert-danger">错误</div><div class="list-col"><a href="/album/12"></a></div>`,
	} {
		if _, err := parseCatalogList(catalogDoc(t, html)); !errors.Is(err, ErrUnavailable) {
			t.Errorf("不得把错误或未知页面作为结果：%s, %v", html, err)
		}
	}
}

const catalogHeader = `<span class="number">编号：JM0012</span><h1 id="book-name">样本 &amp; 标题</h1>`
const catalogSample = catalogHeader + `
	<span itemprop="author" data-type="works"><a>原作</a></span><span itemprop="author" data-type="actor"><a>角色</a></span>
	<span itemprop="author" data-type="author"><a>作者</a><a> 作者 </a></span><span data-type="tags"><a>甲</a><a>乙</a></span>
	<span class="label-category">分类</span><span class="label-sub">副分类</span><h2>敘述：简介 <b>A &amp; B</b></h2>
	<span class="pagecount">页数:1,200</span><span>上架日期 : 2026-12-01</span><span>更新日期：2026-12-03</span>
	<span id="albim_likes_12">54</span><span>123</span><span>次觀看</span><div id="total_video_comments">9</div>
	<a href="/photo/12/">阅读</a><div class="episode-list">
	  <a href="/photo/71/slug"><li data-album="71">第 2 话 <b>末尾</b><span class="pull-right">2026-12-03</span></li></a>
	  <a href="/photo/92/" data-album="092" data-date="2026-12-01">第1話 序 &amp; 章</a>
	  <a data-album="92" data-date="2026-12-01">第1話 序 &amp; 章</a>
	</div>
	<div id="related_comics"><span class="number">JM43</span><div data-price="30" data-album="88">第3話 推荐</div>
	  <a href="/photo/88/"></a><span data-type="author"><a>其他</a></span><span class="label-category">无关</span></div>`

func TestCatalogAlbum(t *testing.T) {
	doc := catalogDoc(t, catalogSample)
	got, err := parseCatalogAlbum(doc, "12")
	if err != nil || got.ID != "12" || got.Name != "样本 & 标题" || got.Restricted || got.Description != "简介 A & B" || got.PageCount != 1200 {
		t.Fatalf("主作品：%+v, %v", got, err)
	}
	if !slices.Equal(got.Authors, []string{"作者"}) || !slices.Equal(got.Characters, []string{"角色"}) || !slices.Equal(got.Originals, []string{"原作"}) || !slices.Equal(got.Tags, []string{"甲", "乙"}) || !slices.Equal(got.Categories, []string{"分类", "副分类"}) {
		t.Errorf("元数据串项：%+v", got)
	}
	if got.PubDate != "2026-12-01" || got.UpdateDate != "2026-12-03" || got.Likes != "54" || got.Views != "123" || got.CommentCount != 9 {
		t.Errorf("日期或计数异常：%+v", got)
	}
	want := []Episode{
		{PhotoID: "92", Index: 1, Title: "序 & 章", PubDate: "2026-12-01"},
		{PhotoID: "71", Index: 2, Title: "末尾", PubDate: "2026-12-03"},
	}
	if !slices.Equal(got.Episodes, want) || doc.Find("#related_comics").Length() != 1 {
		t.Errorf("应按话序排列、忽略推荐且不修改原文档：%+v", got.Episodes)
	}
}

func TestCatalogIdentityAndChapters(t *testing.T) {
	for _, html := range []string{
		`<h1 id="book-name">无编号</h1>`, `<span class="number">JM12</span><h1 id="book-name"> </h1>`,
		strings.Replace(catalogHeader, "JM0012", "JM120", 1), catalogHeader + `<span class="number">JM34</span>`,
		`<div id="related_comics">` + catalogHeader + `</div>`,
	} {
		if _, err := parseCatalogAlbum(catalogDoc(t, html), "12"); !errors.Is(err, ErrUnavailable) {
			t.Errorf("未核对主作品：%s, %v", html, err)
		}
	}
	got, err := parseCatalogAlbum(catalogDoc(t, catalogHeader+`<a href="/photo/012/one">开始阅读</a><div id="related_comics"><a href="/photo/9/"></a></div>`), "12")
	if err != nil || !slices.Equal(got.Episodes, []Episode{{PhotoID: "12", Index: 1, Title: got.Name}}) {
		t.Fatalf("明确的单话：%+v, %v", got, err)
	}
	got, err = parseCatalogAlbum(catalogDoc(t, catalogHeader+`<div data-album="91">第0話</div>`), "12")
	if err != nil || !slices.Equal(got.Episodes, []Episode{{PhotoID: "91", Index: 0, Title: "第0话"}}) {
		t.Fatalf("零话和无副标题：%+v, %v", got, err)
	}
	for _, html := range []string{
		"", `<a href="/photo/123/">其他作品</a>`, `<div id="related_comics"><a href="/photo/12/"></a></div>`,
		`<a href="/photo/12/"></a><a href="/photo/13/"></a>`, `<a href="/photo/12/" data-album="91">第1話</a>`,
		`<a href="/photo/12/" data-album="91">开始阅读</a>`,
		`<div class="episode-list"><a data-album="91" href="/photo/91/">第1話</a><a href="/photo/92/">第2話</a></div>`,
		`<div data-album="91">第1話</div><div data-album="92">第1話</div>`,
		`<div data-album="91">第1話</div><div data-album="091">第2話</div>`,
		`<div data-album="91">第1話</div><div data-album="x">第2話</div><a href="/photo/12/"></a>`,
	} {
		album, err := parseCatalogAlbum(catalogDoc(t, catalogHeader+html), "12")
		if err != nil || album.Name == "" || len(album.Episodes) != 0 {
			t.Errorf("无可靠目录时应只保留详情：%s, %+v, %v", html, album, err)
		}
	}
}

func TestCatalogCardRestricted(t *testing.T) {
	for _, markup := range []string{
		`<div class="list-col locked"><a href="/album/1" title="样本"></a></div>`,
		`<div class="list-col" data-price="5"><a href="/album/1" title="样本"></a></div>`,
		`<div class="list-col"><a href="/album/1" title="样本"></a>会员专享</div>`,
	} {
		cards, err := parseCatalogList(catalogDoc(t, markup))
		if err != nil || len(cards) != 1 || !cards[0].Restricted {
			t.Errorf("遗漏卡片限制：%s，%v", markup, err)
		}
	}
}

func TestCatalogRestricted(t *testing.T) {
	for html, want := range map[string]bool{
		`<div data-price="5"></div>`: true, `<div data-purchased="1"></div>`: true,
		`<a href="/photo/12/" data-restricted="true">阅读</a>`: true, `<div class="paywall"></div>`: true,
		`<button>購買後觀看</button>`: true, `<div>付费阅读</div>`: true, `<div>需要购买</div>`: true,
		`<div>內容受限</div>`: true, `<span class="price">15</span>`: true, `<div data-pay="1"></div>`: true,
		`<div data-price="0" data-purchased="0" data-paid="false"></div>`:                false,
		`<script>const text="付费"</script><div id="related_comics" class="paid">付费</div>`: false,
	} {
		got, err := parseCatalogAlbum(catalogDoc(t, catalogHeader+html), "12")
		if err != nil || got.Restricted != want {
			t.Errorf("受限标记 %s：%t, %v", html, got.Restricted, err)
		}
	}
}

func TestCatalogPublicFlow(t *testing.T) {
	var searches, details int
	c := catalogClient(t, Options{}, func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/search/photos":
			searches++
			switch r.URL.Query().Get("search_query") {
			case "0012", "13":
				http.Redirect(w, r, "/album/12/title?ignore=1", 302)
			case "blank":
				fmt.Fprint(w, `<div class="list-col"><a href="/album/12/"></a></div>`)
			case "wrong":
				http.Redirect(w, r, "https://example.invalid/album/12/", 302)
			default:
				t.Error("搜索参数丢失")
			}
		case "/album/12/":
			details++
			if r.URL.RawQuery != "" {
				t.Error("不应访问重定向携带的参数")
			}
			fmt.Fprintf(w, `<script>const html = base64DecodeUtf8("%s")</script>`, base64.StdEncoding.EncodeToString([]byte(catalogSample)))
		default:
			t.Errorf("意外请求 %s", r.URL.Path)
		}
	})
	for _, q := range []Query{{Kind: "search", Text: "0012"}, {Kind: "search", Text: "blank"}, {Kind: "id", Text: "012"}} {
		cards, err := c.Browse(t.Context(), q)
		if err != nil || len(cards) != 1 || cards[0].ID != "12" || cards[0].Name != "样本 & 标题" || cards[0].Author != "作者" || !slices.Equal(cards[0].Tags, []string{"甲", "乙"}) {
			t.Fatalf("精确命中或补题失败 %+v: %v", cards, err)
		}
	}
	if searches != 2 || details != 3 {
		t.Fatalf("数字关键词应走搜索，默认不缓存：%d, %d", searches, details)
	}
	for _, q := range []string{"13", "wrong"} {
		if _, err := c.Search(t.Context(), q, 0); !errors.Is(err, ErrUnavailable) {
			t.Error("错误重定向", err)
		}
	}
	if cards, err := c.Search(t.Context(), "0012", 2); err != nil || len(cards) != 0 || details != 3 {
		t.Fatalf("精确命中无第二页：%+v, %v", cards, err)
	}
}

func TestCatalogPartialListing(t *testing.T) {
	const blank = `<div class="list-col"><a href="/album/12/"></a></div>`
	var lists, details int
	c := catalogClient(t, Options{}, func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/albums":
			lists++
			if lists != 4 {
				fmt.Fprint(w, `<div class="list-col"><a href="/album/1/" title="已有作品"></a></div>`)
			}
			fmt.Fprint(w, blank)
			if lists == 3 {
				fmt.Fprint(w, `<div class="list-col"><a href="/album/13/"></a></div>`)
			}
		case "/album/12/":
			details++
			if lists == 1 || lists == 4 {
				w.WriteHeader(502)
			} else {
				fmt.Fprint(w, catalogHeader)
			}
		default:
			t.Error("不应补查第二部")
		}
	})
	for i, want := range []struct {
		count int
		err   error
	}{{1, ErrPartialListing}, {2, nil}, {2, ErrPartialListing}, {0, ErrUnavailable}} {
		got, err := c.Browse(t.Context(), Query{Kind: "popular"})
		if len(got) != want.count || !errors.Is(err, want.err) || lists != i+1 || details != i+1 || (len(got) == 2 && got[1].Name != "样本 & 标题") {
			t.Fatalf("第 %d 次残缺列表处理错误：%+v, %v, 请求 %d/%d", i+1, got, err, lists, details)
		}
	}
}

func TestCatalogPartialCauses(t *testing.T) {
	for _, tc := range []struct {
		name, extra string
		want        error
	}{
		{"详情超时", `<div class="list-col"><a href="/album/12/"></a></div>`, ErrPartialListing},
		{"损坏编号", `<div class="list-col"><a href="/album/12x/" title="损坏"></a></div>`, ErrPartialListing},
		{"非作品节点", `<div class="list-col"><a href="/notice/" title="公告"></a></div>`, nil},
	} {
		t.Run(tc.name, func(t *testing.T) {
			c := catalogClient(t, Options{CacheAlbum: func(context.Context, string, func(context.Context) (Album, error)) (Album, error) {
				return Album{}, context.DeadlineExceeded
			}}, func(w http.ResponseWriter, _ *http.Request) {
				fmt.Fprint(w, `<div class="list-col"><a href="/album/1/" title="有效"></a></div>`+tc.extra)
			})
			got, err := c.Search(t.Context(), "书", 1)
			if err != tc.want || len(got) != 1 || got[0].Name != "有效" {
				t.Errorf("应保留已确认条目并区分残缺和非作品节点：%v %v", got, err)
			}
		})
	}
}

func TestCatalogCacheIsolation(t *testing.T) {
	var cached Album
	var calls int
	opts := Options{CacheAlbum: func(ctx context.Context, id string, fetch func(context.Context) (Album, error)) (Album, error) {
		if cached.ID == "" {
			if id != "12" {
				t.Errorf("未规范化缓存键 %q", id)
			}
			var err error
			cached, err = fetch(ctx)
			return cached, err
		}
		return cached, nil
	}}
	serve := func(w http.ResponseWriter, r *http.Request) {
		calls++
		fmt.Fprint(w, catalogSample+`<div class="locked"></div>`)
	}
	c := catalogClient(t, opts, serve)
	got, err := c.Album(t.Context(), "0012")
	if err != nil || cached.source == nil || cached.source.client != c || cached.source.id != "12" || cached.source.count != 1200 || !cached.source.restricted {
		t.Fatal("缓存缺少原始快照", got, err)
	}
	got.Authors[0], got.Characters[0], got.Originals[0], got.Tags[0], got.Categories[0], got.Episodes[0].PhotoID = "", "", "", "", "", ""
	cards, err := c.Browse(t.Context(), Query{Kind: "id", Text: "12"})
	if err != nil || len(cards) != 1 || !cards[0].Restricted {
		t.Fatal(cards, err)
	}
	cards[0].Tags[1] = ""
	got, err = c.Album(t.Context(), "12")
	if err != nil || calls != 1 || got.Authors[0] != "作者" || got.Characters[0] != "角色" || got.Originals[0] != "原作" || !slices.Equal(got.Tags, []string{"甲", "乙"}) || got.Categories[0] != "分类" || got.Episodes[0].PhotoID != "92" {
		t.Fatalf("修改返回值污染缓存：%+v, %v, 请求 %d 次", got, err, calls)
	}
	cached.Episodes[0].PhotoID = "改动"
	if cached.source.episodes[0].PhotoID != "92" {
		t.Error("媒体依据与缓存公开字段共享切片")
	}
	other := catalogClient(t, opts, serve)
	if _, err := other.Album(t.Context(), "12"); !errors.Is(err, ErrUnavailable) {
		t.Error("接受了另一客户端的快照", err)
	}
	if _, err := c.Album(t.Context(), "13"); !errors.Is(err, ErrUnavailable) {
		t.Error("接受了另一作品的快照", err)
	}
	cached.ID = "13"
	if _, err := c.Album(t.Context(), "13"); !errors.Is(err, ErrUnavailable) {
		t.Error("公开字段可伪造快照编号", err)
	}
	cached.source = nil
	if _, err := c.Album(t.Context(), "13"); !errors.Is(err, ErrUnavailable) {
		t.Error("接受了丢失来源的快照", err)
	}
}

func TestCatalogCancellation(t *testing.T) {
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	c := catalogClient(t, Options{}, func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, "/album/12/", 302)
		cancel()
	})
	if _, err := c.Search(ctx, "12", 2); !errors.Is(err, context.Canceled) {
		t.Error("重定向遇取消不能当成空页", err)
	}
	for _, stop := range []string{"/search/photos", "/album/12/"} {
		ctx, cancel := context.WithCancel(t.Context())
		c := catalogClient(t, Options{}, func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path == stop {
				cancel()
				w.WriteHeader(502)
				if !errors.Is(r.Context().Err(), context.Canceled) {
					t.Error("请求未继承取消")
				}
				return
			}
			fmt.Fprint(w, `<div class="list-col"><a href="/album/1/" title="已有作品"></a></div><div class="list-col"><a href="/album/12/"></a></div>`)
		})
		got, err := c.Search(ctx, "stop", 1)
		cancel()
		if !errors.Is(err, context.Canceled) || len(got) != 0 {
			t.Errorf("%s 取消被误报为部分结果：%+v, %v", stop, got, err)
		}
		if _, err := c.Browse(ctx, Query{Kind: "weekly", Page: 2}); !errors.Is(err, context.Canceled) {
			t.Error("取消后仍返回成功空页", err)
		}
	}
}
