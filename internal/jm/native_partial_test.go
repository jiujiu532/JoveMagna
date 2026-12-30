package jm

import (
	"fmt"
	"net/http"
	"sync/atomic"
	"testing"

	"jovecomic/internal/sources"
)

func TestNativeMalformedCardNotCached(t *testing.T) {
	var lists atomic.Int32
	c := fixtureNative(t, true, func(w http.ResponseWriter, r *http.Request) {
		id := "2"
		if lists.Add(1) == 1 {
			id = "2x"
		}
		fmt.Fprintf(w, `<div class="list-col"><a href="/album/1/" title="正常"></a></div><div class="list-col"><a href="/album/%s/" title="另一部"></a></div>`, id)
	})
	if items, err := c.GetLatest(t.Context(), 1); err != sources.ErrPartialListing || len(items) != 1 {
		t.Fatal("编号损坏时不能当作完整列表", items, err)
	}
	if items, err := c.GetLatest(t.Context(), 1); err != nil || len(items) != 2 || lists.Load() != 2 {
		t.Fatal("残缺列表污染缓存", items, err)
	}
}

func TestNativeMixedMissingTitlesNotCached(t *testing.T) {
	var lists atomic.Int32
	c := fixtureNative(t, true, func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/albums":
			lists.Add(1)
			fmt.Fprint(w, `<div class="list-col"><a href="/album/1/" title="已有作品"></a></div><div class="list-col"><a href="/album/12/"></a></div>`)
		case "/album/12/":
			if lists.Load() == 1 {
				w.WriteHeader(502)
			} else {
				fmt.Fprint(w, sampleAlbum)
			}
		default:
			t.Error("意外请求")
		}
	})
	cards, err := c.GetPopular(t.Context(), 1)
	if len(cards) != 1 || err != sources.ErrPartialListing {
		t.Fatal(cards, err)
	}
	cards, err = c.GetPopular(t.Context(), 1)
	if err != nil || len(cards) != 2 || cards[1].Title != "书 & 画" || lists.Load() != 2 {
		t.Fatal("补全失败的列表被缓存", cards, err)
	}
}
