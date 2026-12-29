package mobilecore

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"slices"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
)

// 通过实际回环服务验证启动 -> 续读 -> 清单 -> 原图，不借用应用数据或真实来源。
func TestLocalBootstrapAndResume(t *testing.T) {
	src := &baselineSource{stubSource: &stubSource{name: "fixture", fail: true}}
	opts, anchor, image := baselineLibrary(t, 51, src)
	srv, err := StartServer(opts)
	baselineCheck(t, err)
	defer srv.Stop()
	request := func(method, path, body string, status int) []byte {
		t.Helper()
		req, err := http.NewRequestWithContext(t.Context(), method, "http://"+srv.Addr()+"/v1/"+path, strings.NewReader(body))
		baselineCheck(t, err)
		if status != http.StatusUnauthorized {
			req.Header.Set("X-Jove-Token", srv.Token())
		}
		res, err := http.DefaultClient.Do(req)
		baselineCheck(t, err)
		defer res.Body.Close()
		data, err := io.ReadAll(res.Body)
		baselineCheck(t, err)
		if res.StatusCode != status {
			t.Fatalf("%s %s: got %d want %d", method, path, res.StatusCode, status)
		}
		return data
	}
	request("GET", "bootstrap", "", 401)
	request("POST", "bootstrap", "", 405)
	var boot bootstrapData
	raw := request("GET", "bootstrap", "", 200)
	baselineCheck(t, json.Unmarshal(raw, &boot))
	if len(boot.ShelfPreview) != 48 || len(boot.Recent) != 1 || boot.Recent[0].Anchor.RelativeOffset != .62 ||
		len(boot.Sources) != 2 || boot.Sources[0].Enabled || boot.TaskCounts.Epoch == "" ||
		boot.CoreVersion != "2.0" || !slices.Contains(boot.Capabilities, "readerProV1") || !slices.Contains(boot.Capabilities, "discoverFavV1") || !slices.Contains(boot.Capabilities, "smartShelfV1") ||
		bytes.Contains(raw, []byte(`"chapters"`)) || bytes.Contains(raw, []byte(`"imageToken"`)) {
		t.Fatal("启动投影未按约定裁剪或恢复")
	}
	var state DownloadSummary
	request("GET", "downloads/summary?after=x", "", 400)
	baselineCheck(t, json.Unmarshal(request("GET", "downloads/summary?epoch=previous&after=0", "", 200), &state))
	if state.Cursor != boot.TaskCounts.Cursor || state.Epoch != boot.TaskCounts.Epoch || srv.svc.downloader.offlineIndex != nil {
		t.Fatal("启动与重连的下载游标不一致，或轻量路径触发了离线统计")
	}
	request("GET", "reader/offline", "", 400)
	if !bytes.Contains(request("GET", "reader/offline?source=fixture&id=b1", "", 200), []byte("OFFLINE_MISSING")) {
		t.Fatal("缺失未明确报告")
	}
	var result struct {
		Detail MangaDetail `json:"detail"`
	}
	baselineCheck(t, json.Unmarshal(request("GET", "reader/offline?source=fixture&id=b0", "", 200), &result))
	d := result.Detail
	if !d.FromOffline || d.Anchor == nil || d.Anchor.ChapterID != anchor.ChapterID || d.Anchor.RelativeOffset != .62 {
		t.Fatal("离线位置未命中")
	}
	var manifest ChapterManifest
	baselineCheck(t, json.Unmarshal(request("GET", "chapter/manifest?source=fixture&book=b0&chapter="+url.QueryEscape(d.Anchor.ChapterID), "", 200), &manifest))
	if !manifest.Offline || len(manifest.Pages) == 0 || !bytes.Equal(image, request("GET", "image?token="+manifest.Pages[0].ImageToken, "", 200)) || src.detailCalls.Load() != 0 {
		t.Fatal("首图或上游请求数不符")
	}
	var upstreamCalls atomic.Int32
	cover := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		upstreamCalls.Add(1)
		_, _ = w.Write(image)
	}))
	defer cover.Close()
	path := "cover?source=fixture&id=b0&localOnly=1&url=" + url.QueryEscape(cover.URL)
	request("GET", path, "", 404)
	srv.svc.writeMemCache(coverCacheKey("fixture", "b0", cover.URL), image, "image/png")
	if !bytes.Equal(image, request("GET", path, "", 200)) || upstreamCalls.Load() != 0 {
		t.Fatal("书架封面未保持纯本机读取")
	}
	patch := `{"baseRevision":` + strconv.Itoa(boot.Settings.Revision) + `,"changes":{"themeMode":"amoled"}}`
	request("PATCH", "settings", patch, 200)
	request("PATCH", "settings", patch, 409)
	var updated AppSettings
	baselineCheck(t, json.Unmarshal(request("GET", "settings", "", 200), &updated))
	if updated.ThemeMode != "amoled" || !updated.DisabledSources[JMSourceID] || updated.Revision != boot.Settings.Revision+1 {
		t.Fatal("跨接口设置或来源被覆盖")
	}
}

func BenchmarkLocalBootstrap(b *testing.B) {
	s, _, _, _ := offlineReadFixture(b, 1000)
	for b.Loop() {
		data, err := json.Marshal(s.bootstrap())
		baselineCheck(b, err)
		b.ReportMetric(float64(len(data)), "json-bytes/op")
	}
}
