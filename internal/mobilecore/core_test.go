package mobilecore

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"image"
	"image/color"
	"image/png"
	"io"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"jovecomic/internal/sources"
)

type stubSource struct {
	name     string
	baseURL  string
	fail     bool
	cards    []sources.MangaCard
	detail   sources.MangaInfo
	chapters []sources.Chapter
	pageURLs map[string][]string
}

func (s *stubSource) Name() string                           { return s.name }
func (s *stubSource) BaseURL() string                        { return s.baseURL }
func (s *stubSource) Icon() string                           { return "T" }
func (s *stubSource) ProbePath() string                      { return "/" }
func (s *stubSource) SupportsRemoteFavorites() bool          { return false }
func (s *stubSource) NormalizeCover(rawURL string) string    { return rawURL }
func (s *stubSource) AlternateCoverURL(rawURL string) string { return "" }
func (s *stubSource) GetRemoteFavorites(context.Context) sources.RemoteFavoritesResult {
	return sources.RemoteFavoritesResult{Supported: false}
}

func (s *stubSource) Search(context.Context, string) ([]sources.MangaCard, error) {
	if s.fail {
		return nil, errors.New("upstream timeout")
	}
	return s.cards, nil
}
func (s *stubSource) GetPopular(context.Context, int) ([]sources.MangaCard, error) {
	if s.fail {
		return nil, errors.New("upstream down")
	}
	return s.cards, nil
}
func (s *stubSource) GetLatest(context.Context, int) ([]sources.MangaCard, error) {
	return s.GetPopular(context.Background(), 1)
}
func (s *stubSource) GetMangaInfo(context.Context, string) (sources.MangaInfo, error) {
	if s.fail {
		return sources.MangaInfo{}, errors.New("detail failed")
	}
	return s.detail, nil
}
func (s *stubSource) GetChapters(context.Context, string, string) ([]sources.Chapter, error) {
	if s.fail {
		return nil, errors.New("chapters failed")
	}
	return s.chapters, nil
}
func (s *stubSource) GetChapterImages(_ context.Context, chapterURL string) ([]string, error) {
	if s.fail {
		return nil, errors.New("images failed")
	}
	return s.pageURLs[chapterURL], nil
}

func makeSamplePNG(t *testing.T, w, h int) []byte {
	t.Helper()
	img := image.NewRGBA(image.Rect(0, 0, w, h))
	for y := 0; y < h; y++ {
		for x := 0; x < w; x++ {
			img.Set(x, y, color.RGBA{R: 24, G: 60, B: 92, A: 255})
		}
	}
	var buf bytes.Buffer
	if err := png.Encode(&buf, img); err != nil {
		t.Fatalf("encode png: %v", err)
	}
	return buf.Bytes()
}

