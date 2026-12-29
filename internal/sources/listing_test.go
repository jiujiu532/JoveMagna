package sources

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"jovecomic/internal/httpclient"
)

func TestListingKeepsFirstPageOnFallbackTimeout(t *testing.T) {
	host := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/" {
			fmt.Fprint(w, `<div class="c-tabs-item__content"><div class="post-title"><a href="/manga/a/">A</a></div></div>`)
		} else {
			<-r.Context().Done()
		}
	}))
	defer host.Close()
	ctx, cancel := context.WithTimeout(t.Context(), 400*time.Millisecond)
	defer cancel()
	src := NewMadaraSource(httpclient.NewEngine(4), host.URL, "local", "", false)
	cards, err := src.GetPopular(ctx, 1)
	if len(cards) != 1 || cards[0].Title != "A" || !errors.Is(err, ErrPartialListing) || ctx.Err() != nil {
		t.Fatalf("备用列表超时后未及时返回已有卡片: %d，%v", len(cards), err)
	}
}

func TestListingFailureIsNotAnEmptySuccess(t *testing.T) {
	host := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/manga-list" || r.URL.Path == "/action/search" {
			fmt.Fprint(w, "invalid document")
			return
		}
		w.WriteHeader(503)
	}))
	defer host.Close()
	engine := httpclient.NewEngine(4)
	src := NewMadaraSource(engine, host.URL, "local", "", false)
	if _, err := src.GetLatest(t.Context(), 1); err == nil {
		t.Fatal("所有来源请求失败不应当作成功")
	}
	net := NewManhwa18NetSource(engine)
	net.baseURL = host.URL
	if _, err := net.GetLatest(t.Context(), 2); err == nil {
		t.Fatal("缺少列表结构不应当作空结果")
	}
	if _, err := net.Search(t.Context(), "a"); err == nil {
		t.Fatal("无效搜索响应不应当作空结果")
	}
	if cards, err := net.listCards([]any{}); len(cards) != 0 || err != nil {
		t.Fatal("有效的空列表不应当作失败")
	}
}
