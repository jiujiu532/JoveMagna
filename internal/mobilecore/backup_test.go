package mobilecore

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"maps"
	"net/http"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"
	"time"

	"jovecomic/internal/sources"
)

func snapshotDirFiles(t *testing.T, root string) map[string]string {
	t.Helper()
	snap := make(map[string]string)
	err := filepath.WalkDir(root, func(p string, d os.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() {
			return nil
		}
		rel, rErr := filepath.Rel(root, p)
		if rErr != nil {
			return rErr
		}
		data, fErr := os.ReadFile(p)
		if fErr != nil {
			return fErr
		}
		sum := sha256.Sum256(data)
		snap[filepath.ToSlash(rel)] = hex.EncodeToString(sum[:])
		return nil
	})
	baselineCheck(t, err)
	return snap
}

func TestBackupExportStripsProxyAndRuntimeFields(t *testing.T) {
	root := t.TempDir()
	src := &stubSource{name: "localsrc"}
	srv, err := StartServer(ServiceOptions{
		DataDir:        root,
		GeneralSources: []sources.Source{src},
	})
	baselineCheck(t, err)
	defer srv.Stop()
	_, err = srv.Service().SetSourceEnabled(JMSourceID, false)
	baselineCheck(t, err)

	// 配置含私密代理的设置。
	cfg := srv.Service().Store().Settings()
	cfg.ThemeMode = "amoled"
	cfg.ProxyMode = "socks5"
	cfg.ProxyHost = "10.20.30.40"
	cfg.ProxyPort = 10808
	cfg.ShelfCategories = []string{"默认", "收藏夹"}
	_, err = srv.Service().UpdateSettings(cfg)
	baselineCheck(t, err)

	// 准备一本有真实离线章节、读标/书签、v2 进度锚点、时间线及搜索历史的在架书。
	bookKey := BookKey(src.name, "exp1")
	detail := MangaDetail{
		SourceID:    src.name,
		BookID:      "exp1",
		BookKey:     bookKey,
		Title:       "导出测试书",
		CoverURL:    "http://example.com/exp1.jpg",
		DefaultMode: "webtoon",
		Chapters: []ChapterSummary{
			{ID: "c1", Index: 0, Title: "第1话"},
			{ID: "c2", Index: 1, Title: "第2话"},
		},
	}
	bindChapters(bookKey, "source:exp1", detail.Chapters)
	baselineCheck(t, srv.Service().Store().SaveBookMeta(detail))
	baselineCheck(t, srv.Service().Store().UpsertShelf(ShelfEntry{
		BookKey:   bookKey,
		SourceID:  src.name,
		BookID:    "exp1",
		Title:     "导出测试书",
		CoverURL:  detail.CoverURL,
		Category:  "收藏夹",
		Following: true,
	}))
	readerTestCopy(t, srv.Service(), detail, 0)

	proj, err := srv.Service().cachedCatalog(src.name, "exp1")
	baselineCheck(t, err)
	baselineCheck(t, srv.Service().changeChapters(catalogCommand(proj, "bookmark", proj.Chapters[0])))

	proj, err = srv.Service().cachedCatalog(src.name, "exp1")
	baselineCheck(t, err)
	r := readerTestStart(t, srv.Service(), readerTestOpen(proj, 0, 1))
	readerTestServe(t, srv.Service(), r, 0)
	baselineCheck(t, srv.Service().commitReader(readerTestCommit(r, 0, 1)))
	srv.Service().closeReader(r.ReaderID)

	_, err = srv.Service().Store().MutateSearchHistory("record", "测试搜索词", "search", src.name)
	baselineCheck(t, err)

	// 通过回环 GET /v1/backup/export 导出备份。
	raw := doLoopbackJSON(t, srv, http.MethodGet, "/v1/backup/export", nil, http.StatusOK, nil)
	if bytes.Contains(raw, []byte("10.20.30.40")) || bytes.Contains(raw, []byte("10808")) || bytes.Contains(raw, []byte("socks5")) {
		t.Fatalf("导出的备份字节泄露了代理私密信息: %s", string(raw))
	}

	var doc backupDocument
	baselineCheck(t, json.Unmarshal(raw, &doc))
	if doc.Format != "jovecomic.backup" || doc.SchemaVersion != 1 || doc.Settings == nil {
		t.Fatalf("备份头部结构异常: %+v", doc)
	}
	if doc.Settings.ProxyMode != "none" || doc.Settings.ProxyHost != "" || doc.Settings.ProxyPort != 0 || doc.Settings.ThemeMode != "amoled" {
		t.Fatalf("备份设置未正确脱敏或丢失非私密偏好: %+v", doc.Settings)
	}
	if len(doc.Shelf) != 1 || doc.Shelf[0].DownloadedChapters != 0 || doc.Shelf[0].Anchor != nil || doc.Shelf[0].UnreadCount != nil {
		t.Fatalf("备份书架未清空运行期派生字段: %+v", doc.Shelf)
	}
	if len(doc.Progress) != 1 || doc.Progress[0].SchemaVersion != 2 || len(doc.ChapterMarks) != 1 ||
		len(doc.HistoryTimeline) != 1 || len(doc.SearchHistory) != 1 {
		t.Fatalf("导出各域条目缺失: progress=%d marks=%d hist=%d search=%d",
			len(doc.Progress), len(doc.ChapterMarks), len(doc.HistoryTimeline), len(doc.SearchHistory))
	}

	// 确认导出未破坏本机原有代理配置。
	currentCfg := srv.Service().Store().Settings()
	if currentCfg.ProxyMode != "socks5" || currentCfg.ProxyHost != "10.20.30.40" || currentCfg.ProxyPort != 10808 {
		t.Fatalf("导出操作篡改了本机原代理配置: %+v", currentCfg)
	}
}

