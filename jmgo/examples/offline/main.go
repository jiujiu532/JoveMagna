// 使用合成响应演示公开 API。只依赖 JMGo 和 Go 标准库，不连接外部服务。
package main

import (
	"context"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"

	"jmgo.invalid/jmgo"
)

type sampleTransport struct{}

func (sampleTransport) RoundTrip(r *http.Request) (*http.Response, error) {
	if r.Method != http.MethodGet || r.Header.Get("Cookie") != "" {
		return nil, fmt.Errorf("示例只允许匿名读取")
	}
	var html string
	switch r.URL.Path {
	case "/search/photos":
		html = `<div class="list-col"><a href="/album/12/" title="合成作品"></a></div>`
	case "/album/12/":
		html = `<span class="number">JM12</span><h1 id="book-name">合成作品</h1><div data-album="91">第1话 出发</div>`
	default:
		return nil, fmt.Errorf("没有对应的合成样本")
	}
	return &http.Response{StatusCode: http.StatusOK, Body: io.NopCloser(strings.NewReader(html)), ContentLength: int64(len(html))}, nil
}

func main() {
	c, err := jmgo.NewClient(jmgo.Options{Transport: sampleTransport{}})
	if err != nil {
		panic(err)
	}
	defer c.CloseIdleConnections()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	cards, err := c.Search(ctx, "合成作品", 1)
	if err != nil {
		panic(err)
	}
	for _, card := range cards {
		album, err := c.Album(ctx, card.ID)
		if err != nil {
			panic(err)
		}
		for _, ep := range album.Episodes {
			fmt.Printf("JM%s %s · 第%d话 %s (%s)\n", album.ID, album.Name, ep.Index, ep.Title, ep.PhotoID)
		}
	}
}
