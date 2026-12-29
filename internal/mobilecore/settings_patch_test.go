package mobilecore

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"testing"

	"jovecomic/internal/sources"
)

func settingsServer(t *testing.T, file string) *Server {
	t.Helper()
	root := t.TempDir()
	if file != "" {
		if err := os.WriteFile(filepath.Join(root, "settings.json"), []byte(file), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	svc, err := NewService(ServiceOptions{DataDir: root, GeneralSources: []sources.Source{}})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(svc.Close)
	return &Server{svc: svc}
}

func sendSettingsPatch(s *Server, body string) *httptest.ResponseRecorder {
	w := httptest.NewRecorder()
	s.handleSettingsPatch(w, httptest.NewRequest(http.MethodPatch, "/v1/settings", strings.NewReader(body)))
	return w
}

func settingsResponse(t *testing.T, w *httptest.ResponseRecorder) AppSettings {
	t.Helper()
	var got AppSettings
	if w.Code != http.StatusOK || json.Unmarshal(w.Body.Bytes(), &got) != nil || got.SchemaVersion != 1 {
		t.Fatalf("设置响应错误：%d %s", w.Code, w.Body.String())
	}
	return got
}

func requireSettingsReload(t *testing.T, s *Server, want AppSettings) {
	t.Helper()
	store, err := NewLocalStore(s.svc.Store().Root())
	if err != nil {
		t.Fatal(err)
	}
	if got := store.Settings(); store.settingsReadOnly || !reflect.DeepEqual(got, want) {
		t.Fatalf("重开设置不一致：%+v，预期 %+v", got, want)
	}
}

func TestSettingsPatchLegacyDefaultsAndIndependentFields(t *testing.T) {
	const file = `{"schemaVersion":1,"themeMode":"light","disabledSources":{"JM":true},"shelfCategories":["收藏"]}`
	s := settingsServer(t, file)
	store := s.svc.Store()
	if got := store.Settings(); got.Revision != 0 || got.ShelfColumns != 3 || got.ShowPageIndicator == nil || *got.ShowPageIndicator {
		t.Fatalf("旧档默认值错误：%+v", got)
	}
	if raw, err := os.ReadFile(filepath.Join(store.Root(), "settings.json")); err != nil || string(raw) != file {
		t.Fatalf("加载不应改动旧档：%v", err)
	}
	first := settingsResponse(t, sendSettingsPatch(s, `{"baseRevision":0,"changes":{
		"themeMode":"amoled", "shelfColumns":4, "shelfSortBy":"offline", "shelfViewMode":"comfortable",
		"showPageIndicator":true, "webtoonGap":true, "webtoonPadding":20, "dimOverlay":0.75,
		"tapZoneMode":"l_shaped", "orientationLock":"portrait", "readerBg":"gray", "colorFilter":"grayscale"}}`))
	if first.Revision != 1 || !first.DisabledSources[JMSourceID] || first.ThemeMode != "amoled" ||
		first.ShelfColumns != 4 || first.ShelfViewMode != "comfortable" || first.ShelfSortBy != "offline" ||
		!reflect.DeepEqual(first.ShelfCategories, []string{"收藏"}) || first.ReaderBg != "gray" ||
		first.TapZoneMode != "l_shaped" || first.OrientationLock != "portrait" || first.ColorFilter != "grayscale" ||
		first.ShowPageIndicator == nil || !*first.ShowPageIndicator || !first.WebtoonGap || first.WebtoonPadding != 20 || first.DimOverlay != 0.75 {
		t.Fatalf("偏好补丁未正确合并：%+v", first)
	}
	w := sendSettingsPatch(s, `{"baseRevision":1,"changes":{
		"showPageIndicator":false, "webtoonGap":false, "webtoonPadding":0, "dimOverlay":0, "shelfCategories":[]}}`)
	got := settingsResponse(t, w)
	want := first
	want.Revision = 2
	want.ShowPageIndicator, want.WebtoonGap, want.WebtoonPadding, want.DimOverlay = new(bool), false, 0, 0
	want.ShelfCategories = []string{}
	if !reflect.DeepEqual(got, want) || !reflect.DeepEqual(store.Settings(), want) {
		t.Fatalf("显式零值或未修改字段丢失：%+v", got)
	}
	var raw map[string]json.RawMessage
	if err := json.Unmarshal(w.Body.Bytes(), &raw); err != nil || string(raw["webtoonPadding"]) != "0" ||
		string(raw["webtoonGap"]) != "false" || string(raw["dimOverlay"]) != "0" || string(raw["shelfCategories"]) != "[]" {
		t.Fatalf("响应必须包含零值：%s", w.Body.String())
	}
	requireSettingsReload(t, s, want)
}

func TestSettingsLegacyHTTPAndConflict(t *testing.T) {
	s := settingsServer(t, "")
	mux := http.NewServeMux()
	s.registerRoutes(mux)
	do := func(method, body string) *httptest.ResponseRecorder {
		w := httptest.NewRecorder()
		mux.ServeHTTP(w, httptest.NewRequest(method, "/v1/settings", strings.NewReader(body)))
		return w
	}
	w := do(http.MethodGet, "")
	if got := settingsResponse(t, w); got.Revision != 0 || !strings.Contains(w.Body.String(), `"revision":0`) {
		t.Fatalf("初始修订缺失：%s", w.Body.String())
	}
	saved := settingsResponse(t, do(http.MethodPost, `{"themeMode":"amoled","revision":999,"shelfCategories":["待读"]}`))
	if saved.Revision != 1 || saved.ThemeMode != "amoled" {
		t.Fatalf("旧 POST 应由核心分配修订：%+v", saved)
	}
	if _, err := s.svc.SetSourceEnabled(JMSourceID, false); err != nil {
		t.Fatal(err)
	}
	current := settingsResponse(t, do(http.MethodGet, ""))
	if current.Revision != 2 || !current.DisabledSources[JMSourceID] {
		t.Fatalf("来源开关未递增修订：%+v", current)
	}
	w = httptest.NewRecorder()
	mux.ServeHTTP(w, httptest.NewRequest(http.MethodGet, "/v1/bootstrap", nil))
	var bootstrap struct {
		Settings AppSettings `json:"settings"`
	}
	if w.Code != http.StatusOK || json.Unmarshal(w.Body.Bytes(), &bootstrap) != nil || !reflect.DeepEqual(bootstrap.Settings, current) {
		t.Fatalf("启动设置不是同一快照：%d %s", w.Code, w.Body.String())
	}
	w = do(http.MethodPatch, `{"baseRevision":1,"changes":{"themeMode":"dark"}}`)
	var conflict struct {
		Code     string      `json:"code"`
		Error    string      `json:"error"`
		Settings AppSettings `json:"settings"`
	}
	if w.Code != http.StatusConflict || json.Unmarshal(w.Body.Bytes(), &conflict) != nil ||
		conflict.Code != "REVISION_CONFLICT" || conflict.Error == "" || !reflect.DeepEqual(conflict.Settings, current) ||
		!reflect.DeepEqual(s.svc.Store().Settings(), current) {
		t.Fatalf("冲突必须返回当前快照，且不可覆盖：%d %s", w.Code, w.Body.String())
	}
	requireSettingsReload(t, s, current)
	legacy := settingsResponse(t, do(http.MethodPost, `{"themeMode":"旧主题","proxyMode":"旧模式"}`))
	if legacy.Revision != 3 || legacy.ThemeMode != "system" || legacy.ProxyMode != "none" {
		t.Fatalf("无修订的旧 POST 未按原规则回退：%+v", legacy)
	}
}

func TestSettingsPatchRejectsInvalidChanges(t *testing.T) {
	s := settingsServer(t, "")
	initial := s.svc.Store().Settings()
	bodies := []string{
		``, `null`, `{}`, `{"changes":{"themeMode":"dark"}}`, `{"baseRevision":0}`,
		`{"baseRevision":-1,"changes":{"themeMode":"dark"}}`, `{"baseRevision":null,"changes":{"dimOverlay":0}}`,
		`{"baseRevision":"0","changes":{"dimOverlay":0}}`, `{"baseRevision":0.1,"changes":{"dimOverlay":0}}`,
		`{"baseRevision":0,"baseRevision":0,"changes":{"dimOverlay":0}}`, `{"baseRevision":0,"changes":{},"extra":1}`,
		`{"baseRevision":0,"changes":{"themeMode":"dark"}} {}`, `{"baseRevision":0,"changes":null}`,
		`{"baseRevision":0,"changes":[]}`, `{"baseRevision":0,"changes":{}}`,
		`{"baseRevision":0,"changes":{"showPageIndicator":true,"themeMode":"dark","webtoonPadding":-1}}`,
	}
	for _, field := range []string{
		`"schemaVersion":1`, `"revision":999`, `"disabledSources":{}`, `"unknown":0`, `"ThemeMode":"dark"`,
		`"themeMode":"other"`, `"themeMode":"dark","themeMode":"light"`, `"showPageIndicator":null`,
		`"webtoonGap":1`, `"webtoonPadding":21`, `"dimOverlay":0.76`, `"readerBg":"pink"`,
		`"orientationLock":"side"`, `"tapZoneMode":"middle"`, `"colorFilter":"blue"`,
		`"shelfColumns":1`, `"shelfSortBy":"bad"`, `"shelfViewMode":"grid"`, `"shelfCategories":[null]`,
		`"shelfCategories":[" "]`, `"shelfCategories":["同名","同名"]`, `"proxyMode":"https"`,
		`"proxyMode":"http","proxyHost":"invalid","proxyPort":0`, `"proxyPort":65536`, `"proxyPort":-1`,
	} {
		bodies = append(bodies, `{"baseRevision":0,"changes":{`+field+`}}`)
	}
	for _, body := range bodies {
		w := sendSettingsPatch(s, body)
		if w.Code != http.StatusBadRequest || !reflect.DeepEqual(s.svc.Store().Settings(), initial) {
			t.Fatalf("非法补丁 %s：%d %s", body, w.Code, w.Body.String())
		}
	}
	if _, err := os.Stat(filepath.Join(s.svc.Store().Root(), "settings.json")); !os.IsNotExist(err) {
		t.Fatalf("非法补丁不应写盘：%v", err)
	}
}

func TestSettingsSnapshotsAreDetached(t *testing.T) {
	s := settingsServer(t, "")
	store := s.svc.Store()
	input := store.Settings()
	input.DisabledSources["A"] = true
	input.ShelfCategories = []string{"待读"}
	*input.ShowPageIndicator = true
	if err := store.SaveSettings(input); err != nil {
		t.Fatal(err)
	}
	mutate := func(cfg AppSettings) {
		cfg.DisabledSources["A"] = false
		cfg.ShelfCategories[0] = "串写"
		*cfg.ShowPageIndicator = false
	}
	mutate(input)
	mutate(store.Settings())
	saved, err := store.SetSourceEnabled("B", false)
	if err != nil {
		t.Fatal(err)
	}
	mutate(saved)
	got := store.Settings()
	if got.Revision != 2 || !got.DisabledSources["A"] || !got.DisabledSources["B"] || !*got.ShowPageIndicator || got.ShelfCategories[0] != "待读" {
		t.Fatalf("设置快照共享了可变字段：%+v", got)
	}
	requireSettingsReload(t, s, got)
}

func TestSettingsPatchSameRevisionOnlyOneCommit(t *testing.T) {
	s := settingsServer(t, "")
	start := make(chan struct{})
	results := make(chan *httptest.ResponseRecorder, 2)
	for _, mode := range []string{"light", "dark"} {
		go func() {
			<-start
			results <- sendSettingsPatch(s, `{"baseRevision":0,"changes":{"themeMode":"`+mode+`"}}`)
		}()
	}
	close(start)
	a, b := <-results, <-results
	if b.Code == http.StatusOK {
		a, b = b, a
	}
	winner := settingsResponse(t, a)
	if b.Code != http.StatusConflict || winner.Revision != 1 || !reflect.DeepEqual(s.svc.Store().Settings(), winner) {
		t.Fatalf("同一基线只能成功一次：%d %d %+v", a.Code, b.Code, winner)
	}
	requireSettingsReload(t, s, winner)
}

func TestSettingsPatchConcurrentSourceChanges(t *testing.T) {
	s := settingsServer(t, "")
	store := s.svc.Store()
	const count = 8
	start := make(chan struct{})
	var wg sync.WaitGroup
	var writes [count]error
	var patches [count]int
	for i := range count {
		wg.Go(func() {
			<-start
			_, writes[i] = store.SetSourceEnabled(fmt.Sprint(i), false)
		})
		wg.Go(func() {
			<-start
			patches[i] = sendSettingsPatch(s, `{"baseRevision":0,"changes":{"themeMode":"light"}}`).Code
		})
	}
	close(start)
	wg.Wait()
	got := store.Settings()
	wins := 0
	for i := range count {
		if writes[i] != nil || !got.DisabledSources[fmt.Sprint(i)] {
			t.Fatalf("第 %d 个来源开关未保存：%v", i, writes[i])
		}
		switch patches[i] {
		case http.StatusOK:
			wins++
		case http.StatusConflict:
		default:
			t.Fatalf("补丁返回 %d", patches[i])
		}
	}
	if wins > 1 || got.Revision != count+wins || (got.ThemeMode == "light") != (wins == 1) {
		t.Fatalf("并发提交顺序异常：%d 次补丁成功，%+v", wins, got)
	}
	requireSettingsReload(t, s, got)
}

func TestSettingsPatchProxyAndWriteFailure(t *testing.T) {
	s := settingsServer(t, "")
	store := s.svc.Store()
	transport := func() *http.Transport {
		return s.svc.engine.ClientForSource("fixture").Transport.(*http.Transport)
	}
	initial := transport()
	// 在加载之后放置同名空目录，注入替换失败；先删旧件再重试会错误地成功。
	path := filepath.Join(store.Root(), "settings.json")
	if err := os.Mkdir(path, 0o700); err != nil {
		t.Fatal(err)
	}
	const proxy = `{"baseRevision":0,"changes":{"proxyMode":"http","proxyHost":"127.0.0.1","proxyPort":7890}}`
	w := sendSettingsPatch(s, proxy)
	if w.Code != http.StatusInternalServerError || strings.Contains(w.Body.String(), "settings.json") {
		t.Fatalf("写盘错误未安全反馈：%d %s", w.Code, w.Body.String())
	}
	if _, err := store.SetSourceEnabled(JMSourceID, false); err == nil {
		t.Fatal("来源开关写入失败未上报")
	}
	if _, err := s.svc.UpdateSettings(AppSettings{ThemeMode: "dark"}); err == nil {
		t.Fatal("旧写入失败未上报")
	}
	if info, err := os.Stat(path); err != nil || !info.IsDir() {
		t.Fatalf("替换失败破坏了原件：%v", err)
	}
	if got := store.Settings(); got.Revision != 0 || got.ThemeMode != "system" || got.ProxyMode != "none" || store.IsSourceDisabled(JMSourceID) || transport() != initial {
		t.Fatalf("落盘前发布了设置或代理：%+v", got)
	}
}

func TestSettingsProxyPublishedAfterCommit(t *testing.T) {
	s := settingsServer(t, "")
	before := s.svc.engine.ClientForSource("fixture").Transport
	got := settingsResponse(t, sendSettingsPatch(s, `{"baseRevision":0,"changes":{"proxyMode":"http","proxyHost":"127.0.0.1","proxyPort":7890}}`))
	tr := s.svc.engine.ClientForSource("fixture").Transport.(*http.Transport)
	if tr == before || tr.Proxy == nil {
		t.Fatal("代理配置未发布")
	}
	if u, err := tr.Proxy(nil); err != nil || u == nil || u.String() != "http://127.0.0.1:7890" {
		t.Fatalf("代理地址错误：%v %v", u, err)
	}
	requireSettingsReload(t, s, got)
	settingsResponse(t, sendSettingsPatch(s, `{"baseRevision":1,"changes":{"dimOverlay":0.2}}`))
	if s.svc.engine.ClientForSource("fixture").Transport != tr {
		t.Fatal("普通阅读偏好不应重建连接池")
	}
	got = settingsResponse(t, sendSettingsPatch(s, `{"baseRevision":2,"changes":{"proxyMode":"none","proxyHost":"","proxyPort":0}}`))
	if got.ProxyPort != 0 || got.ProxyHost != "" || s.svc.engine.ClientForSource("fixture").Transport.(*http.Transport).Proxy != nil {
		t.Fatal("代理未完整关闭")
	}
}

func TestSettingsLegacyIncompleteProxy(t *testing.T) {
	const raw = `{"schemaVersion":1,"themeMode":"dark","proxyMode":"http","proxyHost":"","proxyPort":0,"disabledSources":{"JM":true},"shelfCategories":["甲"]}`
	s := settingsServer(t, raw)
	store := s.svc.Store()
	got := store.Settings()
	if store.settingsReadOnly || got.ThemeMode != "dark" || got.ProxyMode != "none" || !got.DisabledSources[JMSourceID] || got.ShelfCategories[0] != "甲" {
		t.Fatalf("旧版未填完的代理不应影响其他设置：%+v", got)
	}
	if unchanged, err := os.ReadFile(filepath.Join(store.Root(), "settings.json")); err != nil || string(unchanged) != raw {
		t.Fatal("加载时不应改写旧档")
	}
	updated := settingsResponse(t, sendSettingsPatch(s, `{"baseRevision":0,"changes":{"themeMode":"amoled"}}`))
	requireSettingsReload(t, s, updated)
}

func TestSettingsMalformedOrUnsupportedFileIsReadOnly(t *testing.T) {
	for _, raw := range []string{`{`, `null`, `{}`, `{"schemaVersion":2}`, `{"schemaVersion":1,"themeMode":"unknown"}`,
		`{"schemaVersion":1,"revision":-1}`, `{"schemaVersion":1,"revision":null}`, `{"schemaVersion":1,"future":true}`,
		`{"schemaVersion":1,"shelfCategories":[null]}`, `{"schemaVersion":1,"disabledSources":{"JM":null}}`} {
		s := settingsServer(t, raw)
		store := s.svc.Store()
		initial := store.Settings()
		if w := sendSettingsPatch(s, `{"baseRevision":0,"changes":{"themeMode":"dark"}}`); w.Code != http.StatusInternalServerError {
			t.Fatalf("损坏旧档允许补丁写入：%s %d", raw, w.Code)
		}
		if _, err := store.SetSourceEnabled(JMSourceID, false); err == nil {
			t.Fatalf("损坏旧档允许开关写入：%s", raw)
		}
		if err := store.SaveSettings(initial); err == nil {
			t.Fatalf("损坏旧档允许整包写入：%s", raw)
		}
		after, err := os.ReadFile(filepath.Join(store.Root(), "settings.json"))
		if err != nil || string(after) != raw || !reflect.DeepEqual(store.Settings(), initial) {
			t.Fatalf("原件或内存被覆盖：%s %v", raw, err)
		}
	}
}