func TestBackupRejectsInvalidPayloadsTamperedDigestAndActiveReader(t *testing.T) {
	root := t.TempDir()
	src := &stubSource{name: "localsrc"}
	srv, err := StartServer(ServiceOptions{
		DataDir:        root,
		GeneralSources: []sources.Source{src},
	})
	baselineCheck(t, err)
	defer srv.Stop()
	_, err = srv.Service().SetSourceEnabled(JMSourceID, false)
	baselineCheck(t, err)

	bookKey := BookKey(src.name, "b1")
	d := MangaDetail{
		SourceID:    src.name,
		BookID:      "b1",
		BookKey:     bookKey,
		Title:       "基线作品",
		DefaultMode: "webtoon",
		Chapters:    []ChapterSummary{{ID: "c1", Index: 0, Title: "第1话"}},
	}
	bindChapters(bookKey, "source:b1", d.Chapters)
	baselineCheck(t, srv.Service().Store().SaveBookMeta(d))
	baselineCheck(t, srv.Service().Store().UpsertShelf(ShelfEntry{
		BookKey:  bookKey,
		SourceID: src.name,
		BookID:   "b1",
		Title:    "基线作品",
	}))
	readerTestCopy(t, srv.Service(), d, 0)

	beforeSnap := snapshotDirFiles(t, root)

	invalidPayloads := []struct {
		name string
		raw  string
	}{
		{"空对象", `{}`},
		{"损坏JSON", `{"format":"jovecomic.backup"`},
		{"尾随内容", `{"format":"jovecomic.backup","schemaVersion":1}{}`},
		{"未知顶层字段", `{"format":"jovecomic.backup","schemaVersion":1,"evil":123}`},
		{"错误format", `{"format":"mihon.backup","schemaVersion":1}`},
		{"错误schemaVersion", `{"format":"jovecomic.backup","schemaVersion":2}`},
		{"零schemaVersion", `{"format":"jovecomic.backup","schemaVersion":0}`},
		{"非法BookKey身份矛盾", `{"format":"jovecomic.backup","schemaVersion":1,"shelf":[{"bookKey":"localsrc::wrong","sourceId":"localsrc","bookId":"b1","title":"X"}]}`},
		{"重复书架BookKey", `{"format":"jovecomic.backup","schemaVersion":1,"shelf":[{"bookKey":"localsrc::b1","sourceId":"localsrc","bookId":"b1","title":"X"},{"bookKey":"localsrc::b1","sourceId":"localsrc","bookId":"b1","title":"Y"}]}`},
		{"未知高版本锚点", `{"format":"jovecomic.backup","schemaVersion":1,"progress":[{"schemaVersion":3,"bookKey":"localsrc::b1","sourceId":"localsrc","bookId":"b1","chapterId":"c1","imageIndex":0,"totalInChapter":1,"relativeOffset":0.5,"viewportAnchor":0.5}]}`},
		{"越界偏移锚点", `{"format":"jovecomic.backup","schemaVersion":1,"progress":[{"schemaVersion":1,"bookKey":"localsrc::b1","sourceId":"localsrc","bookId":"b1","chapterId":"c1","imageIndex":0,"totalInChapter":1,"relativeOffset":1.5,"viewportAnchor":0.5}]}`},
		{"伪造章节双键", `{"format":"jovecomic.backup","schemaVersion":1,"chapterMarks":[{"bookKey":"localsrc::b1","revision":2,"entries":{"badkey":{"id":"c1","editionKey":"ed","chapterKey":"badkey","readState":"read"}}}]}`},
	}

	for _, tc := range invalidPayloads {
		t.Run(tc.name, func(t *testing.T) {
			doLoopbackJSON(t, srv, http.MethodPost, "/v1/backup/preview", tc.raw, http.StatusBadRequest, nil)
		})
	}

	// 验证合法预览后伪造 digest / 错误 previewId / 非法 mode 均被拒绝。
	validRaw, err := srv.Service().ExportBackup()
	baselineCheck(t, err)
	var preview BackupPreview
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/backup/preview", validRaw, http.StatusOK, &preview)
	if len(preview.Digest) != 64 || preview.PreviewID == "" {
		t.Fatalf("预览生成的确认凭证异常: %+v", preview)
	}

	doLoopbackJSON(t, srv, http.MethodPost, "/v1/backup/apply", BackupApplyRequest{
		PreviewID: preview.PreviewID,
		Digest:    strings.Repeat("0", 64), // 伪造 digest
		Mode:      "merge",
	}, http.StatusBadRequest, nil)

	doLoopbackJSON(t, srv, http.MethodPost, "/v1/backup/apply", BackupApplyRequest{
		PreviewID: "non-existent-preview-id",
		Digest:    preview.Digest,
		Mode:      "merge",
	}, http.StatusBadRequest, nil)

	doLoopbackJSON(t, srv, http.MethodPost, "/v1/backup/apply", BackupApplyRequest{
		PreviewID: preview.PreviewID,
		Digest:    preview.Digest,
		Mode:      "wipe_all",
	}, http.StatusBadRequest, nil)

	// 验证所有预览与被拒请求对磁盘保持 0 改动！
	afterInvalidSnap := snapshotDirFiles(t, root)
	if !maps.Equal(beforeSnap, afterInvalidSnap) {
		t.Fatalf("预览或非法恢复请求产生了磁盘写入!\nbefore=%v\nafter=%v", beforeSnap, afterInvalidSnap)
	}

	// 验证活跃阅读器占用目标书时 ApplyBackup 返回 409 REVISION_CONFLICT 且 0 磁盘改动。
	proj, err := srv.Service().cachedCatalog(src.name, "b1")
	baselineCheck(t, err)
	activeReader := readerTestStart(t, srv.Service(), readerTestOpen(proj, 0, 1))
	beforeActiveSnap := snapshotDirFiles(t, root)

	var conflictResp struct {
		Code string `json:"code"`
	}
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/backup/apply", BackupApplyRequest{
		PreviewID: preview.PreviewID,
		Digest:    preview.Digest,
		Mode:      "merge",
	}, http.StatusConflict, &conflictResp)
	if conflictResp.Code != "REVISION_CONFLICT" {
		t.Fatalf("活跃阅读会话冲突错误码不符: %+v", conflictResp)
	}
	if !maps.Equal(beforeActiveSnap, snapshotDirFiles(t, root)) {
		t.Fatal("活跃阅读会话冲突拒绝时产生了半截磁盘改动")
	}
	srv.Service().closeReader(activeReader.ReaderID)

	// 验证预览缓存上限为最近 4 份：连续新增 4 份预览后，最早的 preview.PreviewID 应被淘汰。
	for i := 0; i < 4; i++ {
		var p BackupPreview
		doLoopbackJSON(t, srv, http.MethodPost, "/v1/backup/preview", validRaw, http.StatusOK, &p)
	}
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/backup/apply", BackupApplyRequest{
		PreviewID: preview.PreviewID,
		Digest:    preview.Digest,
		Mode:      "merge",
	}, http.StatusBadRequest, nil)
}

