package mobilecore

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"net/url"
	"sync/atomic"
	"testing"
	"time"

	"jovecomic/internal/sources"
)

func TestManifestReusedURLSeparatesEditions(t *testing.T) {
	s, src := newCatalogFixture(t, 1)
	first := fixtureDetail(t, s, true)
	old := first.Chapters[0]
	addOfflineReadChapter(t, s, first.SourceID, first.BookID, old.ID, 0, makeSamplePNG(t, 2, 3))
	m, ok := s.downloader.LoadOfflineChapter(first.BookKey, old.ID)
	if !ok {
		t.Fatal("缺少离线夹具")
	}
	m.ChapterTitle, m.EditionKey, m.ChapterKey = old.Title, old.EditionKey, old.ChapterKey
	baselineCheck(t, writeJSONAtomic(s.downloader.manifestPath(first.BookKey, old.ID), m))
	src.detail.MangaID = "43"
	src.pageURLs = map[string][]string{old.ID: {"https://fixture.invalid/1.png", "https://fixture.invalid/2.png"}}
	latest := fixtureDetail(t, s, true)
	current := latest.Chapters[0]
	if len(latest.Chapters) != 2 || current.Downloaded || current.ChapterKey == old.ChapterKey ||
		!latest.Chapters[1].Missing || !latest.Chapters[1].Downloaded || latest.Chapters[1].ChapterKey != old.ChapterKey {
		t.Fatalf("同址异版混淆：%+v", latest.Chapters)
	}
	mux := http.NewServeMux()
	(&Server{svc: s}).registerRoutes(mux)
	get := func(ch ChapterSummary, status int) ChapterManifest {
		t.Helper()
		q := url.Values{"book": {first.BookID}, "source": {first.SourceID}, "chapter": {ch.ID}, "title": {ch.Title},
			"editionKey": {ch.EditionKey}, "chapterKey": {ch.ChapterKey}}
		rec := httptest.NewRecorder()
		mux.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/v1/chapter/manifest?"+q.Encode(), nil))
		if rec.Code != status {
			t.Fatalf("清单返回 %d，期望 %d", rec.Code, status)
		}
		var result ChapterManifest
		baselineCheck(t, json.Unmarshal(rec.Body.Bytes(), &result))
		if status == http.StatusOK && (ch.EditionKey != result.EditionKey || ch.ChapterKey != result.ChapterKey) {
			t.Fatal("清单没有返回经核对的目标双键")
		}
		return result
	}
	if actual := get(current, 200); actual.Offline || len(actual.Pages) != 2 {
		t.Fatal("新版本误用了旧副本")
	}
	get(ChapterSummary{ID: old.ID, Title: old.Title}, 409)
	get(ChapterSummary{ID: old.ID, EditionKey: old.EditionKey}, 400)
	get(ChapterSummary{ID: old.ID, EditionKey: current.EditionKey, ChapterKey: old.ChapterKey}, 400)
	unknown := old
	bindChapter(first.BookKey, "unknown", &unknown)
	get(unknown, 409)
	_, err := s.store.SetSourceEnabled(first.SourceID, false)
	baselineCheck(t, err)
	get(current, 502)
	if actual := get(old, 200); !actual.Offline || len(actual.Pages) != 1 {
		t.Fatal("禁源后无法读旧版")
	}
	a := ReadingAnchor{SourceID: first.SourceID, BookID: first.BookID, BookKey: first.BookKey, ChapterID: old.ID,
		ChapterTitle: old.Title, ImageID: m.Pages[0].ImageID, TotalInChapter: 1, RelativeOffset: .62}
	for _, tc := range []struct {
		ch  ChapterSummary
		hit bool
	}{{ChapterSummary{}, false}, {current, false}, {old, true}} {
		a.EditionKey, a.ChapterKey = tc.ch.EditionKey, tc.ch.ChapterKey
		baselineCheck(t, s.store.SaveProgress(a, first.Title, "", ""))
		d, ok := s.OfflineDetail(first.SourceID, first.BookID, old.ID)
		if ok != tc.hit || ok && (d.Anchor.ChapterKey != old.ChapterKey || d.Anchor.RelativeOffset != .62) {
			t.Fatalf("同址续读：命中 %t，期望 %t", ok, tc.hit)
		}
	}
}

