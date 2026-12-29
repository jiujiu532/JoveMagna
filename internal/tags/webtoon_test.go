package tags

import (
	"context"
	"fmt"
	"io"
	"net/http"
	"slices"
	"strings"
	"testing"
	"time"
)

const (
	echoURL = "https://www.webtoons.com/en/romance/echo/list?title_no=123"
	nextURL = "https://www.webtoons.com/en/fantasy/second/list?title_no=456"
)

type roundTrip func(*http.Request) *http.Response

func (fn roundTrip) RoundTrip(req *http.Request) (*http.Response, error) { return fn(req), nil }

func html(status int, body string) *http.Response {
	return &http.Response{StatusCode: status, Header: http.Header{"Content-Type": {"text/html; charset=UTF-8"}},
		Body: io.NopCloser(strings.NewReader(body)), ContentLength: -1}
}

func fixture(url, title, genres string) *http.Response {
	return html(200, fmt.Sprintf(`<head><link rel="canonical" href="%s"></head>
		<div class="detail_header"><div class="info"><h1 class="subj">%s</h1>
		<h2 class="genre g_drama">%s</h2></div></div><div class="genre">推荐噪音</div>`, url, title, genres))
}

func openTest(t *testing.T, dir string, transport http.RoundTripper) *Store {
	t.Helper()
	s, err := OpenWithTransport(dir, transport)
	if err != nil {
		t.Fatal(err)
	}
	return s
}

func TestOfficialURLAllowlistBeforeTransport(t *testing.T) {
	s := openTest(t, t.TempDir(), roundTrip(func(*http.Request) *http.Response {
		t.Fatal("非公开作品页不应发送请求")
		return nil
	}))
	for _, raw := range []string{
		"", "http" + echoURL[5:], " " + echoURL, echoURL + "#", echoURL + "&x=1", echoURL + "&title_no=2",
		strings.Replace(echoURL, "123", "0", 1), strings.Replace(echoURL, "123", "abc", 1),
		strings.Replace(echoURL, "echo", "..", 1), strings.Replace(echoURL, "echo", "a%2fb", 1),
		strings.Replace(echoURL, "list?", "viewer?", 1), strings.Replace(echoURL, "en/", "api/", 1),
		strings.Replace(echoURL, "www.", "test@www.", 1), strings.Replace(echoURL, ".com", ".com:443", 1),
		strings.Replace(echoURL, ".com", ".com.invalid", 1), strings.Replace(echoURL, ".com", ".com@other.invalid", 1),
	} {
		if _, err := s.fetch(t.Context(), raw); err != ErrURL {
			t.Errorf("应拒绝 %q: %v", raw, err)
		}
	}
}

func TestOnlyPublicHTMLAndNoRedirect(t *testing.T) {
	redirect := html(302, "")
	redirect.Header.Set("Location", nextURL)
	otherType := fixture(echoURL, "Echo", "Romance")
	otherType.Header.Set("Content-Type", "application/json")
	for _, tc := range []struct {
		response *http.Response
		want     error
	}{
		{redirect, ErrUnavailable}, {otherType, ErrUnavailable}, {html(401, ""), ErrUnavailable},
		{html(404, ""), ErrMissing}, {html(410, ""), ErrMissing}, {html(503, ""), ErrUnavailable},
		{html(200, "<title>Not a series</title><h1>Echo</h1>"), ErrUnavailable},
		{html(200, `<meta property="og:title" content="随意网页">`), ErrUnavailable},
		{html(200, strings.Repeat("x", pageLimit+1)), ErrUnavailable},
		{fixture(nextURL, "Echo", "Romance"), ErrUnavailable}, {fixture(echoURL, " ", ""), ErrUnavailable},
		{fixture(echoURL, "Echo", strings.Repeat("x", 101)), ErrUnavailable},
	} {
		calls := 0
		s := openTest(t, t.TempDir(), roundTrip(func(*http.Request) *http.Response {
			calls++
			return tc.response
		}))
		if _, err := s.fetch(t.Context(), echoURL); err != tc.want || calls != 1 {
			t.Fatalf("status=%d: err=%v calls=%d", tc.response.StatusCode, err, calls)
		}
	}
}

func TestMetadataOnlyAndEmptyAreDistinct(t *testing.T) {
	for _, tc := range []struct {
		extra, state string
		want         []string
	}{
		{"", "missing", nil}, {`<meta property="book:tag" content="">`, "empty", nil},
		{`<meta property="book:tag" content="Sci-Fi"><meta property="og:genre" content="Sci-Fi">`, "available", []string{"Sci-Fi"}},
	} {
		body := `<head><meta property="og:url" content="` + echoURL + `"><meta property="og:title" content="Echo &amp; Light">` + tc.extra + `</head>`
		got, err := parsePage(echoURL, []byte(body))
		if err != nil || got.Title != "Echo & Light" || !slices.Equal(got.Raw, tc.want) || (&record{Official: got}).panel(Work{}, true).OfficialTags != tc.state {
			t.Fatalf("官网元数据状态 %s: %+v, %v", tc.state, got, err)
		}
	}
}

func TestSlowPreviewDoesNotBlockOrOverwriteDecision(t *testing.T) {
	started, release := make(chan struct{}), make(chan struct{})
	s := openTest(t, t.TempDir(), roundTrip(func(r *http.Request) *http.Response {
		close(started)
		select {
		case <-release:
		case <-r.Context().Done():
			return html(503, "")
		}
		return fixture(echoURL, "Echo", "Romance")
	}))
	w := Work{ID: "sample", Genres: "Action"}
	done := make(chan error, 1)
	go func(ctx context.Context) {
		_, err := s.Apply(ctx, w, Change{Action: "preview", OfficialURL: echoURL})
		done <- err
	}(t.Context())
	select {
	case <-started:
	case <-time.After(2 * time.Second):
		t.Fatal("预览没有开始")
	}
	_, err := s.Apply(t.Context(), w, Change{Action: "correct", Raw: "Action", Label: "冒险"})
	got := s.Labels(w.ID, w.Genres)
	close(release)
	if err != nil || <-done != ErrChanged || !slices.Equal(got, []string{"冒险"}) || s.Panel(w).Status != "unmatched" {
		t.Fatal("过期的预览不应覆盖已完成的本地纠错")
	}
}