type backupFixtureEnv struct {
	root           string
	srv            *Server
	src            *stubSource
	localOnlyBook  MangaDetail
	conflictBook   MangaDetail
	v2GuardBook    MangaDetail
	localV2Anchor  ReadingAnchor
	guardV2Anchor  ReadingAnchor
	backupPayload  []byte
	offlinePngPath string
}

func setupBackupDualModeEnv(t *testing.T) *backupFixtureEnv {
	t.Helper()
	root := t.TempDir()
	src := &stubSource{name: "knownsrc"}
	srv, err := StartServer(ServiceOptions{
		DataDir:        root,
		GeneralSources: []sources.Source{src},
	})
	baselineCheck(t, err)
	t.Cleanup(srv.Stop)
	_, err = srv.Service().SetSourceEnabled(JMSourceID, false)
	baselineCheck(t, err)

	// 1. 设置本机代理与自定义深色主题、分类。
	cfg := srv.Service().Store().Settings()
	cfg.ThemeMode = "dark"
	cfg.ReaderBg = "auto" // 保持默认，验证 merge 会采纳备份非默认值 "paper"
	cfg.ProxyMode = "http"
	cfg.ProxyHost = "127.0.0.1"
	cfg.ProxyPort = 7890
	cfg.ShelfCategories = []string{"默认", "追更中", "私藏"}
	_, err = srv.Service().UpdateSettings(cfg)
	baselineCheck(t, err)

	// 2. 本机独有书 localOnlyBook（带 1 章真实完好离线漫画文件 + 独有书签）。
	localOnlyKey := BookKey(src.name, "only_local")
	localOnlyBook := MangaDetail{
		SourceID:    src.name,
		BookID:      "only_local",
		BookKey:     localOnlyKey,
		Title:       "本机独有藏书",
		CoverURL:    "http://example.com/local.jpg",
		DefaultMode: "webtoon",
		Chapters:    []ChapterSummary{{ID: "lc1", Index: 0, Title: "独有第1话"}},
	}
	bindChapters(localOnlyKey, "source:only_local", localOnlyBook.Chapters)
	baselineCheck(t, srv.Service().Store().SaveBookMeta(localOnlyBook))
	baselineCheck(t, srv.Service().Store().UpsertShelf(ShelfEntry{
		BookKey:   localOnlyKey,
		SourceID:  src.name,
		BookID:    "only_local",
		Title:     localOnlyBook.Title,
		Category:  "私藏",
		AddedAtMs: 1000,
	}))
	offManifest := readerTestCopy(t, srv.Service(), localOnlyBook, 0)
	offlinePngPath := filepath.Join(srv.Service().Downloader().chapterDir(localOnlyKey, "lc1"), offManifest.Pages[0].FileName)
	srv.Service().Downloader().ReverifyOfflineIndex()

	projLocal, err := srv.Service().cachedCatalog(src.name, "only_local")
	baselineCheck(t, err)
	baselineCheck(t, srv.Service().changeChapters(catalogCommand(projLocal, "bookmark", projLocal.Chapters[0])))

	// 3. 冲突书 conflictBook（本机分类"追更中"+Following=true，本机较新 v2 锚点，本机无离线文件，含读标与独有章节标记）。
	conflictKey := BookKey(src.name, "conflict_b")
	conflictBook := MangaDetail{
		SourceID:    src.name,
		BookID:      "conflict_b",
		BookKey:     conflictKey,
		Title:       "冲突测试漫画",
		CoverURL:    "http://example.com/conflict.jpg",
		DefaultMode: "webtoon",
		Chapters: []ChapterSummary{
			{ID: "ch1", Index: 0, Title: "第1话"},
			{ID: "ch2", Index: 1, Title: "第2话"},
			{ID: "ch3", Index: 2, Title: "第3话"},
			{ID: "ch_local_only", Index: 3, Title: "番外篇"},
		},
	}
	bindChapters(conflictKey, "source:conflict_b", conflictBook.Chapters)
	baselineCheck(t, srv.Service().Store().SaveBookMeta(conflictBook))
	baselineCheck(t, srv.Service().Store().UpsertShelf(ShelfEntry{
		BookKey:   conflictKey,
		SourceID:  src.name,
		BookID:    "conflict_b",
		Title:     conflictBook.Title,
		Category:  "追更中",
		AddedAtMs: 2000,
	}))
	// 开启 conflictBook 的 Following = true。
	var sumSnap librarySnapshot
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/library/summary", nil, http.StatusOK, &sumSnap)
	followTrue := true
	baselineCheck(t, srv.Service().libraryBatch(libraryCommand{
		OperationID:  "enable-follow-1",
		Action:       "follow",
		BaseRevision: sumSnap.Revision,
		BookKeys:     []string{conflictKey},
		Following:    &followTrue,
	}))

	// 为 conflictBook 设置章节标记：
	// ch1: read, bookmarked=false
	// ch2: inProgress (经 autoProgress 或先写 marks), bookmarked=true
	// ch_local_only: read, bookmarked=true
	localMarks := chapterMarks{
		SchemaVersion: 1,
		BookKey:       conflictKey,
		Revision:      5,
		Entries: map[string]ChapterSummary{
			conflictBook.Chapters[0].ChapterKey: {
				ID:           "ch1",
				Index:        0,
				Title:        "第1话",
				EditionKey:   conflictBook.Chapters[0].EditionKey,
				ChapterKey:   conflictBook.Chapters[0].ChapterKey,
				ReadState:    "read",
				Bookmarked:   false,
				MarkRevision: 2,
			},
			conflictBook.Chapters[1].ChapterKey: {
				ID:           "ch2",
				Index:        1,
				Title:        "第2话",
				EditionKey:   conflictBook.Chapters[1].EditionKey,
				ChapterKey:   conflictBook.Chapters[1].ChapterKey,
				ReadState:    "inProgress",
				Bookmarked:   true,
				MarkRevision: 3,
			},
			conflictBook.Chapters[3].ChapterKey: {
				ID:           "ch_local_only",
				Index:        3,
				Title:        "番外篇",
				EditionKey:   conflictBook.Chapters[3].EditionKey,
				ChapterKey:   conflictBook.Chapters[3].ChapterKey,
				ReadState:    "read",
				Bookmarked:   true,
				MarkRevision: 4,
			},
		},
	}
	baselineCheck(t, writeJSONAtomic(srv.Service().marksPath(conflictKey), localMarks))

	// 为 conflictBook 写入本机较新 v2 精确锚点（UpdatedAtMs = 8000），另设 v2GuardBook 测试备份时间戳虽更新但为旧 v1 的防降级保护！
	localV2Anchor := ReadingAnchor{
		ManifestRevision: "rev-v2-verified",
		SchemaVersion:    2,
		BookKey:          conflictKey,
		SourceID:         src.name,
		BookID:           "conflict_b",
		ChapterID:        "ch2",
		ChapterTitle:     "第2话",
		EditionKey:       conflictBook.Chapters[1].EditionKey,
		ChapterKey:       conflictBook.Chapters[1].ChapterKey,
		ImageID:          "p002",
		ImageIndex:       1,
		TotalInChapter:   10,
		RelativeOffset:   0.75,
		ViewportAnchor:   0.5,
		ReadingMode:      "webtoon",
		Direction:        "vertical",
		UpdatedAtMs:      8000,
	}
	v2GuardKey := BookKey(src.name, "v2_guard")
	v2GuardBook := MangaDetail{
		SourceID: src.name,
		BookID:   "v2_guard",
		BookKey:  v2GuardKey,
		Title:    "防降级测试书",
		Chapters: []ChapterSummary{{ID: "gc1", Index: 0, Title: "第1话"}},
	}
	bindChapters(v2GuardKey, "source:v2_guard", v2GuardBook.Chapters)
	guardV2Anchor := ReadingAnchor{
		ManifestRevision: "guard-rev-v2",
		SchemaVersion:    2,
		BookKey:          v2GuardKey,
		SourceID:         src.name,
		BookID:           "v2_guard",
		ChapterID:        "gc1",
		ChapterTitle:     "第1话",
		EditionKey:       v2GuardBook.Chapters[0].EditionKey,
		ChapterKey:       v2GuardBook.Chapters[0].ChapterKey,
		ImageID:          "p003",
		ImageIndex:       2,
		TotalInChapter:   12,
		RelativeOffset:   0.6,
		ViewportAnchor:   0.5,
		ReadingMode:      "webtoon",
		Direction:        "vertical",
		UpdatedAtMs:      4000,
	}
	// 落盘这两个 v2 锚点并通过重加载同步到 Store 内存（或直接加锁同步落盘+内存）。
	srv.Service().Store().mu.Lock()
	baselineCheck(t, writeJSONAtomic(
		filepath.Join(root, "progress", StableHash(conflictKey)+".json"),
		progressRecord{ReadingAnchor: localV2Anchor, Title: conflictBook.Title},
	))
	srv.Service().Store().anchors[conflictKey] = localV2Anchor
	srv.Service().Store().recordTimelineEventLocked(localV2Anchor, conflictBook.Title, conflictBook.CoverURL, "")

	baselineCheck(t, writeJSONAtomic(
		filepath.Join(root, "progress", StableHash(v2GuardKey)+".json"),
		progressRecord{ReadingAnchor: guardV2Anchor, Title: v2GuardBook.Title},
	))
	srv.Service().Store().anchors[v2GuardKey] = guardV2Anchor
	_ = srv.Service().Store().persistHistoryIndexesLocked()
	srv.Service().Store().mu.Unlock()

	_, err = srv.Service().Store().MutateSearchHistory("record", "LocalKeyword", "search", src.name)
	baselineCheck(t, err)

	// 4. 构造复合备份包：
	// - conflictBook：分类 "备份分类"、Following=false、虚假 DownloadedChapters=99、旧版 v1 锚点 (UpdatedAtMs=3000)
	// - v2GuardBook：备份为旧版 v1 锚点但 UpdatedAtMs=9999（时间戳比本机 v2 更新，验证 merge 仍拒绝把 v2 降级为 v1！）
	// - unknownSrc::ghost1：未知来源书目、虚假 DownloadedChapters=99、带 v1 锚点与历史
	// - chapterMarks：ch1(inProgress, bookmarked=true), ch2(read, bookmarked=false), ch3(inProgress, bookmarked=true)
	ghostKey := BookKey("ghost_source", "ghost1")
	backupConflictV1 := ReadingAnchor{
		SchemaVersion:  1,
		BookKey:        conflictKey,
		SourceID:       src.name,
		BookID:         "conflict_b",
		ChapterID:      "ch1",
		ChapterTitle:   "第1话",
		EditionKey:     conflictBook.Chapters[0].EditionKey,
		ChapterKey:     conflictBook.Chapters[0].ChapterKey,
		ImageID:        "p001",
		ImageIndex:     0,
		TotalInChapter: 10,
		RelativeOffset: 0.2,
		ViewportAnchor: 0.5,
		ReadingMode:    "webtoon",
		UpdatedAtMs:    3000,
	}
	backupGuardV1 := ReadingAnchor{
		SchemaVersion:  1,
		BookKey:        v2GuardKey,
		SourceID:       src.name,
		BookID:         "v2_guard",
		ChapterID:      "gc1",
		ChapterTitle:   "第1话",
		ImageIndex:     0,
		TotalInChapter: 12,
		RelativeOffset: 0.1,
		ViewportAnchor: 0.5,
		ReadingMode:    "webtoon",
		UpdatedAtMs:    9999,
	}
	ghostAnchor := ReadingAnchor{
		SchemaVersion:  1,
		BookKey:        ghostKey,
		SourceID:       "ghost_source",
		BookID:         "ghost1",
		ChapterID:      "g_ch1",
		ChapterTitle:   "异界第1话",
		ImageIndex:     3,
		TotalInChapter: 15,
		RelativeOffset: 0.45,
		ViewportAnchor: 0.5,
		ReadingMode:    "webtoon",
		UpdatedAtMs:    6000,
	}

	showInd := true
	backupCfg := AppSettings{}.withDefaults()
	backupCfg.ThemeMode = "amoled"
	backupCfg.ReaderBg = "paper"
	backupCfg.ShowPageIndicator = &showInd
	backupCfg.ShelfCategories = []string{"默认", "备份分类", "异界"}

	doc := backupDocument{
		Format:        "jovecomic.backup",
		SchemaVersion: 1,
		ExportedAtMs:  time.Now().UnixMilli(),
		CoreVersion:   "1.4",
		Settings:      &backupCfg,
		Shelf: []ShelfEntry{
			{
				BookKey:            conflictKey,
				SourceID:           src.name,
				BookID:             "conflict_b",
				Title:              "冲突测试漫画（备份名）",
				Category:           "备份分类",
				AddedAtMs:          1500,
				DownloadedChapters: 99, // 虚假离线数，导入后必须归零！
				Following:          false,
			},
			{
				BookKey:            ghostKey,
				SourceID:           "ghost_source",
				BookID:             "ghost1",
				Title:              "未知源遗留作品",
				Category:           "异界",
				AddedAtMs:          2500,
				DownloadedChapters: 99, // 虚假离线数，导入后必须归零！
				Following:          true,
			},
		},
		Progress: []progressRecord{
			{ReadingAnchor: backupConflictV1, Title: "冲突测试漫画"},
			{ReadingAnchor: backupGuardV1, Title: "防降级测试书"},
			{ReadingAnchor: ghostAnchor, Title: "未知源遗留作品"},
		},
		ChapterMarks: []backupChapterMarks{
			{
				SchemaVersion: 1,
				BookKey:       conflictKey,
				Revision:      12,
				Entries: map[string]ChapterSummary{
					conflictBook.Chapters[0].ChapterKey: {
						ID:           "ch1",
						Index:        0,
						Title:        "第1话",
						EditionKey:   conflictBook.Chapters[0].EditionKey,
						ChapterKey:   conflictBook.Chapters[0].ChapterKey,
						ReadState:    "inProgress",
						Bookmarked:   true,
						MarkRevision: 9,
					},
					conflictBook.Chapters[1].ChapterKey: {
						ID:           "ch2",
						Index:        1,
						Title:        "第2话",
						EditionKey:   conflictBook.Chapters[1].EditionKey,
						ChapterKey:   conflictBook.Chapters[1].ChapterKey,
						ReadState:    "read",
						Bookmarked:   false,
						MarkRevision: 10,
					},
					conflictBook.Chapters[2].ChapterKey: {
						ID:           "ch3",
						Index:        2,
						Title:        "第3话",
						EditionKey:   conflictBook.Chapters[2].EditionKey,
						ChapterKey:   conflictBook.Chapters[2].ChapterKey,
						ReadState:    "inProgress",
						Bookmarked:   true,
						MarkRevision: 11,
					},
				},
			},
		},
		HistoryTimeline: []HistoryEntry{
			{
				EventID:     makeHistoryEventID(ghostAnchor, ghostAnchor.UpdatedAtMs),
				ReadAtMs:    ghostAnchor.UpdatedAtMs,
				BookKey:     ghostKey,
				SourceID:    "ghost_source",
				BookID:      "ghost1",
				Title:       "未知源遗留作品",
				DefaultMode: "webtoon",
				Anchor:      ghostAnchor,
			},
		},
		SearchHistory: []SearchHistoryItem{
			{Query: "localkEyword", Kind: "search", SourceID: src.name, UpdatedAtMs: 500},
			{Query: "BackupTag", Kind: "tag", SourceID: "ghost_source", UpdatedAtMs: 7000},
		},
	}

	payload, err := json.MarshalIndent(doc, "", "  ")
	baselineCheck(t, err)

	return &backupFixtureEnv{
		root:           root,
		srv:            srv,
		src:            src,
		localOnlyBook:  localOnlyBook,
		conflictBook:   conflictBook,
		v2GuardBook:    v2GuardBook,
		localV2Anchor:  localV2Anchor,
		guardV2Anchor:  guardV2Anchor,
		backupPayload:  payload,
		offlinePngPath: offlinePngPath,
	}
}

