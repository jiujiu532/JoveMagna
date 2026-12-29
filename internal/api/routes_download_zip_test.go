package api

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"hash/crc32"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"testing"
	"unicode"

	"jovecomic/internal/httpclient"
	"jovecomic/internal/sources"
	"jovecomic/internal/store"
)

func TestDownloadZipCompleteOrJSON(t *testing.T) {
	pages := baselineImages(t)
	for _, scenario := range []string{"normal", "missing", "unknown", "empty", "collision", "cancel"} {
		t.Run(scenario, func(t *testing.T) {
			src := baselineSource{newBaselineOrigin(t, scenario, pages), "fixture"}
			s := &Server{
				engine: httpclient.NewEngine(8), sources: []sources.Source{src},
				favs: store.NewFavoritesStore(t.TempDir()),
			}
			s.favs.Add("sample", src.base+"/a", "", src.id, "")
			chapters := src.chapters
			ctx := t.Context()
			want := http.StatusOK
			switch scenario {
			case "missing":
				want = http.StatusBadGateway
			case "unknown":
				chapters = []sources.Chapter{{Title: "1", URL: src.base + "/unknown?private=secret"}}
				want = http.StatusBadGateway
			case "collision":
				chapters = []sources.Chapter{{Title: "第1话 上", URL: "a"}, {Title: "第1话 下", URL: "b"}}
				want = http.StatusBadRequest
			case "empty":
				chapters = nil
				want = http.StatusBadRequest
			case "cancel":
				var cancel context.CancelFunc
				ctx, cancel = context.WithCancel(ctx)
				cancel()
				want = http.StatusRequestTimeout
			}
			payload, err := json.Marshal(map[string]any{"title": "sample", "source": src.id, "chapters": chapters})
			if err != nil {
				t.Fatal(err)
			}
			src.begin()
			r := httptest.NewRequestWithContext(ctx, http.MethodPost, "/api/download/zip", bytes.NewReader(payload))
			w := httptest.NewRecorder()
			s.businessRoutes().ServeHTTP(w, r)
			res := w.Result()
			defer res.Body.Close()
			if res.StatusCode != want || res.Header.Get("Cache-Control") != "private, no-store" {
				t.Fatalf("状态或私有缓存约定不符：HTTP %d，期望 %d", res.StatusCode, want)
			}
			if s.favs.GetAll("")[0].DownloadHistory != nil {
				t.Error("ZIP 请求不能推进服务端追更记录")
			}
			logs := s.favs.GetDownloadLog()
			if want == http.StatusOK {
				if res.Header.Get("Content-Type") != "application/zip" || res.Header.Get("Content-Length") != strconv.Itoa(w.Body.Len()) ||
					!strings.Contains(res.Header.Get("Content-Disposition"), "sample.zip") {
					t.Fatal("归档响应的类型、长度或附件名不符")
				}
				if res.Header.Get("X-Archive-CRC32") != fmt.Sprintf("%08x", crc32.ChecksumIEEE(w.Body.Bytes())) {
					t.Fatal("整包校验值不符")
				}
				baselineRun{baselineSource: src}.checkPages(t, "zip", baselineZipFiles(t, w.Body.Bytes()))
				if len(logs) != 1 || logs[0].Type != "zip" || logs[0].Count != len(chapters) || logs[0].FromChapter != "1" || logs[0].ToChapter != "3" {
					t.Fatal("完整归档未产生唯一、正确的 ZIP 请求历史")
				}
				return
			}
			if len(logs) != 0 || res.Header.Get("Content-Disposition") != "" || !strings.HasPrefix(res.Header.Get("Content-Type"), "application/json") {
				t.Fatal("失败响应不应携带附件、生成历史或返回非 JSON 内容")
			}
			var msg map[string]string
			if err := json.Unmarshal(w.Body.Bytes(), &msg); err != nil || len(msg) != 1 ||
				!strings.ContainsFunc(msg["error"], func(r rune) bool { return unicode.Is(unicode.Han, r) }) ||
				strings.Contains(msg["error"], src.base) || strings.Contains(msg["error"], "secret") {
				t.Fatal("失败响应不是安全的中文错误信息")
			}
			if scenario == "missing" && (src.snapshot().Errors != 1 || !strings.Contains(msg["error"], "第 2 章第 3 页")) {
				t.Fatal("永久缺页未明确定位，或额外重试了 404")
			}
		})
	}
}
