package jm

import (
	"fmt"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"sync/atomic"
	"testing"

	"jovecomic/internal/sources"
)

func mockClient(t *testing.T, serve http.HandlerFunc) *Client {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Cookie") != "" || r.Header.Get("Authorization") != "" {
			t.Error("不应向提供方发送登录材料")
		}
		w.Header().Set("Content-Type", "application/json")
		serve(w, r)
	}))
	t.Cleanup(srv.Close)
	c, err := New(srv.URL + "/")
	if err != nil {
		t.Fatal(err)
	}
	return c
}

func TestProviderBoundary(t *testing.T) {
	c, err := New("")
	if err != nil || c.Enabled() || c.Status(t.Context()).State != "disabled" {
		t.Fatal("默认必须停用")
	}
	if _, err := c.Search(t.Context(), "123"); err != ErrDisabled {
		t.Fatalf("停用时仍可搜索：%v", err)
	}
	if err := c.Action(t.Context(), Action{}); err != ErrDisabled {
		t.Fatalf("停用时仍可写：%v", err)
	}
	for _, endpoint := range []string{"https://example.invalid", "http://192.168.1.1", "http://0.0.0.0", "http://localhost.invalid", "//127.0.0.1", "ftp://127.0.0.1", "http://user:pass@127.0.0.1", "http://localhost?x=1", "http://[::1]#x", "http://localhost:65536", "http://localhost:0", "http://127.0.0.1/../other", "http://127.0.0.1/%2e%2e"} {
		if _, err := New(endpoint); err == nil {
			t.Errorf("接受了非法端点 %q", endpoint)
		}
	}
	for _, endpoint := range []string{"http://127.0.0.1:8080/jm", "https://[::1]:8443", "http://localhost:9000"} {
		client, err := New(endpoint)
		if err != nil || !client.Enabled() || strings.Contains(client.base, "localhost") || client.http.Transport.(*http.Transport).Proxy != nil {
			t.Errorf("未正确限定回环：%s", endpoint)
		}
	}
	var followed atomic.Bool
	client := mockClient(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/follow" {
			followed.Store(true)
			return
		}
		http.Redirect(w, r, "/follow", http.StatusTemporaryRedirect)
	})
	if s := client.Status(t.Context()); s.State != "unavailable" || !s.Enabled || s.CheckedIn != nil || s.Account != "" || followed.Load() {
		t.Fatalf("跳转不应被跟随或视为正常：%+v", s)
	}
	if client.SupportsRemoteFavorites() || client.GetRemoteFavorites(t.Context()).OK {
		t.Fatal("不能使用旧同步通道跳过预览")
	}
}