func TestBackupMergeModePreservesV2AndIdempotent(t *testing.T) {
	env := setupBackupDualModeEnv(t)
	beforePreviewSnap := snapshotDirFiles(t, env.root)

	var preview BackupPreview
	doLoopbackJSON(t, env.srv, http.MethodPost, "/v1/backup/preview", env.backupPayload, http.StatusOK, &preview)

	// 1. 校验预览统计与 0 磁盘改动。
	if !maps.Equal(beforePreviewSnap, snapshotDirFiles(t, env.root)) {
		t.Fatal("PreviewBackup 修改了磁盘文件")
	}
	if preview.ShelfTotal != 2 || preview.ShelfNew != 1 || preview.ShelfConflicts != 1 {
		t.Fatalf("预览书架统计错误: %+v", preview)
	}
	if preview.AnchorsTotal != 3 || preview.AnchorsNewer != 1 || preview.AnchorsConflicts != 2 {
		t.Fatalf("预览锚点统计错误: %+v", preview)
	}
	if preview.MarksBooks != 1 || preview.BookmarksTotal != 2 || !preview.HasSettings ||
		!slices.Equal(preview.UnknownSources, []string{"ghost_source"}) || len(preview.Warnings) == 0 {
		t.Fatalf("预览读标/未知源/警告统计错误: %+v", preview)
	}

	// 2. 第一次执行 merge 恢复。
	applyReq := BackupApplyRequest{
		PreviewID:       preview.PreviewID,
		Digest:          preview.Digest,
		Mode:            "merge",
		IncludeSettings: true,
	}
	var res1 BackupApplyResult
	doLoopbackJSON(t, env.srv, http.MethodPost, "/v1/backup/apply", applyReq, http.StatusOK, &res1)
	if res1.AppliedShelf == 0 || res1.AppliedAnchors != 1 || res1.AppliedMarkBooks != 1 || !res1.AppliedSettings {
		t.Fatalf("首次 merge 恢复结果统计异常: %+v", res1)
	}

	// 校验书架合并结果与离线真实计数重验。
	var sum1 librarySnapshot
	doLoopbackJSON(t, env.srv, http.MethodGet, "/v1/library/summary", nil, http.StatusOK, &sum1)
	if sum1.Total != 3 {
		t.Fatalf("merge 后在架作品数应为 3（含本机独有书与未知来源新书），实际 %d", sum1.Total)
	}
	shelfByKey := make(map[string]ShelfEntry, len(sum1.Items))
	for _, it := range sum1.Items {
		shelfByKey[it.BookKey] = it
	}
	// 本机独有书保留且真实离线章计数为 1，离线文件完好。
	if _, err := os.Stat(env.offlinePngPath); err != nil {
		t.Fatalf("本机真实离线漫画文件丢失: %v", err)
	}
	if lo := shelfByKey[env.localOnlyBook.BookKey]; lo.Category != "私藏" || lo.DownloadedChapters != 1 {
		t.Fatalf("本机独有书或真实离线计数受损: %+v", lo)
	}
	// 冲突书保留本机非默认分类 "追更中" 且 Following = true || false = true，虚假 99 离线章归零！
	if cf := shelfByKey[env.conflictBook.BookKey]; cf.Category != "追更中" || !cf.Following || cf.DownloadedChapters != 0 {
		t.Fatalf("冲突书 merge 分类/追更/离线归零错误: %+v", cf)
	}
	// 未知来源书入架，且虚假 99 离线章归零！
	if gh := shelfByKey["ghost_source::ghost1"]; gh.Category != "异界" || !gh.Following || gh.DownloadedChapters != 0 {
		t.Fatalf("未知来源书入架或虚假离线归零错误: %+v", gh)
	}

	// 校验进度锚点：本机较新 v2 与防降级 v2 均不被备份旧 v1 覆盖，未知来源新锚点正常写入。
	if a, ok := env.srv.Service().Store().GetAnchor(env.conflictBook.BookKey); !ok || *a != env.localV2Anchor {
		t.Fatalf("merge 模式覆盖了本机较新的 v2 锚点: got=%+v", a)
	}
	if a, ok := env.srv.Service().Store().GetAnchor(env.v2GuardBook.BookKey); !ok || *a != env.guardV2Anchor {
		t.Fatalf("merge 模式将本机已核实的 v2 锚点降级成了备份 v1: got=%+v", a)
	}
	if a, ok := env.srv.Service().Store().GetAnchor("ghost_source::ghost1"); !ok || a.RelativeOffset != 0.45 {
		t.Fatalf("新增作品锚点未写入: got=%+v", a)
	}

	// 校验章节读标合并（取更高进度 + 书签并集 + 保留本机独有章节标记 + MarkRevision < Revision 合法性）。
	marks1, err := env.srv.Service().readMarks(env.conflictBook.BookKey)
	baselineCheck(t, err)
	ch0 := marks1.Entries[env.conflictBook.Chapters[0].ChapterKey] // 本机 read+false vs 备份 inProgress+true -> read+true
	ch1 := marks1.Entries[env.conflictBook.Chapters[1].ChapterKey] // 本机 inProgress+true vs 备份 read+false -> read+true
	ch2 := marks1.Entries[env.conflictBook.Chapters[2].ChapterKey] // 新增 inProgress+true
	ch3 := marks1.Entries[env.conflictBook.Chapters[3].ChapterKey] // 本机独有 read+true
	if ch0.ReadState != "read" || !ch0.Bookmarked ||
		ch1.ReadState != "read" || !ch1.Bookmarked ||
		ch2.ReadState != "inProgress" || !ch2.Bookmarked ||
		ch3.ReadState != "read" || !ch3.Bookmarked {
		t.Fatalf("merge 模式章节读标或书签合并错误: ch0=%+v ch1=%+v ch2=%+v ch3=%+v", ch0, ch1, ch2, ch3)
	}

	// 校验设置合并：本机代理 100% 保留，本机非默认 ThemeMode="dark" 保留，默认 ReaderBg 升级为 "paper"，分类取保序并集。
	cfg1 := env.srv.Service().Store().Settings()
	if cfg1.ProxyMode != "http" || cfg1.ProxyHost != "127.0.0.1" || cfg1.ProxyPort != 7890 {
		t.Fatalf("恢复备份破坏了本机代理设置: %+v", cfg1)
	}
	if cfg1.ThemeMode != "dark" || cfg1.ReaderBg != "paper" ||
		!slices.Equal(cfg1.ShelfCategories, []string{"默认", "追更中", "私藏", "备份分类", "异界"}) {
		t.Fatalf("merge 模式设置合并异常: %+v", cfg1)
	}

	// 记录第一次恢复后的全部快照与修订号。
	snapAfterFirst := snapshotDirFiles(t, env.root)
	histAfterFirst := env.srv.Service().Store().ListHistory()
	searchAfterFirst := env.srv.Service().Store().ListSearchHistory()

	// 3. 紧接第二次执行完全相同的 ApplyBackup，验证 100% 幂等（数量、内容、修订号、磁盘文件均稳定不变）。
	var res2 BackupApplyResult
	doLoopbackJSON(t, env.srv, http.MethodPost, "/v1/backup/apply", applyReq, http.StatusOK, &res2)
	if res2 != (BackupApplyResult{}) {
		t.Fatalf("重复执行 merge 恢复未保持零变更幂等: %+v", res2)
	}

	var sum2 librarySnapshot
	doLoopbackJSON(t, env.srv, http.MethodGet, "/v1/library/summary", nil, http.StatusOK, &sum2)
	marks2, err := env.srv.Service().readMarks(env.conflictBook.BookKey)
	baselineCheck(t, err)
	cfg2 := env.srv.Service().Store().Settings()

	if sum2.Revision != sum1.Revision || marks2.Revision != marks1.Revision || cfg2.Revision != cfg1.Revision {
		t.Fatalf("重复导入导致修订号自增漂移: shelfRev(%s vs %s) marksRev(%d vs %d) settingsRev(%d vs %d)",
			sum1.Revision, sum2.Revision, marks1.Revision, marks2.Revision, cfg1.Revision, cfg2.Revision)
	}
	if !reflect.DeepEqual(histAfterFirst, env.srv.Service().Store().ListHistory()) ||
		!reflect.DeepEqual(searchAfterFirst, env.srv.Service().Store().ListSearchHistory()) ||
		!maps.Equal(snapAfterFirst, snapshotDirFiles(t, env.root)) {
		t.Fatal("重复导入改变了时间线、搜索历史或磁盘文件字节")
	}
}