func TestBookHTTPStorageError(t *testing.T) {
	s, src := newCatalogFixture(t, 1)
	src.fail = true
	old := MangaDetail{SourceID: "fixture", BookID: "book", BookKey: BookKey("fixture", "book"), Title: "旧目录",
		Chapters: []ChapterSummary{{ID: "c1"}}}
	baselineCheck(t, s.store.SaveBookMeta(old))
	mux := http.NewServeMux()
	(&Server{svc: s}).registerRoutes(mux)
	for _, path := range []string{"/v1/detail?source=fixture&id=book", "/v1/chapter/manifest?source=fixture&book=book&chapter=c1"} {
		rec := httptest.NewRecorder()
		mux.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, path, nil))
		var body map[string]string
		baselineCheck(t, json.Unmarshal(rec.Body.Bytes(), &body))
		if rec.Code != http.StatusInternalServerError || body["code"] != "STORAGE_ERROR" || body["error"] != errLibraryStorage.Error() {
			t.Fatalf("%s 未识别包装后的本机错误：%d %v", path, rec.Code, body)
		}
	}
}

func TestManifestLegacyAnchorCannotClaimOnlyNewCopy(t *testing.T) {
	s, src := newCatalogFixture(t, 1)
	old := fixtureDetail(t, s, true)
	a := ReadingAnchor{SourceID: old.SourceID, BookID: old.BookID, BookKey: old.BookKey, ChapterID: old.Chapters[0].ID,
		ChapterTitle: old.Chapters[0].Title, ImageID: "p001", TotalInChapter: 1, RelativeOffset: .62}
	baselineCheck(t, s.store.SaveProgress(a, old.Title, "", ""))
	src.detail.MangaID = "new"
	ch := fixtureDetail(t, s, true).Chapters[0]
	addOfflineReadChapter(t, s, old.SourceID, old.BookID, ch.ID, 0, makeSamplePNG(t, 3, 4))
	m, ok := s.downloader.LoadOfflineChapter(old.BookKey, ch.ID)
	if !ok {
		t.Fatal("缺少新版副本夹具")
	}
	m.ChapterTitle, m.EditionKey, m.ChapterKey = ch.Title, ch.EditionKey, ch.ChapterKey
	baselineCheck(t, writeJSONAtomic(s.downloader.manifestPath(old.BookKey, ch.ID), m))
	d := fixtureDetail(t, s, false)
	if len(d.Chapters) != 1 || !d.Chapters[0].Downloaded || d.Anchor == nil || d.Anchor.ChapterKey != "" {
		t.Fatal("应保留无键旧位置和唯一可手选的新版副本")
	}
	if _, ok := s.OfflineDetail(old.SourceID, old.BookID, ch.ID); ok {
		t.Fatal("同名同页号的唯一新版副本不能证明旧位置属于它")
	}
	if manifest, err := s.chapterManifest(t.Context(), old.SourceID, old.BookID, ch); err != nil || !manifest.Offline {
		t.Fatal("用户明确选择新版时仍可离线阅读")
	}
}

