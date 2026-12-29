package mobilecore

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"image"
	"image/color"
	"image/png"
	"io"
	"maps"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strconv"
	"sync/atomic"
	"testing"

	"jovecomic/internal/sources"
)

func makeTestPNG(t *testing.T, w, h int, fill color.RGBA) []byte {
	t.Helper()
	img := image.NewRGBA(image.Rect(0, 0, w, h))
	for y := 0; y < h; y++ {
		for x := 0; x < w; x++ {
			img.SetRGBA(x, y, fill)
		}
	}
	var buf bytes.Buffer
	if err := png.Encode(&buf, img); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

func doLoopbackRaw(t *testing.T, srv *Server, method, path string, body []byte, contentType string, wantStatus int) []byte {
	t.Helper()
	var reader io.Reader
	if body != nil {
		reader = bytes.NewReader(body)
	}
	req, err := http.NewRequestWithContext(t.Context(), method, "http://"+srv.Addr()+path, reader)
	baselineCheck(t, err)
	req.Header.Set("X-Jove-Token", srv.Token())
	if contentType != "" {
		req.Header.Set("Content-Type", contentType)
	}
	res, err := http.DefaultClient.Do(req)
	baselineCheck(t, err)
	defer res.Body.Close()
	raw, err := io.ReadAll(res.Body)
	baselineCheck(t, err)
	if res.StatusCode != wantStatus {
		t.Fatalf("%s %s: got status %d, want %d; body=%s", method, path, res.StatusCode, wantStatus, string(raw))
	}
	return raw
}

func TestReaderProBootstrapAndAppSettings(t *testing.T) {
	// 1. 旧 settings.json 不含 4 个新字段时，加载自动补默认值且绝不改写磁盘原件。
	const legacySettings = `{"schemaVersion":1,"revision":2,"themeMode":"dark","disabledSources":{"JM":true},"shelfCategories":["默认","收藏"]}`
	root := t.TempDir()
	settingsPath := filepath.Join(root, "settings.json")
	baselineCheck(t, os.WriteFile(settingsPath, []byte(legacySettings), 0o600))

	srv, err := StartServer(ServiceOptions{
		DataDir:        root,
		GeneralSources: []sources.Source{},
	})
	baselineCheck(t, err)
	defer srv.Stop()

	var boot bootstrapData
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/bootstrap", nil, http.StatusOK, &boot)
	if boot.CoreVersion != currentCoreVersion || !slices.Contains(boot.Capabilities, "readerProV1") {
		t.Fatalf("启动协商版本或能力缺失: version=%q caps=%v", boot.CoreVersion, boot.Capabilities)
	}
	if boot.Settings.KeepScreenOn == nil || !*boot.Settings.KeepScreenOn ||
		boot.Settings.VolumeKeyPaging ||
		boot.Settings.AutoDetectLayout == nil || !*boot.Settings.AutoDetectLayout ||
		boot.Settings.AutoReadSkipBadSec != 0 {
		t.Fatalf("旧档加载后的新阅读设置默认值错误: %+v", boot.Settings)
	}
	diskAfterLoad, err := os.ReadFile(settingsPath)
	baselineCheck(t, err)
	if string(diskAfterLoad) != legacySettings {
		t.Fatalf("只读加载旧档不应改写磁盘原件: got=%s", string(diskAfterLoad))
	}

	// 2. 快照指针隔离性校验。
	snap := srv.Service().Store().Settings()
	*snap.KeepScreenOn = false
	*snap.AutoDetectLayout = false
	fresh := srv.Service().Store().Settings()
	if !*fresh.KeepScreenOn || !*fresh.AutoDetectLayout {
		t.Fatalf("Settings() 返回快照未隔离新指针字段: %+v", fresh)
	}

	// 3. PATCH 越界与非法类型校验（必须返回 400 且不写盘）。
	for _, invalidPatch := range []string{
		`{"baseRevision":2,"changes":{"autoReadSkipBadSec":-1}}`,
		`{"baseRevision":2,"changes":{"autoReadSkipBadSec":31}}`,
		`{"baseRevision":2,"changes":{"autoReadSkipBadSec":1.5}}`,
		`{"baseRevision":2,"changes":{"keepScreenOn":null}}`,
		`{"baseRevision":2,"changes":{"autoDetectLayout":"true"}}`,
		`{"baseRevision":2,"changes":{"volumeKeyPaging":1}}`,
	} {
		doLoopbackRaw(t, srv, http.MethodPatch, "/v1/settings", []byte(invalidPatch), "application/json", http.StatusBadRequest)
	}
	diskAfterInvalid, err := os.ReadFile(settingsPath)
	baselineCheck(t, err)
	if string(diskAfterInvalid) != legacySettings {
		t.Fatalf("非法 PATCH 修改了磁盘原件: %s", string(diskAfterInvalid))
	}

	// 4. 合法 PATCH 更新全部 4 项新字段（含边界 30 和 false 指针），重开后不丢失 false 值。
	var updated AppSettings
	doLoopbackJSON(t, srv, http.MethodPatch, "/v1/settings", map[string]any{
		"baseRevision": 2,
		"changes": map[string]any{
			"keepScreenOn":       false,
			"volumeKeyPaging":    true,
			"autoDetectLayout":   false,
			"autoReadSkipBadSec": 30,
		},
	}, http.StatusOK, &updated)
	if updated.Revision != 3 ||
		updated.KeepScreenOn == nil || *updated.KeepScreenOn ||
		!updated.VolumeKeyPaging ||
		updated.AutoDetectLayout == nil || *updated.AutoDetectLayout ||
		updated.AutoReadSkipBadSec != 30 {
		t.Fatalf("PATCH 保存 4 项新字段异常: %+v", updated)
	}

	reloadedStore, err := NewLocalStore(root)
	baselineCheck(t, err)
	reloaded := reloadedStore.Settings()
	if !reflect.DeepEqual(reloaded, updated) {
		t.Fatalf("重开 LocalStore 后新设置不一致: got=%+v want=%+v", reloaded, updated)
	}
}

func TestBookReaderPrefsCRUDAndDetailProjection(t *testing.T) {
	root := t.TempDir()
	src := &stubSource{
		name: "prosrc",
		detail: sources.MangaInfo{
			Title:   "偏好测试漫画",
			MangaID: "book1",
			Cover:   "http://example.com/book1.jpg",
		},
		chapters: []sources.Chapter{
			{Title: "第1话", URL: "ch1"},
			{Title: "第2话", URL: "ch2"},
		},
	}
	srv, err := StartServer(ServiceOptions{
		DataDir:        root,
		GeneralSources: []sources.Source{src},
	})
	baselineCheck(t, err)
	defer srv.Stop()
	_, err = srv.Service().SetSourceEnabled(JMSourceID, false)
	baselineCheck(t, err)

	// 先通过在线详情建立本地 meta，并为首章写入完好离线副本以同时覆盖 GetDetail / OfflineDetail / books/chapters。
	var initialDetail MangaDetail
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/detail?source=prosrc&id=book1", nil, http.StatusOK, &initialDetail)
	if initialDetail.ReaderPrefs != nil {
		t.Fatalf("未设置单书偏好时 ReaderPrefs 应为 nil: %+v", initialDetail.ReaderPrefs)
	}
	readerTestCopy(t, srv.Service(), initialDetail, 0)

	var getEmpty struct {
		Prefs *BookReaderPrefs `json:"prefs"`
	}
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/books/prefs?source=prosrc&id=book1", nil, http.StatusOK, &getEmpty)
	if getEmpty.Prefs != nil {
		t.Fatalf("初始单书偏好应为 null: %+v", getEmpty.Prefs)
	}

	// 非法参数与越界字段返回 400。
	for _, badBody := range []string{
		`{"sourceId":"prosrc","bookId":"book1"}`,
		`{"sourceId":"prosrc","bookId":"book1","prefs":{"readingMode":"scroll"}}`,
		`{"sourceId":"prosrc","bookId":"book1","prefs":{"pagedDirection":"up"}}`,
		`{"sourceId":"prosrc","bookId":"book1","prefs":{"webtoonPadding":-1}}`,
		`{"sourceId":"prosrc","bookId":"book1","prefs":{"webtoonPadding":21}}`,
		`{"sourceId":"prosrc","bookId":"book1","prefs":{"readerBg":"blue"}}`,
		`{"sourceId":"prosrc","bookId":"book1","prefs":{"tapZoneMode":"center"}}`,
		`{"sourceId":"prosrc","bookId":"book1","prefs":{"detectedMode":"vertical"}}`,
		`{"sourceId":"prosrc","bookId":"book1","prefs":{"bookKey":"prosrc::other"}}`,
	} {
		doLoopbackRaw(t, srv, http.MethodPut, "/v1/books/prefs", []byte(badBody), "application/json", http.StatusBadRequest)
	}

	// 写入包含显式 0 / false 指针的单书偏好。
	padZero := 0
	gapFalse := false
	stopTrue := true
	var putResp struct {
		Prefs *BookReaderPrefs `json:"prefs"`
	}
	doLoopbackJSON(t, srv, http.MethodPut, "/v1/books/prefs", map[string]any{
		"sourceId": "prosrc",
		"bookId":   "book1",
		"prefs": BookReaderPrefs{
			ReadingMode:      "paged",
			PagedDirection:   "rtl",
			WebtoonPadding:   &padZero,
			WebtoonGap:       &gapFalse,
			StopAtChapterEnd: &stopTrue,
			ReaderBg:         "paper",
			TapZoneMode:      "l_shaped",
			DetectedMode:     "paged",
		},
	}, http.StatusOK, &putResp)
	if putResp.Prefs == nil || putResp.Prefs.BookKey != "prosrc::book1" ||
		putResp.Prefs.ReadingMode != "paged" || putResp.Prefs.PagedDirection != "rtl" ||
		putResp.Prefs.WebtoonPadding == nil || *putResp.Prefs.WebtoonPadding != 0 ||
		putResp.Prefs.WebtoonGap == nil || *putResp.Prefs.WebtoonGap ||
		putResp.Prefs.StopAtChapterEnd == nil || !*putResp.Prefs.StopAtChapterEnd ||
		putResp.Prefs.ReaderBg != "paper" || putResp.Prefs.TapZoneMode != "l_shaped" ||
		putResp.Prefs.DetectedMode != "paged" || putResp.Prefs.UpdatedAtMs <= 0 {
		t.Fatalf("保存后的单书偏好字段不符: %+v", putResp.Prefs)
	}

	// 验证 GetDetail、OfflineDetail、GET /v1/books/chapters 三处均自动透出一致的 ReaderPrefs。
	var detailOnline MangaDetail
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/detail?source=prosrc&id=book1", nil, http.StatusOK, &detailOnline)
	if detailOnline.ReaderPrefs == nil || !bookReaderPrefsEqual(*detailOnline.ReaderPrefs, *putResp.Prefs) {
		t.Fatalf("GetDetail 未透出单书偏好: got=%+v want=%+v", detailOnline.ReaderPrefs, putResp.Prefs)
	}

	var offlineWrap struct {
		Detail *MangaDetail `json:"detail"`
	}
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/reader/offline?source=prosrc&id=book1", nil, http.StatusOK, &offlineWrap)
	if offlineWrap.Detail == nil || offlineWrap.Detail.ReaderPrefs == nil ||
		!bookReaderPrefsEqual(*offlineWrap.Detail.ReaderPrefs, *putResp.Prefs) {
		t.Fatalf("OfflineDetail 未透出单书偏好: %+v", offlineWrap.Detail)
	}

	var chaptersWrap struct {
		Detail *MangaDetail `json:"detail"`
		Total  int          `json:"total"`
	}
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/books/chapters?source=prosrc&id=book1", nil, http.StatusOK, &chaptersWrap)
	if chaptersWrap.Detail == nil || chaptersWrap.Detail.ReaderPrefs == nil ||
		!bookReaderPrefsEqual(*chaptersWrap.Detail.ReaderPrefs, *putResp.Prefs) {
		t.Fatalf("books/chapters 未透出单书偏好: %+v", chaptersWrap.Detail)
	}

	// 验证磁盘 book-prefs.json 重载保持一致。
	reloadedStore, err := NewLocalStore(root)
	baselineCheck(t, err)
	reloadedPrefs, err := reloadedStore.GetBookPrefs("prosrc", "book1")
	baselineCheck(t, err)
	if reloadedPrefs == nil || !bookReaderPrefsEqual(*reloadedPrefs, *putResp.Prefs) {
		t.Fatalf("重载 book-prefs.json 不一致: got=%+v want=%+v", reloadedPrefs, putResp.Prefs)
	}

	// 验证同时展开顶层字段与 prefs 对象的兼容请求形状（以及未知字段仍返回 400）。
	doLoopbackRaw(t, srv, http.MethodPut, "/v1/books/prefs",
		[]byte(`{"sourceId":"prosrc","bookId":"book1","unknownField":1,"prefs":{"readingMode":"paged"}}`),
		"application/json", http.StatusBadRequest)
	doLoopbackJSON(t, srv, http.MethodPut, "/v1/books/prefs?source=prosrc&id=book1", map[string]any{
		"sourceId":    "prosrc",
		"bookId":      "book1",
		"readingMode": "webtoon",
		"prefs":       map[string]any{"readingMode": "webtoon"},
	}, http.StatusOK, nil)

	// reset: true 清空全部阅读覆盖字段（无自定义封面时应从 map 移除并返回 null）。
	var resetResp struct {
		Prefs *BookReaderPrefs `json:"prefs"`
	}
	doLoopbackJSON(t, srv, http.MethodPut, "/v1/books/prefs", map[string]any{
		"sourceId": "prosrc",
		"bookId":   "book1",
		"reset":    true,
	}, http.StatusOK, &resetResp)
	if resetResp.Prefs != nil {
		t.Fatalf("reset 后无自定义封面应返回 null: %+v", resetResp.Prefs)
	}
	var rawPrefsFile bookPrefsFile
	baselineCheck(t, readJSONFile(filepath.Join(root, "book-prefs.json"), &rawPrefsFile))
	if len(rawPrefsFile.Items) != 0 {
		t.Fatalf("全空条目应已从 book-prefs.json map 中移除: %+v", rawPrefsFile.Items)
	}
}

func TestCustomCoverProjectionOfflineZeroUpstreamAndRestore(t *testing.T) {
	var upstreamCoverHits atomic.Int32
	origCoverImg := makeTestPNG(t, 24, 36, color.RGBA{R: 40, G: 80, B: 160, A: 255})
	customCoverImg := makeTestPNG(t, 48, 64, color.RGBA{R: 220, G: 60, B: 90, A: 255})

	upstreamCoverSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		upstreamCoverHits.Add(1)
		w.Header().Set("Content-Type", "image/png")
		_, _ = w.Write(origCoverImg)
	}))
	defer upstreamCoverSrv.Close()

	root := t.TempDir()
	src := &baselineSource{stubSource: &stubSource{name: "coversrc"}}
	srv, err := StartServer(ServiceOptions{
		DataDir:        root,
		GeneralSources: []sources.Source{src},
	})
	baselineCheck(t, err)
	defer srv.Stop()
	_, err = srv.Service().SetSourceEnabled(JMSourceID, false)
	baselineCheck(t, err)

	origURL := upstreamCoverSrv.URL + "/orig-cover.png"
	bookKey := BookKey(src.name, "cb1")
	detail := MangaDetail{
		SourceID:    src.name,
		BookID:      "cb1",
		BookKey:     bookKey,
		Title:       "自定义封面测试作品",
		CoverURL:    origURL,
		DefaultMode: "webtoon",
		Chapters:    []ChapterSummary{{ID: "c1", Index: 0, Title: "第1话"}},
	}
	bindChapters(bookKey, "source:cb1", detail.Chapters)
	baselineCheck(t, srv.Service().Store().SaveBookMeta(detail))
	baselineCheck(t, srv.Service().Store().UpsertShelf(ShelfEntry{
		BookKey:  bookKey,
		SourceID: src.name,
		BookID:   "cb1",
		Title:    detail.Title,
		CoverURL: origURL,
	}))
	readerTestCopy(t, srv.Service(), detail, 0)

	// 先获取一次书架摘要基准修订号。
	var sumBefore librarySnapshot
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/library/summary", nil, http.StatusOK, &sumBefore)
	if len(sumBefore.Items) != 1 || sumBefore.Items[0].CoverURL != origURL {
		t.Fatalf("初始书架封面应为原站 URL: %+v", sumBefore.Items)
	}

	// 1. 非法图像或空请求体上传必须返回 400 且不落盘。
	doLoopbackRaw(t, srv, http.MethodPost, "/v1/books/custom-cover?source=coversrc&id=cb1", nil, "application/octet-stream", http.StatusBadRequest)
	doLoopbackRaw(t, srv, http.MethodPost, "/v1/books/custom-cover?source=coversrc&id=cb1", []byte("not-a-valid-image-payload"), "application/octet-stream", http.StatusBadRequest)
	if _, statErr := os.Stat(filepath.Join(root, "covers", StableHash(bookKey)+".img")); !os.IsNotExist(statErr) {
		t.Fatalf("非法封面上传不应生成本地文件: %v", statErr)
	}

	// 2. 上传合法 PNG 自定义封面。
	var uploadResp struct {
		CoverURL string           `json:"coverUrl"`
		Prefs    *BookReaderPrefs `json:"prefs"`
	}
	rawUpload := doLoopbackRaw(t, srv, http.MethodPost, "/v1/books/custom-cover?source=coversrc&id=cb1", customCoverImg, "image/png", http.StatusOK)
	baselineCheck(t, json.Unmarshal(rawUpload, &uploadResp))
	if !isCustomCoverURL(uploadResp.CoverURL) || uploadResp.Prefs == nil || uploadResp.Prefs.CustomCoverURL != uploadResp.CoverURL {
		t.Fatalf("自定义封面返回格式异常: %+v", uploadResp)
	}
	customURL := uploadResp.CoverURL

	// 叠加阅读偏好后再执行 reset: true（clearCustomCover: false），验证自定义封面默认保留。
	doLoopbackJSON(t, srv, http.MethodPut, "/v1/books/prefs", map[string]any{
		"sourceId": "coversrc",
		"bookId":   "cb1",
		"prefs":    map[string]any{"readingMode": "paged"},
	}, http.StatusOK, nil)

	var resetKeepCover struct {
		Prefs *BookReaderPrefs `json:"prefs"`
	}
	doLoopbackJSON(t, srv, http.MethodPut, "/v1/books/prefs", map[string]any{
		"sourceId": "coversrc",
		"bookId":   "cb1",
		"reset":    true,
	}, http.StatusOK, &resetKeepCover)
	if resetKeepCover.Prefs == nil || resetKeepCover.Prefs.ReadingMode != "" || resetKeepCover.Prefs.CustomCoverURL != customURL {
		t.Fatalf("reset 默认应保留 customCoverUrl: %+v", resetKeepCover.Prefs)
	}

	// 3. 验证书架摘要、书架列表、详情投影全部切换为 customCoverUrl，且底层 shelf.json / meta/*.json 仍保留原站封面！
	var sumCustom librarySnapshot
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/library/summary", nil, http.StatusOK, &sumCustom)
	if sumCustom.Revision == sumBefore.Revision || sumCustom.Items[0].CoverURL != customURL {
		t.Fatalf("自定义封面未刷新书架摘要快照: beforeRev=%s afterRev=%s item=%+v", sumBefore.Revision, sumCustom.Revision, sumCustom.Items[0])
	}

	var chapProj struct {
		Detail *MangaDetail `json:"detail"`
	}
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/books/chapters?source=coversrc&id=cb1", nil, http.StatusOK, &chapProj)
	if chapProj.Detail == nil || chapProj.Detail.CoverURL != customURL {
		t.Fatalf("books/chapters 未投影自定义封面: %+v", chapProj.Detail)
	}

	var rawShelf []ShelfEntry
	baselineCheck(t, readJSONFile(filepath.Join(root, "shelf.json"), &rawShelf))
	if len(rawShelf) != 1 || rawShelf[0].CoverURL != origURL {
		t.Fatalf("底层 shelf.json 原站封面被污染: %+v", rawShelf)
	}
	var rawMeta MangaDetail
	baselineCheck(t, readJSONFile(filepath.Join(root, "meta", StableHash(bookKey)+".json"), &rawMeta))
	if rawMeta.CoverURL != origURL {
		t.Fatalf("底层 meta/*.json 原站封面被污染: %+v", rawMeta.CoverURL)
	}

	// 4. 停用来源 + 离线续读 + localOnly=1 读取自定义封面：上游请求必须严格为 0！
	_, err = srv.Service().SetSourceEnabled(src.name, false)
	baselineCheck(t, err)
	src.detailCalls.Store(0)
	upstreamCoverHits.Store(0)

	var offProj struct {
		Detail *MangaDetail `json:"detail"`
	}
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/reader/offline?source=coversrc&id=cb1", nil, http.StatusOK, &offProj)
	if offProj.Detail == nil || offProj.Detail.CoverURL != customURL {
		t.Fatalf("离线续读详情未投影自定义封面: %+v", offProj.Detail)
	}

	gotBytes1 := doLoopbackRaw(t, srv, http.MethodGet,
		"/v1/cover?source=coversrc&id=cb1&localOnly=1&url="+url.QueryEscape(customURL), nil, "", http.StatusOK)
	gotBytes2 := doLoopbackRaw(t, srv, http.MethodGet,
		"/v1/cover?source=coversrc&id=cb1&url="+url.QueryEscape(customURL), nil, "", http.StatusOK)
	gotBytes3 := doLoopbackRaw(t, srv, http.MethodGet,
		"/v1/cover?localOnly=1&url="+url.QueryEscape(customURL), nil, "", http.StatusOK)
	if !bytes.Equal(gotBytes1, customCoverImg) || !bytes.Equal(gotBytes2, customCoverImg) || !bytes.Equal(gotBytes3, customCoverImg) {
		t.Fatal("读取到的自定义封面字节与上传原图不一致")
	}
	if upstreamCoverHits.Load() != 0 || src.detailCalls.Load() != 0 {
		t.Fatalf("禁源/localOnly 读取自定义封面产生了上游请求: coverHits=%d detailCalls=%d",
			upstreamCoverHits.Load(), src.detailCalls.Load())
	}

	// 5. 删除自定义封面后立即恢复原站封面 URL，旧自定义封面 URL 读取返回 404（仍为 0 上游请求）。
	var delResp struct {
		OK    bool             `json:"ok"`
		Prefs *BookReaderPrefs `json:"prefs"`
	}
	doLoopbackJSON(t, srv, http.MethodDelete, "/v1/books/custom-cover?source=coversrc&id=cb1", nil, http.StatusOK, &delResp)
	if !delResp.OK || delResp.Prefs != nil {
		t.Fatalf("删除自定义封面响应异常: %+v", delResp)
	}

	doLoopbackRaw(t, srv, http.MethodGet,
		"/v1/cover?source=coversrc&id=cb1&localOnly=1&url="+url.QueryEscape(customURL), nil, "", http.StatusNotFound)
	if upstreamCoverHits.Load() != 0 {
		t.Fatalf("删除后请求旧自定义封面不应触发上游请求: hits=%d", upstreamCoverHits.Load())
	}

	var sumRestored librarySnapshot
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/library/summary", nil, http.StatusOK, &sumRestored)
	if sumRestored.Items[0].CoverURL != origURL {
		t.Fatalf("删除自定义封面后书架未恢复原站封面: got=%q want=%q", sumRestored.Items[0].CoverURL, origURL)
	}
	var chapProjAfter struct {
		Detail *MangaDetail `json:"detail"`
	}
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/books/chapters?source=coversrc&id=cb1", nil, http.StatusOK, &chapProjAfter)
	if chapProjAfter.Detail == nil || chapProjAfter.Detail.CoverURL != origURL || chapProjAfter.Detail.ReaderPrefs != nil {
		t.Fatalf("删除自定义封面后详情未恢复原站封面: %+v", chapProjAfter.Detail)
	}
}

