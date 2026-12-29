package mobilecore

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"net/url"
	"slices"
	"testing"
	"time"

	"jovecomic/internal/sources"
)

// 与 browseGET 共用真实回环服务；401 用例不带启动令牌。
func readerHTTPPost(t *testing.T, srv *Server, path string, body any, status int, out any) {
	t.Helper()
	raw, err := json.Marshal(body)
	baselineCheck(t, err)
	req, err := http.NewRequestWithContext(t.Context(), http.MethodPost, "http://"+srv.Addr()+"/v1/"+path, bytes.NewReader(raw))
	baselineCheck(t, err)
	req.Header.Set("Content-Type", "application/json")
	if status != http.StatusUnauthorized {
		req.Header.Set("X-Jove-Token", srv.Token())
	}
	res, err := (&http.Client{Timeout: 5 * time.Second}).Do(req)
	baselineCheck(t, err)
	defer res.Body.Close()
	data, err := io.ReadAll(res.Body)
	baselineCheck(t, err)
	if res.StatusCode != status {
		t.Fatalf("%s：HTTP %d，期望 %d：%s", path, res.StatusCode, status, data)
	}
	if out != nil {
		baselineCheck(t, json.Unmarshal(data, out))
		return
	}
	var result struct {
		OK    bool   `json:"ok"`
		Code  string `json:"code"`
		Error string `json:"error"`
	}
	baselineCheck(t, json.Unmarshal(data, &result))
	if status == 200 {
		if !result.OK {
			t.Fatalf("%s：缺少成功回执：%s", path, data)
		}
		return
	}
	wantCode := map[int]string{400: "INVALID_TARGET", 409: "REVISION_CONFLICT"}
	if result.OK || result.Error == "" || result.Code != wantCode[status] {
		t.Fatalf("%s：错误回执异常：%s", path, data)
	}
}

func TestReaderHTTPGuards(t *testing.T) {
	srv := browseServer(t, nil)
	for _, path := range []string{"reader/open", "reader/window", "reader/commit", "reader/close"} {
		readerHTTPPost(t, srv, path, struct{}{}, 401, nil)
		browseGET(t, srv, path, 405)
		readerHTTPPost(t, srv, path, struct{}{}, 400, nil)
	}
	readerHTTPPost(t, srv, "reader/close", map[string]any{"readerId": "unknown", "seq": 1}, 400, nil)
}

