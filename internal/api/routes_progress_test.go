package api

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"jovecomic/internal/progress"
	"jovecomic/internal/store"
)

func TestProgressTwoDevicesAndHistory(t *testing.T) {
	account, dir := testAccount(t)
	reopen := func() *Server {
		t.Helper()
		positions, err := progress.Open(dir)
		if err != nil {
			t.Fatal(err)
		}
		return &Server{progress: positions, account: account, favs: store.NewFavoritesStore(dir)}
	}
	s := reopen()
	h := s.Handler(false)
	const path = "/api/progress?source=a&manga_url=book&version=all"
	const post = "/api/progress"
	requestOwner(t, h, "GET", path, "", nil, 401)
	requestOwner(t, h, "POST", post, "{}", nil, 401)
	a, b := loginTestDevice(t, h), loginTestDevice(t, h)
	if got := requestOwner(t, h, "GET", path, "", b, 200); strings.TrimSpace(got.Body.String()) != `{"current":null}` {
		t.Fatal("没有进度时必须返回 null")
	}
	save := func(device *http.Cookie, base int, op string, page int) progress.Result {
		t.Helper()
		body, err := json.Marshal(map[string]any{
			"base_revision": base, "operation_id": op,
			"position": map[string]any{
				"manga_title": "作品", "manga_url": "book", "source": "a", "chapter_title": "第二章",
				"chapter_url": "ch2", "chapter_index": 1, "version": "all", "manifest": strings.Repeat("a", 64),
				"page": page, "total_pages": 10, "revision": 500, "time": "2099-01-01T00:00:00Z",
			},
		})
		if err != nil {
			t.Fatal(err)
		}
		w := requestOwner(t, h, "POST", post, string(body), device, 200)
		var result progress.Result
		if json.Unmarshal(w.Body.Bytes(), &result) != nil || !strings.Contains(w.Body.String(), `"conflict":`) {
			t.Fatal("写入响应不符合进度契约")
		}
		return result
	}
	a1 := save(a, 0, "from-a", 7)
	if a1.Conflict || a1.Current.Revision != 1 || a1.Current.Page != 7 {
		t.Fatal("初次保存失败")
	}
	if result := save(b, 0, "from-b", 3); !result.Conflict || result.Current != a1.Current {
		t.Fatal("离线写入未返回另一端的最新位置")
	}
	if log := s.favs.GetReadingLog(); len(log) != 1 || log[0] != a1.Current.ReadingLogEntry {
		t.Fatal("冲突污染了旧历史")
	}
	b2 := save(b, 1, "reread", 3)
	if b2.Conflict || b2.Current.Revision != 2 || b2.Current.Page != 3 {
		t.Fatal("无法选择本机重读位置")
	}
	s = reopen()
	h = s.Handler(false)
	var latest struct {
		Current *progress.Position `json:"current"`
	}
	resp := requestOwner(t, h, "GET", path, "", a, 200)
	if json.Unmarshal(resp.Body.Bytes(), &latest) != nil || latest.Current == nil || *latest.Current != b2.Current {
		t.Fatal("重新打开后另一端未读到同步的位置")
	}
	if log := s.favs.GetReadingLog(); len(log) != 1 || log[0] != b2.Current.ReadingLogEntry {
		t.Fatal("旧历史未保留最新进度")
	}
	requestOwner(t, h, "POST", "/api/reading-history/clear", "{}", a, 200)
	if replay := save(b, 1, "reread", 3); replay != b2 || len(s.favs.GetReadingLog()) != 0 {
		t.Fatal("重传重复写入了已清空的历史")
	}
	device, _, ok := account.Lookup(b.Value)
	if !ok {
		t.Fatal("第二端不应提前失效")
	}
	requestOwner(t, h, "POST", "/api/owner/devices/"+device.ID+"/revoke", "{}", a, 200)
	requestOwner(t, h, "GET", path, "", b, 401)
	requestOwner(t, h, "POST", post, "{}", b, 401)
	requestOwner(t, h, "GET", path, "", a, 200)
}

func TestProgressInvalidAndDisabled(t *testing.T) {
	dir := t.TempDir()
	s := &Server{favs: store.NewFavoritesStore(dir)}
	mux := http.NewServeMux()
	s.registerProgress(mux)
	check := func(method, path, body string, want int) {
		t.Helper()
		w := httptest.NewRecorder()
		mux.ServeHTTP(w, httptest.NewRequest(method, path, strings.NewReader(body)))
		if w.Code != want || !strings.Contains(w.Body.String(), `"error":`) {
			t.Fatalf("%s %s：HTTP %d", method, path, w.Code)
		}
	}
	check("GET", "/api/progress", "", 503)
	check("POST", "/api/progress", "{}", 503)
	positions, err := progress.Open(dir)
	if err != nil {
		t.Fatal(err)
	}
	s.progress = positions
	check("GET", "/api/progress?source=a&manga_url=x&version=wrong", "", 400)
	check("GET", "/api/progress?source=a&version=all", "", 400)
	check("POST", "/api/progress", `{"base_revision":0,"position":{}}`, 400)
	check("POST", "/api/progress", `{"base_revision":-1,"operation_id":"bad"}`, 400)
	check("POST", "/api/progress", `{} {}`, 400)
	if len(s.favs.GetReadingLog()) != 0 {
		t.Fatal("错误请求写了历史")
	}
}