func TestImageFavoritesBucketingIdempotencyAndRawLifecycle(t *testing.T) {
	root := t.TempDir()
	srv, err := StartServer(ServiceOptions{
		DataDir:        root,
		GeneralSources: []sources.Source{&stubSource{name: "favsrc"}},
	})
	baselineCheck(t, err)
	defer srv.Stop()

	imgA := makeTestPNG(t, 32, 120, color.RGBA{R: 10, G: 200, B: 120, A: 255})
	imgB := makeTestPNG(t, 32, 120, color.RGBA{R: 200, G: 120, B: 10, A: 255})
	imgC := makeTestPNG(t, 60, 80, color.RGBA{R: 90, G: 50, B: 220, A: 255})

	book1 := BookKey("favsrc", "b1")
	ch1 := ChapterSummary{ID: "ch1", Index: 0, Title: "第1话"}
	bindChapter(book1, "source:b1", &ch1)

	book2 := BookKey("favsrc", "b2")
	ch2 := ChapterSummary{ID: "ch2", Index: 0, Title: "单行本"}
	bindChapter(book2, "source:b2", &ch2)

	// 1. 非法参数、坏 Base64、非图像 Base64、伪造双键均返回 400。
	for _, bad := range []map[string]any{
		{"sourceId": "favsrc", "bookId": "b1", "chapterId": "ch1", "imageId": "p001", "relativeOffset": 1.2, "readingMode": "webtoon"},
		{"sourceId": "favsrc", "bookId": "b1", "chapterId": "ch1", "imageId": "p001", "relativeOffset": -0.01, "readingMode": "webtoon"},
		{"sourceId": "favsrc", "bookId": "b1", "chapterId": "ch1", "editionKey": "fake", "chapterKey": "fake", "imageId": "p001", "readingMode": "webtoon"},
		{"sourceId": "favsrc", "bookId": "b1", "chapterId": "ch1", "imageId": "p001", "readingMode": "webtoon", "imageBase64": "%%%not-base64%%%"},
		{"sourceId": "favsrc", "bookId": "b1", "chapterId": "ch1", "imageId": "p001", "readingMode": "webtoon", "imageBase64": base64.StdEncoding.EncodeToString([]byte("plain text not an image"))},
	} {
		doLoopbackJSON(t, srv, http.MethodPost, "/v1/image-favorites", bad, http.StatusBadRequest, nil)
	}

	// 2. 条漫同一长图 p001：0.151 与 0.154 同属桶 15（幂等更新且保留原图），0.82 属桶 82（独立名场面）。
	var fav1Resp struct {
		Item ImageFavorite `json:"item"`
	}
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/image-favorites", map[string]any{
		"sourceId":         "favsrc",
		"bookId":           "b1",
		"bookTitle":        "长条测试漫",
		"coverUrl":         "http://example.com/b1.jpg",
		"chapterId":        ch1.ID,
		"chapterTitle":     "第1话·初见",
		"editionKey":       ch1.EditionKey,
		"chapterKey":       ch1.ChapterKey,
		"manifestRevision": "rev1",
		"imageId":          "p001",
		"imageIndex":       0,
		"totalInChapter":   5,
		"relativeOffset":   0.151,
		"readingMode":      "webtoon",
		"createdAtMs":      1000,
		"imageBase64":      base64.StdEncoding.EncodeToString(imgA),
	}, http.StatusOK, &fav1Resp)

	wantID1 := StableHash(book1 + "\x00" + ch1.EditionKey + "\x00" + ch1.ChapterKey + "\x00p001\x00" + strconv.Itoa(15))
	if fav1Resp.Item.ID != wantID1 || !fav1Resp.Item.HasLocalImage || fav1Resp.Item.ByteSize != int64(len(imgA)) {
		t.Fatalf("条漫收藏 1 ID 或原图信息不符: got=%+v wantID=%s", fav1Resp.Item, wantID1)
	}

	// 同桶 0.154 重复收藏（不传 imageBase64），验证幂等命中同一 ID 且不丢失已有本地原图。
	var fav1DupResp struct {
		Item ImageFavorite `json:"item"`
	}
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/image-favorites", map[string]any{
		"sourceId":         "favsrc",
		"bookId":           "b1",
		"bookTitle":        "长条测试漫",
		"chapterId":        ch1.ID,
		"chapterTitle":     "第1话·初见（重命名）",
		"editionKey":       ch1.EditionKey,
		"chapterKey":       ch1.ChapterKey,
		"manifestRevision": "rev1",
		"imageId":          "p001",
		"imageIndex":       0,
		"totalInChapter":   5,
		"relativeOffset":   0.154,
		"readingMode":      "webtoon",
	}, http.StatusOK, &fav1DupResp)
	if fav1DupResp.Item.ID != wantID1 || !fav1DupResp.Item.HasLocalImage ||
		fav1DupResp.Item.ByteSize != int64(len(imgA)) || fav1DupResp.Item.CreatedAtMs != 1000 ||
		fav1DupResp.Item.ChapterTitle != "第1话·初见（重命名）" {
		t.Fatalf("同百分位桶幂等更新异常: %+v", fav1DupResp.Item)
	}

	// 同张长图 p001 在 0.82 比例处收藏第二张名场面。
	var fav2Resp struct {
		Item ImageFavorite `json:"item"`
	}
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/image-favorites", map[string]any{
		"sourceId":         "favsrc",
		"bookId":           "b1",
		"bookTitle":        "长条测试漫",
		"chapterId":        ch1.ID,
		"chapterTitle":     "第1话",
		"editionKey":       ch1.EditionKey,
		"chapterKey":       ch1.ChapterKey,
		"manifestRevision": "rev1",
		"imageId":          "p001",
		"imageIndex":       0,
		"totalInChapter":   5,
		"relativeOffset":   0.82,
		"readingMode":      "webtoon",
		"createdAtMs":      2000,
		"imageBase64":      base64.StdEncoding.EncodeToString(imgB),
	}, http.StatusOK, &fav2Resp)
	if fav2Resp.Item.ID == fav1Resp.Item.ID {
		t.Fatal("同长图不同比例（15% vs 82%）应生成不同收藏 ID")
	}

	// 另一本书页漫收藏。
	var fav3Resp struct {
		Item ImageFavorite `json:"item"`
	}
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/image-favorites", map[string]any{
		"sourceId":         "favsrc",
		"bookId":           "b2",
		"bookTitle":        "页漫作品",
		"chapterId":        ch2.ID,
		"chapterTitle":     "单行本",
		"editionKey":       ch2.EditionKey,
		"chapterKey":       ch2.ChapterKey,
		"manifestRevision": "rev2",
		"imageId":          "p008",
		"imageIndex":       7,
		"totalInChapter":   24,
		"relativeOffset":   0,
		"readingMode":      "paged",
		"createdAtMs":      3000,
		"imageBase64":      base64.StdEncoding.EncodeToString(imgC),
	}, http.StatusOK, &fav3Resp)

	// 3. 列表按 createdAtMs 倒序排列，核验过滤与原图字节读取。
	var listAll struct {
		Items      []ImageFavorite `json:"items"`
		TotalBytes int64           `json:"totalBytes"`
	}
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/image-favorites", nil, http.StatusOK, &listAll)
	wantTotal := int64(len(imgA) + len(imgB) + len(imgC))
	if len(listAll.Items) != 3 || listAll.TotalBytes != wantTotal ||
		listAll.Items[0].ID != fav3Resp.Item.ID ||
		listAll.Items[1].ID != fav2Resp.Item.ID ||
		listAll.Items[2].ID != fav1Resp.Item.ID {
		t.Fatalf("收藏列表倒序或总字节数异常: %+v (wantTotal=%d)", listAll, wantTotal)
	}

	var listBook1 struct {
		Items      []ImageFavorite `json:"items"`
		TotalBytes int64           `json:"totalBytes"`
	}
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/image-favorites?bookKey="+url.QueryEscape(book1), nil, http.StatusOK, &listBook1)
	if len(listBook1.Items) != 2 || listBook1.TotalBytes != int64(len(imgA)+len(imgB)) {
		t.Fatalf("按 bookKey 过滤图片收藏异常: %+v", listBook1)
	}

	gotRawA := doLoopbackRaw(t, srv, http.MethodGet, "/v1/image-favorites/raw?id="+fav1Resp.Item.ID, nil, "", http.StatusOK)
	gotRawB := doLoopbackRaw(t, srv, http.MethodGet, "/v1/image-favorites/raw?id="+fav2Resp.Item.ID, nil, "", http.StatusOK)
	if !bytes.Equal(gotRawA, imgA) || !bytes.Equal(gotRawB, imgB) {
		t.Fatal("读取到的收藏原图字节与保存字节不一致")
	}
	doLoopbackRaw(t, srv, http.MethodGet, "/v1/image-favorites/raw?id=nonexistent", nil, "", http.StatusNotFound)

	// 4. 删除单条收藏：记录与磁盘 .img 原图文件同步清理，再次读取返回 404。
	doLoopbackJSON(t, srv, http.MethodDelete, "/v1/image-favorites?id="+fav1Resp.Item.ID, nil, http.StatusOK, nil)
	if _, statErr := os.Stat(filepath.Join(root, "image_favorites", fav1Resp.Item.ID+".img")); !os.IsNotExist(statErr) {
		t.Fatalf("删除收藏后原图文件仍残留: %v", statErr)
	}
	doLoopbackRaw(t, srv, http.MethodGet, "/v1/image-favorites/raw?id="+fav1Resp.Item.ID, nil, "", http.StatusNotFound)

	doLoopbackJSON(t, srv, http.MethodGet, "/v1/image-favorites", nil, http.StatusOK, &listAll)
	if len(listAll.Items) != 2 || listAll.TotalBytes != int64(len(imgB)+len(imgC)) {
		t.Fatalf("删除后收藏列表计数或字节未更新: %+v", listAll)
	}
}