func TestReaderHTTPOfflineFlow(t *testing.T) {
	src := &offlineReadSource{baselineSource: &baselineSource{stubSource: &stubSource{
		name: "fixture", detail: sources.MangaInfo{Title: "回环样书", URL: "book"},
		chapters: []sources.Chapter{{Title: "第1话", URL: "c1"}, {Title: "第2话", URL: "c2"}, {Title: "第3话", URL: "c3"}},
	}}}
	srv := browseServer(t, nil, src)
	d := fixtureDetail(t, srv.svc, true)
	readerTestCopy(t, srv.svc, d, 0)
	readerTestCopy(t, srv.svc, d, 1)
	before := src.calls()

	var boot bootstrapData
	baselineCheck(t, json.NewDecoder(browseGET(t, srv, "bootstrap", 200).Body).Decode(&boot))
	if !slices.Contains(boot.Capabilities, "readerWindow") || !slices.Contains(boot.Capabilities, "libraryV2") {
		t.Fatal("未同时声明阅读窗口和书库读标能力")
	}
	var first, second, boundary readerResult
	readerHTTPPost(t, srv, "reader/open", readerTestOpen(d, 0, 1), 200, &first)
	if first.Status != "ok" || first.ReaderID == "" || !first.LocalOnly || first.AnchorStatus != "none" ||
		first.Manifest == nil || first.Manifest.ChapterKey != d.Chapters[0].ChapterKey || first.NextKey != d.Chapters[1].ChapterKey {
		t.Fatal("离线打开未返回当前清单和下一话身份")
	}
	window := readerTestWindow(first, 7, 1)
	readerHTTPPost(t, srv, "reader/window", window, 200, &second)
	if second.Status != "ok" || second.ReaderID != first.ReaderID || second.WindowSeq != 7 || !second.LocalOnly ||
		second.Manifest == nil || !second.Manifest.Offline || second.Manifest.ChapterKey != first.NextKey ||
		second.Manifest.Revision == "" || len(second.Manifest.Pages) != 1 || second.Manifest.Pages[0].ImageToken == "" {
		t.Fatal("窗口未返回同会话的下一话离线清单和图片句柄")
	}
	readerHTTPPost(t, srv, "reader/window", window, 409, nil)
	readerHTTPPost(t, srv, "reader/window", readerTestWindow(second, 8, 1), 200, &boundary)
	if boundary.Status != "offlineRequired" || boundary.Manifest != nil || !boundary.LocalOnly || boundary.WindowSeq != 8 || boundary.ReaderID != first.ReaderID {
		t.Fatal("未下载章应返回本次窗口的局部边界，不能越过或丢失会话")
	}

	image := "image?" + url.Values{"readerId": {second.ReaderID}, "token": {second.Manifest.Pages[0].ImageToken}}.Encode()
	browseGET(t, srv, image, 401)
	browseGET(t, srv, image+"&readerId=other", 400)
	browseGET(t, srv, image+"&token=other", 400)
	browseGET(t, srv, "image?readerId=other&token="+url.QueryEscape(second.Manifest.Pages[0].ImageToken), 409)
	commit := readerTestCommit(second, 0, 1)
	readerHTTPPost(t, srv, "reader/commit", commit, 409, nil)
	progress := catalogCommand(d, "autoProgress", d.Chapters[1])
	progress.OperationID, progress.ReaderID = "reading", second.ReaderID
	readerHTTPPost(t, srv, "library/batch", progress, 409, nil)
	res := browseGET(t, srv, image, 200)
	data, err := io.ReadAll(res.Body)
	baselineCheck(t, err)
	if res.Header.Get("Content-Type") != "image/png" || res.Header.Get("Cache-Control") != "no-store" || !bytes.Equal(data, makeSamplePNG(t, 3, 45)) {
		t.Fatal("会话原图字节、类型或缓存策略错误")
	}

	wrong := commit
	wrong.ManifestRevision = "other"
	readerHTTPPost(t, srv, "reader/commit", wrong, 409, nil)
	wrong = commit
	wrong.Anchor.ImageID = "other"
	readerHTTPPost(t, srv, "reader/commit", wrong, 409, nil)
	mark := catalogCommand(d, "autoRead", d.Chapters[1])
	mark.OperationID, mark.ReaderID = "wrong-reader", "other"
	readerHTTPPost(t, srv, "library/batch", mark, 409, nil)
	if snapshot := fixtureDetail(t, srv.svc, false); snapshot.Anchor != nil || len(srv.svc.store.ListHistory()) != 0 || snapshot.Chapters[1].ReadState != "unread" {
		t.Fatal("不匹配的清单或会话改写了位置、历史或读标")
	}

	var ack struct {
		ReaderID string `json:"readerId"`
		Seq      uint64 `json:"seq"`
	}
	readerHTTPPost(t, srv, "reader/commit", commit, 200, &ack)
	if ack.ReaderID != second.ReaderID || ack.Seq != commit.Seq {
		t.Fatal("提交回执未绑定会话和独立的位置序号")
	}
	readerHTTPPost(t, srv, "library/batch", progress, 200, nil)
	if fixtureDetail(t, srv.svc, false).Chapters[1].ReadState != "inProgress" {
		t.Fatal("提交位置后未能单独标为在读")
	}
	mark.OperationID, mark.ReaderID = "finish", second.ReaderID
	readerHTTPPost(t, srv, "library/batch", mark, 200, nil)
	for range 2 {
		readerHTTPPost(t, srv, "reader/close", map[string]string{"readerId": second.ReaderID}, 200, nil)
	}
	browseGET(t, srv, image, 409)
	commit.Seq++
	commit.Anchor.RelativeOffset = .25
	readerHTTPPost(t, srv, "reader/commit", commit, 409, nil)
	mark.OperationID = "late"
	readerHTTPPost(t, srv, "library/batch", mark, 409, nil)
	// 已升级 v2 锚点后，旧 /v1/progress 降级写入必须返回 409 REVISION_CONFLICT 而非 500。
	readerHTTPPost(t, srv, "progress", map[string]any{
		"anchor": ReadingAnchor{
			SchemaVersion:  1,
			BookKey:        d.BookKey,
			SourceID:       d.SourceID,
			BookID:         d.BookID,
			ChapterID:      d.Chapters[0].ID,
			EditionKey:     d.Chapters[0].EditionKey,
			ChapterKey:     d.Chapters[0].ChapterKey,
			ImageID:        "1",
			TotalInChapter: 1,
		},
		"title": d.Title,
	}, 409, nil)

	var page struct {
		Detail MangaDetail `json:"detail"`
	}
	baselineCheck(t, json.NewDecoder(browseGET(t, srv, "books/chapters?source=fixture&id=book", 200).Body).Decode(&page))
	a := page.Detail.Anchor
	if a == nil || a.SchemaVersion != 2 || a.ManifestRevision != second.Manifest.Revision || a.ChapterKey != first.NextKey || a.RelativeOffset != .62 ||
		len(page.Detail.Chapters) != 3 || page.Detail.Chapters[0].ReadState != "unread" || page.Detail.Chapters[1].ReadState != "read" {
		t.Fatal("关闭后本机目录未保留第二话的精确位置和独立读标")
	}
	if calls := src.calls() - before; calls != 0 {
		t.Fatalf("离线阅读额外调用了 %d 次来源", calls)
	}
}