func TestBackupPreferBackupOverridesConflictsPreservesLocalExclusivesAndIdempotent(t *testing.T) {
	env := setupBackupDualModeEnv(t)

	// 额外写入一本未知高版本 SchemaVersion=3 受保护进度记录，验证即使在 prefer_backup 下也不破坏高版本原件。
	protectedKey := BookKey(env.src.name, "future_v3")
	futurePath := filepath.Join(env.root, "progress", StableHash(protectedKey)+".json")
	futureBytes := []byte(`{"schemaVersion":3,"bookKey":"knownsrc::future_v3","sourceId":"knownsrc","bookId":"future_v3","chapterId":"fc1","imageIndex":1,"totalInChapter":5,"relativeOffset":0.3,"viewportAnchor":0.5,"updatedAtMs":12345}`)
	baselineCheck(t, os.WriteFile(futurePath, futureBytes, 0o600))
	env.srv.Service().Store().mu.Lock()
	env.srv.Service().Store().anchors[protectedKey] = ReadingAnchor{
		SchemaVersion:  3,
		BookKey:        protectedKey,
		SourceID:       env.src.name,
		BookID:         "future_v3",
		ChapterID:      "fc1",
		ImageIndex:     1,
		TotalInChapter: 5,
		RelativeOffset: 0.3,
		ViewportAnchor: 0.5,
		UpdatedAtMs:    12345,
	}
	env.srv.Service().Store().mu.Unlock()

	// 将 protectedKey 的 v1 备份锚点追加进测试备份包。
	var doc backupDocument
	baselineCheck(t, json.Unmarshal(env.backupPayload, &doc))
	doc.Progress = append(doc.Progress, progressRecord{
		ReadingAnchor: ReadingAnchor{
			SchemaVersion:  1,
			BookKey:        protectedKey,
			SourceID:       env.src.name,
			BookID:         "future_v3",
			ChapterID:      "fc1",
			ImageIndex:     0,
			TotalInChapter: 5,
			RelativeOffset: 0.1,
			ViewportAnchor: 0.5,
			UpdatedAtMs:    99999,
		},
		Title: "未来高版本书",
	})
	payload, err := json.Marshal(doc)
	baselineCheck(t, err)

	var preview BackupPreview
	doLoopbackJSON(t, env.srv, http.MethodPost, "/v1/backup/preview", payload, http.StatusOK, &preview)

	applyReq := BackupApplyRequest{
		PreviewID:       preview.PreviewID,
		Digest:          preview.Digest,
		Mode:            "prefer_backup",
		IncludeSettings: true,
	}
	var res1 BackupApplyResult
	doLoopbackJSON(t, env.srv, http.MethodPost, "/v1/backup/apply", applyReq, http.StatusOK, &res1)
	if res1.AppliedShelf != 2 || res1.AppliedAnchors != 3 || res1.AppliedMarkBooks != 1 || !res1.AppliedSettings {
		t.Fatalf("首次 prefer_backup 恢复统计异常: %+v", res1)
	}

	// 1. 书架核对：冲突书以备份为准覆盖（Category="备份分类", Following=false, 虚假离线数 99 归零为 0），本机独有书及真实离线文件 100% 保留！
	var sum1 librarySnapshot
	doLoopbackJSON(t, env.srv, http.MethodGet, "/v1/library/summary", nil, http.StatusOK, &sum1)
	if sum1.Total != 3 {
		t.Fatalf("prefer_backup 不应删除本机独有在架书: got %d, want 3", sum1.Total)
	}
	shelfByKey := make(map[string]ShelfEntry, len(sum1.Items))
	for _, it := range sum1.Items {
		shelfByKey[it.BookKey] = it
	}
	if _, err := os.Stat(env.offlinePngPath); err != nil {
		t.Fatalf("prefer_backup 误删了本机真实离线文件: %v", err)
	}
	if lo := shelfByKey[env.localOnlyBook.BookKey]; lo.Category != "私藏" || lo.DownloadedChapters != 1 {
		t.Fatalf("本机独有书状态异常: %+v", lo)
	}
	if cf := shelfByKey[env.conflictBook.BookKey]; cf.Category != "备份分类" || cf.Following || cf.Title != "冲突测试漫画（备份名）" || cf.DownloadedChapters != 0 {
		t.Fatalf("prefer_backup 未按备份覆盖冲突书或未清零虚假离线角标: %+v", cf)
	}

	// 2. 进度锚点核对：冲突书覆盖为备份锚点，但 SchemaVersion=3 未知高版本原件受保护不被覆盖！
	if a, ok := env.srv.Service().Store().GetAnchor(env.conflictBook.BookKey); !ok || a.SchemaVersion != 1 || a.RelativeOffset != 0.2 {
		t.Fatalf("prefer_backup 未按备份覆盖冲突书进度锚点: %+v", a)
	}
	gotFutureDisk, err := os.ReadFile(futurePath)
	baselineCheck(t, err)
	if !bytes.Equal(gotFutureDisk, futureBytes) {
		t.Fatal("未知高版本 (>2) 进度原件在 prefer_backup 下被覆盖")
	}

	// 3. 章节读标核对：冲突章 ch1/ch2 以备份为准覆盖，但本机独有章 ch_local_only 与本机独有书读标 100% 保留！
	marks1, err := env.srv.Service().readMarks(env.conflictBook.BookKey)
	baselineCheck(t, err)
	ch0 := marks1.Entries[env.conflictBook.Chapters[0].ChapterKey]
	ch1 := marks1.Entries[env.conflictBook.Chapters[1].ChapterKey]
	ch3 := marks1.Entries[env.conflictBook.Chapters[3].ChapterKey]
	if ch0.ReadState != "inProgress" || !ch0.Bookmarked ||
		ch1.ReadState != "read" || ch1.Bookmarked ||
		ch3.ReadState != "read" || !ch3.Bookmarked {
		t.Fatalf("prefer_backup 章节覆盖或本机独有章保留错误: ch0=%+v ch1=%+v ch3=%+v", ch0, ch1, ch3)
	}
	localOnlyMarks, err := env.srv.Service().readMarks(env.localOnlyBook.BookKey)
	baselineCheck(t, err)
	if !localOnlyMarks.Entries[env.localOnlyBook.Chapters[0].ChapterKey].Bookmarked {
		t.Fatal("本机独有书的书签丢失")
	}

	// 4. 设置核对：ThemeMode 覆盖为备份的 "amoled"，但本机代理 http://127.0.0.1:7890 保留不被清空，且分类包含本机独有书分类 "私藏"。
	cfg1 := env.srv.Service().Store().Settings()
	if cfg1.ThemeMode != "amoled" || cfg1.ProxyMode != "http" || cfg1.ProxyHost != "127.0.0.1" || cfg1.ProxyPort != 7890 ||
		!slices.Contains(cfg1.ShelfCategories, "私藏") {
		t.Fatalf("prefer_backup 设置覆盖或代理/独有分类保留错误: %+v", cfg1)
	}

	// 5. 连续第二次调用 prefer_backup，断言 100% 幂等（数量、内容、修订号、磁盘字节完全不变）。
	snapAfterFirst := snapshotDirFiles(t, env.root)
	var res2 BackupApplyResult
	doLoopbackJSON(t, env.srv, http.MethodPost, "/v1/backup/apply", applyReq, http.StatusOK, &res2)
	if res2 != (BackupApplyResult{}) {
		t.Fatalf("重复执行 prefer_backup 未保持幂等: %+v", res2)
	}

	var sum2 librarySnapshot
	doLoopbackJSON(t, env.srv, http.MethodGet, "/v1/library/summary", nil, http.StatusOK, &sum2)
	marks2, err := env.srv.Service().readMarks(env.conflictBook.BookKey)
	baselineCheck(t, err)
	cfg2 := env.srv.Service().Store().Settings()

	if sum2.Revision != sum1.Revision || marks2.Revision != marks1.Revision || cfg2.Revision != cfg1.Revision ||
		!maps.Equal(snapAfterFirst, snapshotDirFiles(t, env.root)) {
		t.Fatal("重复执行 prefer_backup 改变了修订号或磁盘文件")
	}
}