func TestReaderProBackupExportAndCrossDeviceIdempotentRestore(t *testing.T) {
	// 1. 源设备实例 A：设置 4 个新全局字段、单书偏好+自定义封面、纯自定义封面书、以及带本地原图的图片收藏。
	rootA := t.TempDir()
	srvA, err := StartServer(ServiceOptions{
		DataDir:        rootA,
		GeneralSources: []sources.Source{&stubSource{name: "bsrc"}},
	})
	baselineCheck(t, err)
	defer srvA.Stop()

	doLoopbackJSON(t, srvA, http.MethodPatch, "/v1/settings", map[string]any{
		"baseRevision": 0,
		"changes": map[string]any{
			"keepScreenOn":       false,
			"volumeKeyPaging":    true,
			"autoDetectLayout":   false,
			"autoReadSkipBadSec": 15,
		},
	}, http.StatusOK, nil)

	book1 := BookKey("bsrc", "bk1")
	book2 := BookKey("bsrc", "bk2")
	baselineCheck(t, srvA.Service().Store().UpsertShelf(ShelfEntry{
		BookKey:  book1,
		SourceID: "bsrc",
		BookID:   "bk1",
		Title:    "跨机迁移作品一",
		CoverURL: "http://example.com/orig1.jpg",
	}))
	baselineCheck(t, srvA.Service().Store().UpsertShelf(ShelfEntry{
		BookKey:  book2,
		SourceID: "bsrc",
		BookID:   "bk2",
		Title:    "仅自定义封面作品二",
		CoverURL: "http://example.com/orig2.jpg",
	}))

	coverImg := makeTestPNG(t, 40, 60, color.RGBA{R: 150, G: 90, B: 200, A: 255})
	doLoopbackRaw(t, srvA, http.MethodPost, "/v1/books/custom-cover?source=bsrc&id=bk1", coverImg, "image/png", http.StatusOK)
	doLoopbackRaw(t, srvA, http.MethodPost, "/v1/books/custom-cover?source=bsrc&id=bk2", coverImg, "image/png", http.StatusOK)

	pad := 8
	doLoopbackJSON(t, srvA, http.MethodPut, "/v1/books/prefs", map[string]any{
		"sourceId": "bsrc",
		"bookId":   "bk1",
		"prefs": BookReaderPrefs{
			ReadingMode:    "paged",
			PagedDirection: "rtl",
			WebtoonPadding: &pad,
			ReaderBg:       "black",
		},
	}, http.StatusOK, nil)

	ch := ChapterSummary{ID: "c1", Index: 0, Title: "第1话"}
	bindChapter(book1, "source:bk1", &ch)
	favImg := makeTestPNG(t, 50, 100, color.RGBA{R: 30, G: 140, B: 230, A: 255})
	var exportedFav struct {
		Item ImageFavorite `json:"item"`
	}
	doLoopbackJSON(t, srvA, http.MethodPost, "/v1/image-favorites", map[string]any{
		"sourceId":         "bsrc",
		"bookId":           "bk1",
		"bookTitle":        "跨机迁移作品一",
		"coverUrl":         "http://example.com/orig1.jpg",
		"chapterId":        ch.ID,
		"chapterTitle":     ch.Title,
		"editionKey":       ch.EditionKey,
		"chapterKey":       ch.ChapterKey,
		"manifestRevision": "mrev1",
		"imageId":          "p003",
		"imageIndex":       2,
		"totalInChapter":   12,
		"relativeOffset":   0.37,
		"readingMode":      "webtoon",
		"createdAtMs":      5000,
		"imageBase64":      base64.StdEncoding.EncodeToString(favImg),
	}, http.StatusOK, &exportedFav)
	if !exportedFav.Item.HasLocalImage || exportedFav.Item.ByteSize == 0 {
		t.Fatalf("源设备收藏原图未就绪: %+v", exportedFav.Item)
	}

	backupBytes := doLoopbackRaw(t, srvA, http.MethodGet, "/v1/backup/export", nil, "", http.StatusOK)
	var exportedDoc backupDocument
	baselineCheck(t, json.Unmarshal(backupBytes, &exportedDoc))
	if exportedDoc.SchemaVersion != 1 || exportedDoc.CoreVersion != currentCoreVersion ||
		len(exportedDoc.BookPrefs) != 2 || len(exportedDoc.ImageFavorites) != 1 {
		t.Fatalf("导出备份包结构不符预期: version=%s prefs=%d favs=%d",
			exportedDoc.CoreVersion, len(exportedDoc.BookPrefs), len(exportedDoc.ImageFavorites))
	}

	// 2. 全新目标设备实例 B（无本地 covers/*.img，也无本地 image_favorites/*.img）。
	rootB := t.TempDir()
	srvB, err := StartServer(ServiceOptions{
		DataDir:        rootB,
		GeneralSources: []sources.Source{&stubSource{name: "bsrc"}},
	})
	baselineCheck(t, err)
	defer srvB.Stop()

	beforePreviewB := snapshotDirFiles(t, rootB)
	var preview BackupPreview
	doLoopbackJSON(t, srvB, http.MethodPost, "/v1/backup/preview", backupBytes, http.StatusOK, &preview)
	if !maps.Equal(beforePreviewB, snapshotDirFiles(t, rootB)) {
		t.Fatal("预览备份在目标机上产生了磁盘改动")
	}

	applyReq := BackupApplyRequest{
		PreviewID:       preview.PreviewID,
		Digest:          preview.Digest,
		Mode:            "merge",
		IncludeSettings: true,
	}
	var apply1 BackupApplyResult
	doLoopbackJSON(t, srvB, http.MethodPost, "/v1/backup/apply", applyReq, http.StatusOK, &apply1)
	if !apply1.AppliedSettings || apply1.AppliedShelf != 2 {
		t.Fatalf("目标机首次恢复结果异常: %+v", apply1)
	}

	// 核验全局 4 个新字段已恢复。
	cfgB := srvB.Service().Store().Settings()
	if cfgB.KeepScreenOn == nil || *cfgB.KeepScreenOn ||
		!cfgB.VolumeKeyPaging ||
		cfgB.AutoDetectLayout == nil || *cfgB.AutoDetectLayout ||
		cfgB.AutoReadSkipBadSec != 15 {
		t.Fatalf("目标机恢复后的全局阅读设置错误: %+v", cfgB)
	}

	// 核验单书偏好：无本地封面文件时 customCoverUrl 自动清空（防悬空坏封面），书架保留原站封面！
	var bk1Prefs struct {
		Prefs *BookReaderPrefs `json:"prefs"`
	}
	doLoopbackJSON(t, srvB, http.MethodGet, "/v1/books/prefs?source=bsrc&id=bk1", nil, http.StatusOK, &bk1Prefs)
	if bk1Prefs.Prefs == nil || bk1Prefs.Prefs.ReadingMode != "paged" || bk1Prefs.Prefs.ReaderBg != "black" ||
		bk1Prefs.Prefs.WebtoonPadding == nil || *bk1Prefs.Prefs.WebtoonPadding != 8 ||
		bk1Prefs.Prefs.CustomCoverURL != "" {
		t.Fatalf("目标机无封面文件时未清空 customCoverUrl 或丢失偏好: %+v", bk1Prefs.Prefs)
	}

	var bk2Prefs struct {
		Prefs *BookReaderPrefs `json:"prefs"`
	}
	doLoopbackJSON(t, srvB, http.MethodGet, "/v1/books/prefs?source=bsrc&id=bk2", nil, http.StatusOK, &bk2Prefs)
	if bk2Prefs.Prefs != nil {
		t.Fatalf("仅含自定义封面且目标机无图片文件的书恢复后应为空(null): %+v", bk2Prefs.Prefs)
	}

	var sumB1 librarySnapshot
	doLoopbackJSON(t, srvB, http.MethodGet, "/v1/library/summary", nil, http.StatusOK, &sumB1)
	for _, it := range sumB1.Items {
		if isCustomCoverURL(it.CoverURL) {
			t.Fatalf("目标机书架暴露了悬空的自定义封面 URL: %+v", it)
		}
	}

	// 核验图片收藏夹：元数据恢复，但因无本地 .img 原图文件，hasLocalImage 必须为 false 且 byteSize/totalBytes 为 0！
	var favListB struct {
		Items      []ImageFavorite `json:"items"`
		TotalBytes int64           `json:"totalBytes"`
	}
	doLoopbackJSON(t, srvB, http.MethodGet, "/v1/image-favorites", nil, http.StatusOK, &favListB)
	if len(favListB.Items) != 1 || favListB.TotalBytes != 0 ||
		favListB.Items[0].ID != exportedFav.Item.ID ||
		favListB.Items[0].HasLocalImage || favListB.Items[0].ByteSize != 0 {
		t.Fatalf("目标机无本地收藏原图时报告了虚假的 hasLocalImage 或 byteSize: %+v", favListB)
	}
	doLoopbackRaw(t, srvB, http.MethodGet, "/v1/image-favorites/raw?id="+exportedFav.Item.ID, nil, "", http.StatusNotFound)

	// 3. 紧接第二次导入完全相同的备份包，验证 100% 幂等（0 变更、修订号不自增、所有磁盘文件哈希不变）。
	snapAfterFirst := snapshotDirFiles(t, rootB)
	var apply2 BackupApplyResult
	doLoopbackJSON(t, srvB, http.MethodPost, "/v1/backup/apply", applyReq, http.StatusOK, &apply2)
	if apply2 != (BackupApplyResult{}) {
		t.Fatalf("连续第二次导入未保持零变更幂等: %+v", apply2)
	}
	var sumB2 librarySnapshot
	doLoopbackJSON(t, srvB, http.MethodGet, "/v1/library/summary", nil, http.StatusOK, &sumB2)
	cfgB2 := srvB.Service().Store().Settings()
	if sumB2.Revision != sumB1.Revision || cfgB2.Revision != cfgB.Revision ||
		!maps.Equal(snapAfterFirst, snapshotDirFiles(t, rootB)) {
		t.Fatal("连续第二次导入改变了修订号或磁盘文件字节")
	}

	// 4. 验证旧版 1.4 备份包（不含 bookPrefs / imageFavorites 及 4 个新设置字段）导入 100% 向后兼容。
	const legacy14Backup = `{
		"format": "jovecomic.backup",
		"schemaVersion": 1,
		"exportedAtMs": 1700000000000,
		"coreVersion": "1.4",
		"settings": {
			"schemaVersion": 1,
			"revision": 1,
			"themeMode": "amoled",
			"proxyMode": "none",
			"proxyHost": "",
			"proxyPort": 0,
			"readerBg": "paper",
			"showPageIndicator": true,
			"webtoonPadding": 4,
			"webtoonGap": false,
			"tapZoneMode": "edge",
			"orientationLock": "auto",
			"dimOverlay": 0,
			"colorFilter": "none",
			"shelfColumns": 3,
			"shelfViewMode": "compact",
			"shelfSortBy": "recent",
			"shelfCategories": ["默认", "旧版书单"]
		},
		"shelf": [
			{
				"bookKey": "bsrc::legacy_bk",
				"sourceId": "bsrc",
				"bookId": "legacy_bk",
				"title": "旧版备份漫画",
				"coverUrl": "http://example.com/legacy.jpg",
				"defaultMode": "webtoon",
				"category": "旧版书单",
				"addedAtMs": 1700000000000,
				"following": false
			}
		],
		"progress": [],
		"chapterMarks": [],
		"historyTimeline": [],
		"searchHistory": []
	}`
	var legacyPreview BackupPreview
	doLoopbackJSON(t, srvB, http.MethodPost, "/v1/backup/preview", []byte(legacy14Backup), http.StatusOK, &legacyPreview)
	doLoopbackJSON(t, srvB, http.MethodPost, "/v1/backup/apply", BackupApplyRequest{
		PreviewID:       legacyPreview.PreviewID,
		Digest:          legacyPreview.Digest,
		Mode:            "merge",
		IncludeSettings: true,
	}, http.StatusOK, nil)

	// 旧版 1.4 备份 merge 不应重置本机已开启的新阅读进阶设置（keepScreenOn=false, autoReadSkipBadSec=15）。
	cfgAfterLegacy := srvB.Service().Store().Settings()
	if cfgAfterLegacy.ThemeMode != "amoled" || *cfgAfterLegacy.KeepScreenOn || cfgAfterLegacy.AutoReadSkipBadSec != 15 {
		t.Fatalf("导入旧版 1.4 备份意外破坏了新阅读设置: %+v", cfgAfterLegacy)
	}
}
