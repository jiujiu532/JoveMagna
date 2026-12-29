package jmgo

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
	"testing"
)

type failedBody struct{ err error }

func (b failedBody) Read([]byte) (int, error) { return 0, b.err }

func TestClientTransportErrors(t *testing.T) {
	for _, reason := range []error{context.Canceled, context.DeadlineExceeded, ErrUnavailable} {
		for _, body := range []bool{false, true} {
			c, err := NewClient(Options{Media: true, Transport: accountTransport(func(*http.Request) (*http.Response, error) {
				wrapped := fmt.Errorf("fixture-private: %w", reason)
				if !body {
					return nil, wrapped
				}
				return &http.Response{StatusCode: 200, ContentLength: -1, Body: io.NopCloser(failedBody{wrapped})}, nil
			})})
			if err != nil {
				t.Fatal(err)
			}
			_, search := c.Search(t.Context(), "fixture-private", 1)
			_, cover := c.Cover(t.Context(), "12")
			_, comments := c.Comments(t.Context(), "12")
			for _, got := range []error{search, cover, comments} {
				if !errors.Is(got, reason) || strings.Contains(got.Error(), "fixture-private") || strings.Contains(got.Error(), "https://") {
					t.Fatalf("错误未脱敏或原因丢失: %v, 期望 %v", got, reason)
				}
			}
		}
	}
}

func TestClientCancelBeforeHeaders(t *testing.T) {
	for _, op := range []string{"cover", "comments"} {
		ctx, cancel := context.WithCancel(t.Context())
		c, err := NewClient(Options{Media: true, Transport: accountTransport(func(r *http.Request) (*http.Response, error) {
			if r.Body != nil {
				r.Body.Close()
			}
			cancel()
			return &http.Response{StatusCode: http.StatusBadGateway, ContentLength: htmlLimit + 1, Body: http.NoBody}, nil
		})})
		if err != nil {
			cancel()
			t.Fatal(err)
		}
		if op == "cover" {
			_, err = c.Cover(ctx, "12")
		} else {
			_, err = c.Comments(ctx, "12")
		}
		cancel()
		if !errors.Is(err, context.Canceled) {
			t.Errorf("%s 的异常响应掩盖了取消：%v", op, err)
		}
	}
}

func TestClientOptions(t *testing.T) {
	if _, err := NewClient(Options{AllowWrite: []string{"favorite", "other"}}); err != ErrInvalid {
		t.Fatal("未知白名单未拒绝", err)
	}
	writes := []string{"favorite"}
	c, err := NewClient(Options{AllowWrite: writes})
	if err != nil {
		t.Fatal(err)
	}
	defer c.CloseIdleConnections()
	writes[0] = "reply"
	if !c.Allows("favorite") || c.Allows("reply") || c.Allows("unfavorite") {
		t.Fatal("白名单受外部切片修改影响")
	}
	if _, err := c.Cover(t.Context(), "1"); err != ErrUnsupported {
		t.Fatal("启用写操作不应自动启用媒体", err)
	}
	for _, zero := range []*Client{nil, {}} {
		zero.CloseIdleConnections()
		if _, err := zero.Search(t.Context(), "作品", 0); err != ErrInvalid {
			t.Fatal(err)
		}
		if _, err := zero.Album(t.Context(), "12"); err != ErrInvalid {
			t.Fatal(err)
		}
	}
}