func TestManifestLegacyRequestUsesCurrentDirectory(t *testing.T) {
	s, src := newCatalogFixture(t, 1)
	src.pageURLs = map[string][]string{"c1": {guardMedia}}
	var previous string
	for i, id := range []string{"42", "43"} {
		src.detail.MangaID = id
		d := fixtureDetail(t, s, true)
		ch := d.Chapters[0]
		image := makeSamplePNG(t, 2+i, 3)
		guardImages(s, src.stubSource, image)
		for _, get := range []func(context.Context, string, string, string, string) (ChapterManifest, error){s.GetChapterManifest, s.FetchLiveChapterManifest} {
			m, err := get(t.Context(), d.SourceID, d.BookID, ch.ID, ch.Title)
			baselineCheck(t, err)
			if m.ChapterKey != ch.ChapterKey || m.EditionKey != ch.EditionKey || len(m.Pages) != 1 {
				t.Error("无键请求未按当前目录解析真实版本")
			}
			data, _, err := s.FetchImageByToken(t.Context(), m.Pages[0].ImageToken)
			if err != nil || !bytes.Equal(data, image) || i > 0 && previous == m.Pages[0].ImageToken {
				t.Fatal("无键入口在换版后复用了同址旧图片")
			}
			if i == 0 {
				previous = m.Pages[0].ImageToken
			}
		}
	}
}

func TestManifestImageScope(t *testing.T) {
	s, src := newCatalogFixture(t, 1)
	images := [][]byte{makeSamplePNG(t, 2, 3), makeSamplePNG(t, 4, 5), makeSamplePNG(t, 6, 7)}
	var hits atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		i := hits.Add(1) - 1
		if int(i) >= len(images) {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		w.Header().Set("Content-Type", "image/png")
		_, _ = w.Write(images[i])
	}))
	defer server.Close()
	src.pageURLs = map[string][]string{"c1": {server.URL + "/p1.png"}}
	read := func(want int) string {
		t.Helper()
		d := fixtureDetail(t, s, true)
		m, err := s.chapterManifest(t.Context(), d.SourceID, d.BookID, d.Chapters[0])
		baselineCheck(t, err)
		token := m.Pages[0].ImageToken
		data, _, err := s.FetchImageByToken(t.Context(), token)
		baselineCheck(t, err)
		if !bytes.Equal(data, images[want]) || hits.Load() != int32(want+1) {
			t.Fatalf("第 %d 份清单命中了错误缓存，请求次数 %d", want+1, hits.Load())
		}
		return token
	}
	first := read(0)
	if first != read(0) {
		t.Fatal("同一清单不能稳定复用图片")
	}
	src.detail.MangaID = "new"
	second := read(1)
	// 清空内存夹具后，同版换清单也不能按相同首图地址命中旧磁盘缓存。
	s.memCacheMu.Lock()
	clear(s.memCache)
	s.memCacheMu.Unlock()
	src.pageURLs["c1"] = append(src.pageURLs["c1"], server.URL+"/p2.png")
	third := read(2)
	if first == second || second == third {
		t.Fatal("同址异版或不同清单共用了图片句柄")
	}
}

func TestManifestOfflineHandleCannotFollowReplacement(t *testing.T) {
	s, src := newCatalogFixture(t, 1)
	publish := func(image []byte) string {
		t.Helper()
		d := fixtureDetail(t, s, true)
		ch := d.Chapters[0]
		addOfflineReadChapter(t, s, d.SourceID, d.BookID, ch.ID, 0, image)
		off, ok := s.downloader.LoadOfflineChapter(d.BookKey, ch.ID)
		if !ok {
			t.Fatal("离线夹具未发布")
		}
		off.ChapterTitle, off.EditionKey, off.ChapterKey = ch.Title, ch.EditionKey, ch.ChapterKey
		baselineCheck(t, writeJSONAtomic(s.downloader.manifestPath(d.BookKey, ch.ID), off))
		m, err := s.chapterManifest(t.Context(), d.SourceID, d.BookID, ch)
		baselineCheck(t, err)
		token := m.Pages[0].ImageToken
		data, _, err := s.FetchImageByToken(t.Context(), token)
		if err != nil || !m.Offline || !bytes.Equal(image, data) {
			t.Fatal("新签发的离线句柄应能读到原图")
		}
		return token
	}
	old := publish(makeSamplePNG(t, 2, 3))
	src.detail.MangaID = "new"
	current := publish(makeSamplePNG(t, 4, 5))
	if data, _, err := s.FetchImageByToken(t.Context(), old); err == nil || len(data) != 0 || old == current {
		t.Fatal("旧离线句柄读到了同名文件的另一版本")
	}
}

