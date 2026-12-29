package jm

import (
	"fmt"
	"net/http"
	"slices"
	"sync/atomic"
	"testing"
)

// HTML 卡片、章节顺序、查询别名和错误样本由 SDK 的 TestCatalog 系列逐项核对。
// 此处通过本站实际入口检查查询、缓存和字段转换。
func TestNativeCatalogQuery(t *testing.T) {
	for _, tc := range []struct{ kind, text, period, path string }{
		{"tag", " 章节 &t=m ", "week", "/search/photos?main_tag=3&o=mr&page=1&search_query=%E7%AB%A0%E8%8A%82+%26t%3Dm&t=a"},
		{"weekly", "", "", "/week?type=manga"},
		{"ranking", "", "day", "/albums?o=mv&page=1&t=t"},
		{"category", "韓漫", "", "/albums/hanman?o=mr&page=1&t=a"},
	} {
		t.Run(tc.kind, func(t *testing.T) {
			var calls atomic.Int32
			c := fixtureNative(t, true, func(w http.ResponseWriter, r *http.Request) {
				calls.Add(1)
				if r.URL.RequestURI() != tc.path {
					t.Errorf("目录查询 %s != %s", r.URL.RequestURI(), tc.path)
				}
				fmt.Fprint(w, `<div class="list-col"><a href="/album/0012" title="作品"></a><div class="tags"><a>来源</a></div><span data-type="author"><a>作者</a></span></div>`)
			})
			for range 2 {
				cards, err := c.Browse(t.Context(), tc.kind, tc.text, tc.period, 1)
				if err != nil || len(cards) != 1 || cards[0].URL != albums+"12" || cards[0].Genres != "来源" || cards[0].Cover != origin+"/v1/media/nc-12.jpg" {
					t.Fatal(cards, err)
				}
			}
			if calls.Load() != 1 {
				t.Fatal("完整查询未复用", calls.Load())
			}
		})
	}
}

func TestNativeCatalogList(t *testing.T) {
	var calls atomic.Int32
	c := fixtureNative(t, true, func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		fmt.Fprintf(w, `<div class="list-col"><a href="/album/12" title="%s"></a></div>`, r.URL.Query().Get("o"))
	})
	popular, err := c.GetPopular(t.Context(), 2)
	if err != nil || len(popular) != 1 || popular[0].Title != "mv" {
		t.Fatal(popular, err)
	}
	latest, err := c.GetLatest(t.Context(), 2)
	if err != nil || len(latest) != 1 || latest[0].Title != "mr" || calls.Load() != 2 {
		t.Fatal("热门、最新不能串用同一页缓存", latest, err)
	}
}

func TestNativeCatalogEmptyAndError(t *testing.T) {
	var calls atomic.Int32
	c := fixtureNative(t, false, func(w http.ResponseWriter, _ *http.Request) {
		if calls.Add(1) == 1 {
			fmt.Fprint(w, `<div class="alert-danger">错误</div>`)
		} else {
			fmt.Fprint(w, `<div class="search-pagination-total">共 0 部</div>`)
		}
	})
	if _, err := c.Browse(t.Context(), "category", "../other", "", 1); err != ErrInvalid || calls.Load() != 0 {
		t.Fatal("非法分类不能产生请求", err)
	}
	if _, err := c.Search(t.Context(), "书"); err != ErrUnavailable {
		t.Fatal("错误页不是空页", err)
	}
	if got, err := c.Search(t.Context(), "书"); err != nil || got == nil || len(got) != 0 || calls.Load() != 2 {
		t.Fatal("错误不能入缓存，合法空页应返回空数组", got, err)
	}
}

func TestNativeCatalogAlbum(t *testing.T) {
	c := fixtureNative(t, true, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/ajax/album_pagination" {
			fmt.Fprint(w, `{"code":""}`)
			return
		}
		fmt.Fprint(w, sampleAlbum+`<span data-type="actor"><a>角色</a></span><span data-type="works"><a>原作</a></span><span class="label-category">分类</span>`)
	})
	got, err := c.Album(t.Context(), "12")
	if err != nil || got.CommentsUnavailable || got.Comments == nil || !slices.Equal(got.Authors, []string{"作者"}) || !slices.Equal(got.Characters, []string{"角色"}) || !slices.Equal(got.Originals, []string{"原作"}) || !slices.Equal(got.Tags, []string{"标签"}) || !slices.Equal(got.Categories, []string{"分类"}) {
		t.Fatal(got, err)
	}
}

func TestNativeCatalogIdentityAndChapters(t *testing.T) {
	c := fixtureNative(t, true, func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprint(w, `<span class="number">JM12</span><h1 id="book-name">仅有详情</h1>`)
	})
	if _, err := c.GetMangaInfo(t.Context(), albums+"13"); err != ErrUnavailable {
		t.Fatal("不应接受编号不符的详情", err)
	}
	if _, err := c.GetChapters(t.Context(), albums+"12", "12"); err != ErrUnavailable {
		t.Fatal("不能把无目录当作单话", err)
	}
}

func TestNativeCatalogRestricted(t *testing.T) {
	c := fixtureNative(t, true, func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/album/12/":
			fmt.Fprint(w, sampleAlbum+`<div data-price="5"></div>`)
		case "/albums":
			fmt.Fprint(w, `<div class="list-col" data-locked="1"><a href="/album/12" title="作品"></a></div>`)
		default:
			t.Error("不应读取受限图片", r.URL.Path)
		}
	})
	if items, err := c.GetLatest(t.Context(), 1); err != nil || len(items) != 1 || items[0].Cover != "" {
		t.Fatal(items, err)
	}
	if a, err := c.GetMangaInfo(t.Context(), albums+"12"); err != nil || !a.MediaDisabled || a.Cover != "" {
		t.Fatal(a, err)
	}
	if _, err := c.GetChapterImages(t.Context(), albums+"12/chapter/91"); err != ErrUnsupported {
		t.Fatal(err)
	}
}