func TestMobileCoreEndToEndOfflineAndAuth(t *testing.T) {
	pngBytes := makeSamplePNG(t, 120, 340)
	var imageHits int
	imgSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		imageHits++
		w.Header().Set("Content-Type", "image/png")
		_, _ = w.Write(pngBytes)
	}))
	defer imgSrv.Close()

	healthy := &stubSource{
		name:    "HealthySrc",
		baseURL: imgSrv.URL,
		cards: []sources.MangaCard{
			{Title: "夜航线", URL: imgSrv.URL + "/manga/night", Cover: imgSrv.URL + "/cover.png", Genres: "悬疑, 短篇", Source: "HealthySrc"},
		},
		detail: sources.MangaInfo{
			Title:       "夜航线",
			URL:         imgSrv.URL + "/manga/night",
			Cover:       imgSrv.URL + "/cover.png",
			Description: "测试作品简介",
			Genres:      "悬疑, 短篇",
			Source:      "HealthySrc",
		},
		chapters: []sources.Chapter{
			{Title: "第 1 话", URL: imgSrv.URL + "/ch/1"},
			{Title: "第 2 话", URL: imgSrv.URL + "/ch/2"},
		},
		pageURLs: map[string][]string{
			imgSrv.URL + "/ch/1": {imgSrv.URL + "/p1.png", imgSrv.URL + "/p2.png"},
			imgSrv.URL + "/ch/2": {imgSrv.URL + "/p3.png"},
		},
	}
	broken := &stubSource{name: "BrokenSrc", baseURL: imgSrv.URL, fail: true}

	dataDir := t.TempDir()
	srv, err := StartServer(ServiceOptions{
		DataDir:        dataDir,
		GeneralSources: []sources.Source{healthy, broken},
	})
	if err != nil {
		t.Fatalf("StartServer: %v", err)
	}
	defer srv.Stop()

	// 禁用真实外网 JM 源，保持本单测 100% 离线可控。
	_, _ = srv.Service().SetSourceEnabled(JMSourceID, false)

	base := "http://" + srv.Addr()
	doReq := func(method, path string, body any, withToken bool) *http.Response {
		t.Helper()
		var reader io.Reader
		if body != nil {
			b, _ := json.Marshal(body)
			reader = bytes.NewReader(b)
		}
		req, err := http.NewRequest(method, base+path, reader)
		if err != nil {
			t.Fatalf("new request: %v", err)
		}
		if withToken {
			req.Header.Set("X-Jove-Token", srv.Token())
		}
		res, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatalf("do request %s: %v", path, err)
		}
		return res
	}

	// 1. 无令牌请求必须 401 拒绝。
	unauth := doReq(http.MethodGet, "/v1/health", nil, false)
	_ = unauth.Body.Close()
	if unauth.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 without token, got %d", unauth.StatusCode)
	}

	// 2. 多源搜索分别报告每源状态：HealthySrc 成功，BrokenSrc 失败但不阻断结果。
	res := doReq(http.MethodGet, "/v1/search?q=night&source=all", nil, true)
	var searchResp SearchResponse
	if err := json.NewDecoder(res.Body).Decode(&searchResp); err != nil {
		t.Fatalf("decode search: %v", err)
	}
	_ = res.Body.Close()
	if len(searchResp.Items) != 1 || len(searchResp.SourceResults) != 2 {
		t.Fatalf("unexpected search response: %+v", searchResp)
	}
	if !searchResp.SourceResults[0].OK || searchResp.SourceResults[1].OK {
		t.Fatalf("expected per-source ok/error isolation: %+v", searchResp.SourceResults)
	}

	// 3. 详情拉取并收藏到本地书架 + 保存精确图内进度。
	mangaURL := imgSrv.URL + "/manga/night"
	detail, err := srv.Service().GetDetail(context.Background(), "HealthySrc", mangaURL)
	if err != nil {
		t.Fatalf("GetDetail: %v", err)
	}
	if len(detail.Chapters) != 2 || detail.Chapters[0].Title != "第 1 话" {
		t.Fatalf("expected chapters ordered ascending: %+v", detail.Chapters)
	}
	if err := srv.Service().Store().UpsertShelf(ShelfEntry{
		SourceID: "HealthySrc",
		BookID:   mangaURL,
		Title:    detail.Title,
		CoverURL: detail.CoverURL,
		Category: "追更",
	}); err != nil {
		t.Fatalf("UpsertShelf: %v", err)
	}
	if err := srv.Service().Store().SaveProgress(ReadingAnchor{
		SourceID:       "HealthySrc",
		BookID:         mangaURL,
		ChapterID:      detail.Chapters[0].ID,
		ChapterTitle:   detail.Chapters[0].Title,
		ImageID:        "p002",
		ImageIndex:     1,
		TotalInChapter: 2,
		RelativeOffset: 0.62,
		ViewportAnchor: 0.5,
		ReadingMode:    "webtoon",
		Direction:      "vertical",
	}, detail.Title, detail.CoverURL, ""); err != nil {
		t.Fatalf("SaveProgress: %v", err)
	}

	// 4. 下载第 1 话到离线目录并等待完成。
	srv.Service().Downloader().Enqueue(EnqueueDownloadRequest{
		SourceID:  "HealthySrc",
		BookID:    mangaURL,
		BookTitle: detail.Title,
		CoverURL:  detail.CoverURL,
		Chapters:  []ChapterSummary{detail.Chapters[0]},
	})
	deadline := time.Now().Add(5 * time.Second)
	for {
		ov := srv.Service().Downloader().Overview(0)
		if len(ov.Tasks) == 1 && ov.Tasks[0].Status == "completed" {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("download did not complete: %+v", ov.Tasks)
		}
		time.Sleep(30 * time.Millisecond)
	}

	// 5. 模拟彻底断网/源站失效：仍能通过离线元数据打开详情，并零网络读取已下载章节及真实宽高。
	healthy.fail = true
	hitsBeforeOffline := imageHits

	offlineDetail, err := srv.Service().GetDetail(context.Background(), "HealthySrc", mangaURL)
	if err != nil || !offlineDetail.FromOffline || !offlineDetail.Chapters[0].Downloaded {
		t.Fatalf("expected offline detail fallback: err=%v detail=%+v", err, offlineDetail)
	}

	manifest, err := srv.Service().GetChapterManifest(context.Background(), "HealthySrc", mangaURL, detail.Chapters[0].ID, detail.Chapters[0].Title)
	if err != nil || !manifest.Offline || len(manifest.Pages) != 2 {
		t.Fatalf("expected offline manifest with 2 pages: err=%v manifest=%+v", err, manifest)
	}
	if manifest.Pages[0].Width != 120 || manifest.Pages[0].Height != 340 {
		t.Fatalf("expected measured 120x340 offline dimensions, got %dx%d", manifest.Pages[0].Width, manifest.Pages[0].Height)
	}
	imgData, _, err := srv.Service().FetchImageByToken(context.Background(), manifest.Pages[0].ImageToken)
	if err != nil || !bytes.Equal(imgData, pngBytes) {
		t.Fatalf("offline image read mismatch: err=%v len=%d", err, len(imgData))
	}
	if imageHits != hitsBeforeOffline {
		t.Fatalf("expected zero network hits during offline read, got +%d", imageHits-hitsBeforeOffline)
	}

	// 6. 冷重启 LocalStore 验证书架、锚点与历史均已原子持久化。
	reopened, err := NewLocalStore(dataDir)
	if err != nil {
		t.Fatalf("reopen store: %v", err)
	}
	anchor, ok := reopened.GetAnchor(BookKey("HealthySrc", mangaURL))
	if !ok || anchor.RelativeOffset != 0.62 || anchor.ImageID != "p002" {
		t.Fatalf("reopened anchor mismatch: ok=%v anchor=%+v", ok, anchor)
	}
	if len(reopened.ListShelf()) != 1 || len(reopened.ListHistory()) != 1 {
		t.Fatalf("expected persisted shelf and history")
	}
}