func TestBackupRejectsMaxUint64ChapterMarksOverflow(t *testing.T) {
	root := t.TempDir()
	srv, err := StartServer(ServiceOptions{DataDir: root})
	baselineCheck(t, err)
	defer srv.Stop()

	bookKey := BookKey("SrcA", "b1")
	ch := ChapterSummary{ID: "c1", Index: 0, Title: "第1话", ReadState: "read", MarkRevision: ^uint64(0)}
	bindChapter(bookKey, "ed1", &ch)

	raw, err := json.Marshal(map[string]any{
		"format":        backupFormatName,
		"schemaVersion": backupSchemaVersion,
		"exportedAtMs":  int64(1765800000000),
		"coreVersion":   "1.4",
		"chapterMarks": []map[string]any{
			{
				"schemaVersion": 1,
				"bookKey":       bookKey,
				"revision":      ^uint64(0),
				"entries": map[string]any{
					ch.ChapterKey: ch,
				},
			},
		},
	})
	baselineCheck(t, err)

	req, err := http.NewRequestWithContext(t.Context(), http.MethodPost, "http://"+srv.Addr()+"/v1/backup/preview", bytes.NewReader(raw))
	baselineCheck(t, err)
	req.Header.Set("X-Jove-Token", srv.Token())
	res, err := http.DefaultClient.Do(req)
	baselineCheck(t, err)
	defer res.Body.Close()
	if res.StatusCode != http.StatusBadRequest {
		t.Fatalf("MaxUint64 章节读标修订号必须返回 400 INVALID_TARGET，实际 %d", res.StatusCode)
	}
}