func TestManifestRejectsRetiredKeyWithoutCopy(t *testing.T) {
	s, src := newCatalogFixture(t, 1)
	d := fixtureDetail(t, s, true)
	old := d.Chapters[0]
	baselineCheck(t, s.changeChapters(catalogCommand(d, "bookmark", old)))
	src.detail.MangaID = "changed"
	next := fixtureDetail(t, s, true)
	if len(next.Chapters) != 2 || !next.Chapters[1].Missing || !next.Chapters[1].Bookmarked {
		t.Fatal("旧书签被转移或丢失")
	}
	if _, err := s.chapterManifest(t.Context(), d.SourceID, d.BookID, old); !errors.Is(err, errLibraryConflict) {
		t.Fatal("失效目标仍可回源")
	}
}

// 模拟不及时响应取消的来源，不使用真实网络。
type lateChapterSource struct {
	*stubSource
	started chan context.Context
	release chan struct{}
}

func (s *lateChapterSource) GetChapterImages(ctx context.Context, id string) ([]string, error) {
	s.started <- ctx
	<-s.release
	return []string{"https://fixture.invalid/late.png"}, nil
}

func TestManifestRejectsLateDirectoryChange(t *testing.T) {
	for _, entry := range []string{"reader", "live"} {
		for _, initial := range []string{"existing", "absent"} {
			t.Run(entry+"/"+initial, func(t *testing.T) {
				s, src := newCatalogFixture(t, 1)
				late := &lateChapterSource{src.stubSource, make(chan context.Context, 1), make(chan struct{})}
				s.generalMap[src.name] = late
				if initial == "existing" {
					fixtureDetail(t, s, true)
				}
				get := s.GetChapterManifest
				if entry == "live" {
					get = s.FetchLiveChapterManifest
				}
				result := make(chan error, 1)
				go func() {
					_, err := get(t.Context(), src.name, "book", "c1", "第 1 话")
					result <- err
				}()
				// 同一章地址不变；在旧请求返回前发布另一版本或首次发布有键目录。
				func() {
					defer close(late.release)
					select {
					case <-late.started:
						src.detail.MangaID = "43"
						fixtureDetail(t, s, true)
					case <-time.After(2 * time.Second):
						t.Fatal("在线清单未启动")
					}
				}()
				if err := <-result; !errors.Is(err, errLibraryConflict) {
					t.Fatalf("迟到清单未被拒绝：%v", err)
				}
			})
		}
	}
}

func TestManifestDisableThenReenableDiscardsLatePages(t *testing.T) {
	src := &lateChapterSource{&stubSource{name: "fixture"}, make(chan context.Context, 1), make(chan struct{})}
	s, err := NewService(ServiceOptions{DataDir: t.TempDir(), GeneralSources: []sources.Source{src}})
	baselineCheck(t, err)
	defer s.Close()
	result := make(chan error, 1)
	go func() { _, err := s.GetChapterManifest(t.Context(), src.name, "book", "chapter", ""); result <- err }()
	select {
	case ctx := <-src.started:
		_, err = s.store.SetSourceEnabled(src.name, false)
		if err != nil || ctx.Err() == nil {
			t.Error("禁源没有取消在线清单")
		}
		_, err = s.store.SetSourceEnabled(src.name, true)
		if err != nil {
			t.Error(err)
		}
	case <-time.After(2 * time.Second):
		t.Error("清单未启动")
	}
	close(src.release)
	if err := <-result; !errors.Is(err, context.Canceled) {
		t.Fatalf("接受了旧会话清单：%v", err)
	}
}