func TestSourceAndDiscovery(t *testing.T) {
	ctx := t.Context()
	c := mockClient(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet {
			t.Errorf("普通阅读产生写入 %s", r.URL.Path)
		}
		q := r.URL.Query()
		switch r.URL.Path {
		case "/v1/browse":
			switch q.Get("kind") {
			case "id", "search":
				if q.Get("q") != "12" {
					t.Error("数字查询或编号归一错误")
				}
			case "category", "tag", "weekly", "ranking":
				if q.Get("q") != "甲 & 乙" || q.Get("period") != "month" || q.Get("page") != "2" {
					t.Errorf("专区参数错误：%v", q)
				}
			case "popular", "latest":
				fmt.Fprint(w, `{"items":[{"id":"12","title":"同名"},{"id":"13","title":"同名"}]}`)
				return
			default:
				t.Errorf("意外的栏目：%v", q)
			}
			fmt.Fprint(w, `{"items":[{"id":"012","title":"同名","cover":"cover.webp"},{"id":"12","title":"重复"}]}`)
		case "/v1/detail":
			fmt.Fprint(w, `{"id":"12","title":"同名","description":"合成简介","tags":["标签"],"series_id":"333"}`)
		case "/v1/chapters":
			if q.Get("id") == "13" {
				fmt.Fprint(w, `{"id":"13","chapters":[{"id":"13","title":"单话"}]}`)
				return
			}
			fmt.Fprint(w, `{"id":"12","chapters":[{"id":"90","title":"第一章"},{"id":"44","title":"第二章"}],"related_list":[{"id":"13"}]}`)
		case "/v1/images":
			if q.Get("id") != "12" || q.Get("chapter_id") != "90" {
				t.Error("章节和作品 ID 混用")
			}
			fmt.Fprint(w, `{"id":"12","chapter_id":"90","images":["z.jpg","b.png"]}`)
		case "/v1/album":
			fmt.Fprint(w, `{"id":"12","authors":["作者"],"characters":["角色"],"originals":["原作"],"tags":["标签"],"categories":["分类"]}`)
		default:
			t.Errorf("普通阅读不应请求 %s", r.URL.Path)
		}
	})
	if c.Name() != "JMComic" || c.BaseURL() != "https://jmcomic.invalid" {
		t.Fatal("来源身份不一致")
	}
	cards, err := c.Search(ctx, "12")
	if err != nil || len(cards) != 1 || cards[0].URL != albums+"12" || cards[0].Source != c.Name() || cards[0].Cover != c.base+"/media/cover.webp" {
		t.Fatalf("搜索结果不符：%v %v", cards, err)
	}
	for _, kind := range []string{"category", "tag", "weekly", "ranking", "id"} {
		q := "甲 & 乙"
		if kind == "id" {
			q = "0012"
		}
		got, err := c.Browse(ctx, kind, q, "month", 2)
		if err != nil || !reflect.DeepEqual(got, cards) {
			t.Fatalf("%s 与搜索身份不一致：%v %v", kind, got, err)
		}
	}
	popular, err := c.GetPopular(ctx, 1)
	latest, latestErr := c.GetLatest(ctx, 1)
	if err != nil || latestErr != nil || len(popular) != 2 || !reflect.DeepEqual(popular, latest) {
		t.Fatal("列表缺失标签不应丢失作品，同名不同编号不可合并")
	}
	info, chapters, err := sources.FetchDetail(ctx, c, cards[0].URL)
	if err != nil || info.MangaID != "12" || info.Genres != "标签" || len(chapters) != 2 || chapters[0].URL != albums+"12/chapter/90" || chapters[1].Title != "第二章" {
		t.Fatalf("详情与阅读顺序：%+v %+v %v", info, chapters, err)
	}
	single, err := c.GetChapters(ctx, albums+"13", "13")
	if err != nil || len(single) != 1 || single[0].Title != "单话" {
		t.Fatalf("单话目录：%v %v", single, err)
	}
	images, err := c.GetChapterImages(ctx, chapters[0].URL)
	if err != nil || !reflect.DeepEqual(images, []string{c.base + "/media/z.jpg", c.base + "/media/b.png"}) {
		t.Fatalf("清单不符：%v %v", images, err)
	}
	album, err := c.Album(ctx, "12")
	if err != nil || album.Favorited != nil || album.Comments == nil || album.Authors[0] != "作者" || album.Characters[0] != "角色" || album.Originals[0] != "原作" || album.Tags[0] != "标签" || album.Categories[0] != "分类" {
		t.Fatalf("作品扩展字段：%+v %v", album, err)
	}
}

func TestRejectInvalidListingsAndManifests(t *testing.T) {
	ctx := t.Context()
	c := mockClient(t, func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/v1/browse":
			fmt.Fprint(w, `{"items":[{"id":"2","title":"另一本"}]}`)
		case "/v1/images":
			fmt.Fprint(w, `{"id":"1","chapter_id":"2","images":["ok.png","https://example.invalid/page"]}`)
		case "/v1/chapters":
			fmt.Fprint(w, `{"id":"1","chapters":[{"id":"2","title":"第一章"},{"id":"02","title":"重复"}]}`)
		default:
			t.Errorf("非法目标不应发送请求：%s", r.URL.Path)
		}
	})
	for _, raw := range []string{"https://example.invalid/album/1", albums + "1?x=y", albums + "0", albums + "001", albums + "1/../2", "1"} {
		if _, err := c.GetMangaInfo(ctx, raw); err != ErrInvalid {
			t.Errorf("意外接受作品地址 %q", raw)
		}
	}
	if _, err := c.GetChapters(ctx, albums+"1", "2"); err != ErrInvalid {
		t.Fatal("作品编号与地址不匹配")
	}
	if _, err := c.Browse(ctx, "id", "1", "", 1); err != ErrUnavailable {
		t.Fatal("不能用其他编号的作品冒充检索结果")
	}
	if chapters, err := c.GetChapters(ctx, albums+"1", "1"); err == nil || len(chapters) != 0 {
		t.Fatal("重复章节不应作为完整目录")
	}
	if pages, err := c.GetChapterImages(ctx, albums+"1/chapter/2"); err == nil || len(pages) != 0 {
		t.Fatal("非法资源键不应产生部分清单")
	}
	if c.NormalizeCover("../status") != "" || c.NormalizeCover("//other.invalid/x") != "" {
		t.Fatal("封面不能指定其他目标")
	}
}
