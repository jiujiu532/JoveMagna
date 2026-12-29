package mobilecore

import (
	"encoding/json"
	"net/http"
	"slices"
	"testing"
)

func TestLayoutPreferencesRoundTrip(t *testing.T) {
	root := t.TempDir()
	srv, err := StartServer(ServiceOptions{DataDir: root})
	baselineCheck(t, err)
	var boot bootstrapData
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/bootstrap", nil, 200, &boot)
	for _, name := range []string{"readerLayoutV1", "localComicsV1", "migrationV1"} {
		if !slices.Contains(boot.Capabilities, name) {
			t.Fatalf("未声明能力 %s", name)
		}
	}
	for _, field := range []string{`"cropLeft":-1`, `"cropRight":46`, `"widePage":"guess"`, `"singleCover":"yes"`} {
		body := []byte(`{"sourceId":"local","bookId":"sample","prefs":{` + field + `}}`)
		doLoopbackRaw(t, srv, http.MethodPut, "/v1/books/prefs", body, "application/json", 400)
	}
	var result struct {
		Prefs *BookReaderPrefs `json:"prefs"`
	}
	check := func(p *BookReaderPrefs) {
		t.Helper()
		if p == nil || p.CropLeft != 4 || p.CropRight != 7 || !p.AlternateCrop || !p.DualPage || !p.ReverseSplit || p.WidePage != "split" || p.SingleCover == nil || *p.SingleCover {
			t.Fatalf("排版未保留 %+v", p)
		}
	}
	// 兼容旧扁平请求，以及现在同时附带 prefs 的请求。
	cmd := map[string]any{"sourceId": "local", "bookId": "sample", "cropLeft": 4, "cropRight": 7, "alternateCrop": true, "dualPage": true, "reverseSplit": true, "widePage": "split", "singleCover": false}
	doLoopbackJSON(t, srv, http.MethodPut, "/v1/books/prefs", cmd, 200, &result)
	check(result.Prefs)
	cmd["prefs"] = result.Prefs
	doLoopbackJSON(t, srv, http.MethodPut, "/v1/books/prefs", cmd, 200, &result)
	check(result.Prefs)
	srv.Stop()
	again, err := NewService(ServiceOptions{DataDir: root})
	baselineCheck(t, err)
	defer again.Close()
	restored, err := again.Store().GetBookPrefs("local", "sample")
	baselineCheck(t, err)
	check(restored)
	raw, err := again.ExportBackup()
	baselineCheck(t, err)
	dst, err := NewService(ServiceOptions{DataDir: t.TempDir()})
	baselineCheck(t, err)
	defer dst.Close()
	preview, err := dst.PreviewBackup(raw)
	baselineCheck(t, err)
	if len(preview.UnknownSources) != 0 {
		t.Fatalf("不应把本地书判为缺源 %v", preview.UnknownSources)
	}
	_, err = dst.ApplyBackup(BackupApplyRequest{PreviewID: preview.PreviewID, Digest: preview.Digest, Mode: "merge", IncludeSettings: true})
	baselineCheck(t, err)
	saved, err := dst.Store().GetBookPrefs("local", "sample")
	baselineCheck(t, err)
	check(saved)
	var legacy BookReaderPrefs
	baselineCheck(t, json.Unmarshal([]byte(`{"readingMode":"paged"}`), &legacy))
	if legacy.DualPage || legacy.SingleCover != nil || legacy.CropLeft != 0 || legacy.CropRight != 0 {
		t.Fatalf("旧书不应自动改变排版 %+v", legacy)
	}
}
