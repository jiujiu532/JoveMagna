package mobilecore

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"maps"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"jovecomic/internal/sources"
)

func waitLibraryRefreshDone(t *testing.T, srv *Server, taskID string) libraryRefreshReport {
	t.Helper()
	for deadline := time.Now().Add(8 * time.Second); time.Now().Before(deadline); {
		var rep libraryRefreshReport
		doLoopbackJSON(t, srv, http.MethodGet, "/v1/library/refresh?taskId="+taskID, nil, http.StatusOK, &rep)
		if rep.Done {
			return rep
		}
		time.Sleep(5 * time.Millisecond)
	}
	t.Fatalf("等待追更任务 %s 完成超时", taskID)
	return libraryRefreshReport{}
}

// TestSmartShelfMultiCategoriesAndManagement 覆盖：
// 1. 旧 shelf.json 仅单值 category 自动补齐 Categories = [Category]，UpsertShelf 更新元数据保留多分类与 AutoDownload；
// 2. A+B 与 B+C 批量 set_categories 差量追加 D（保留各书独有分类，同步将新分类 D 追加到 settings.json 并递增 Revision）；
// 3. 分类重命名（合并去重 + 禁止重命名 "默认"）、重排（漏传既有分类保留在末尾零丢失）、删除（严禁删 "默认"，唯一分类删除后回退 "默认"，零丢书零删离线文件）。
func TestSmartShelfMultiCategoriesAndManagement(t *testing.T) {
	root := t.TempDir()
	const legacyShelf = `[
  {"bookKey":"fixture::b1","sourceId":"fixture","bookId":"b1","title":"漫画一","category":"A","addedAtMs":1000},
  {"bookKey":"fixture::b2","sourceId":"fixture","bookId":"b2","title":"漫画二","category":"B","addedAtMs":2000},
  {"bookKey":"fixture::b3","sourceId":"fixture","bookId":"b3","title":"漫画三","category":"Solo","addedAtMs":3000}
]`
	baselineCheck(t, os.WriteFile(filepath.Join(root, "shelf.json"), []byte(legacyShelf), 0o600))

	png := makeSamplePNG(t, 24, 24)
	src := &reliabilitySource{
		stubSource: &stubSource{
			name:    "fixture",
			baseURL: "https://jmcomic.invalid",
			detail:  sources.MangaInfo{Title: "漫画三", MangaID: "b3", URL: "b3"},
			chapters: []sources.Chapter{
				{Title: "第 1 话", URL: "c1"},
			},
			pageURLs: map[string][]string{"c1": {guardMedia + "good"}},
		},
	}

	srv, err := StartServer(ServiceOptions{
		DataDir:        root,
		GeneralSources: []sources.Source{src},
	})
	baselineCheck(t, err)
	t.Cleanup(srv.Stop)
	fixtureDownloadImages(srv.Service(), src.stubSource, png)

	// 为 b3 下载一话真实离线副本，验证删除其唯一分类 Solo 时绝不删除书籍和离线下载文件。
	d3, err := srv.Service().GetDetail(t.Context(), "fixture", "b3")
	baselineCheck(t, err)
	srv.Service().Downloader().Enqueue(EnqueueDownloadRequest{
		SourceID: "fixture",
		BookID:   "b3",
		Chapters: []ChapterSummary{d3.Chapters[0]},
	})
	waitDownloaderIdle(t, srv.Service().Downloader())
	offlineManifestPath := srv.Service().Downloader().manifestPath("fixture::b3", "c1")
	if _, statErr := os.Stat(offlineManifestPath); statErr != nil {
		t.Fatalf("前置离线章节未生成: %v", statErr)
	}

	// 1. 检查旧 shelf.json 自动补齐 Categories。
	var sum librarySnapshot
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/library/summary", nil, http.StatusOK, &sum)
	byKey := func(snap librarySnapshot) map[string]ShelfEntry {
		m := make(map[string]ShelfEntry, len(snap.Items))
		for _, item := range snap.Items {
			m[item.BookKey] = item
		}
		return m
	}
	m0 := byKey(sum)
	if !slices.Equal(m0["fixture::b1"].Categories, []string{"A"}) ||
		!slices.Equal(m0["fixture::b2"].Categories, []string{"B"}) ||
		!slices.Equal(m0["fixture::b3"].Categories, []string{"Solo"}) {
		t.Fatalf("旧 shelf.json 未自动补齐多分类: %+v", m0)
	}

	// 先给 b1 配为 A+B，给 b2 配为 B+C。
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/library/batch", map[string]any{
		"operationId":   "init-b1",
		"baseRevision":  sum.Revision,
		"action":        "set_categories",
		"bookKeys":      []string{"fixture::b1"},
		"addCategories": []string{"B"},
	}, http.StatusOK, nil)
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/library/summary", nil, http.StatusOK, &sum)

	doLoopbackJSON(t, srv, http.MethodPost, "/v1/library/batch", map[string]any{
		"operationId":   "init-b2",
		"baseRevision":  sum.Revision,
		"action":        "set_categories",
		"bookKeys":      []string{"fixture::b2"},
		"addCategories": []string{"C"},
	}, http.StatusOK, nil)
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/library/summary", nil, http.StatusOK, &sum)

	// 批量开启 b1 自动下载，并通过 UpsertShelf 刷新元数据验证多分类与 AutoDownload 不丢失。
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/library/batch", map[string]any{
		"operationId":  "autodl-b1",
		"baseRevision": sum.Revision,
		"action":       "auto_download",
		"bookKeys":     []string{"fixture::b1"},
		"autoDownload": true,
	}, http.StatusOK, nil)
	baselineCheck(t, srv.Service().Store().UpsertShelf(ShelfEntry{
		SourceID: "fixture",
		BookID:   "b1",
		Title:    "漫画一（刷新标题）",
	}))
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/library/summary", nil, http.StatusOK, &sum)
	b1AfterUpsert := byKey(sum)["fixture::b1"]
	if !b1AfterUpsert.AutoDownload || !slices.Equal(b1AfterUpsert.Categories, []string{"A", "B"}) || b1AfterUpsert.Title != "漫画一（刷新标题）" {
		t.Fatalf("UpsertShelf 丢失了多分类或自动下载开关: %+v", b1AfterUpsert)
	}

	// 2. 核心断言：A+B 与 B+C 同时差量追加新分类 D -> A+B+D 与 B+C+D，且 D 自动写入 settings.ShelfCategories。
	settingsBefore := srv.Service().Store().Settings()
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/library/batch", map[string]any{
		"operationId":   "diff-add-d",
		"baseRevision":  sum.Revision,
		"action":        "set_categories",
		"bookKeys":      []string{"fixture::b1", "fixture::b2"},
		"addCategories": []string{" D "},
	}, http.StatusOK, nil)

	settingsAfter := srv.Service().Store().Settings()
	if settingsAfter.Revision != settingsBefore.Revision+1 || !slices.Contains(settingsAfter.ShelfCategories, "D") {
		t.Fatalf("差量追加新分类 D 未同步写入 settings.json: beforeRev=%d after=%+v", settingsBefore.Revision, settingsAfter)
	}

	doLoopbackJSON(t, srv, http.MethodGet, "/v1/library/summary", nil, http.StatusOK, &sum)
	m1 := byKey(sum)
	if !slices.Equal(m1["fixture::b1"].Categories, []string{"A", "B", "D"}) || m1["fixture::b1"].Category != "A" {
		t.Fatalf("b1 差量分类结果错误: %+v", m1["fixture::b1"])
	}
	if !slices.Equal(m1["fixture::b2"].Categories, []string{"B", "C", "D"}) || m1["fixture::b2"].Category != "B" {
		t.Fatalf("b2 差量分类结果错误: %+v", m1["fixture::b2"])
	}

	// 3. 分类管理路由 POST /v1/library/categories
	// 3.1 create + 幂等重放 + 冲突拦截
	var catResp struct {
		OK         bool     `json:"ok"`
		Categories []string `json:"categories"`
	}
	createPayload := map[string]any{
		"operationId":  "cat-create-1",
		"baseRevision": sum.Revision,
		"mode":         "create",
		"name":         "新专栏",
	}
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/library/categories", createPayload, http.StatusOK, &catResp)
	if !catResp.OK || !slices.Contains(catResp.Categories, "新专栏") {
		t.Fatalf("create 分类失败: %+v", catResp)
	}
	revAfterCreate := srv.Service().Store().Settings().Revision
	// 同 operationId 同内容幂等重放不重复递增修订；同 operationId 异内容返回 409。
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/library/categories", createPayload, http.StatusOK, &catResp)
	if srv.Service().Store().Settings().Revision != revAfterCreate {
		t.Fatal("分类命令幂等重放重复递增了设置修订")
	}
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/library/categories", map[string]any{
		"operationId":  "cat-create-1",
		"baseRevision": sum.Revision,
		"mode":         "create",
		"name":         "篡改名称",
	}, http.StatusConflict, nil)
	// 过期 baseRevision 应返回 409。
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/library/categories", map[string]any{
		"operationId":  "cat-stale-rev",
		"baseRevision": "wrong-revision",
		"mode":         "create",
		"name":         "冲突分类",
	}, http.StatusConflict, nil)

	// 3.2 rename：禁止重命名 "默认"，支持重命名并合并已有分类且去重保序。
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/library/categories", map[string]any{
		"operationId": "cat-rename-default",
		"mode":        "rename",
		"name":        "默认",
		"newName":     "其他",
	}, http.StatusBadRequest, nil)

	doLoopbackJSON(t, srv, http.MethodGet, "/v1/library/summary", nil, http.StatusOK, &sum)
	// 将 B 重命名为 D（D 已存在于 b1 和 b2 中，验证自动合并去重且更新 b2 的主分类 Category）。
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/library/categories", map[string]any{
		"operationId":  "cat-rename-merge",
		"baseRevision": sum.Revision,
		"mode":         "rename",
		"name":         "B",
		"newName":      "D",
	}, http.StatusOK, &catResp)
	if slices.Contains(catResp.Categories, "B") || countShelfCategory(catResp.Categories, "D") != 1 {
		t.Fatalf("rename 合并去重异常: %v", catResp.Categories)
	}
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/library/summary", nil, http.StatusOK, &sum)
	m2 := byKey(sum)
	if !slices.Equal(m2["fixture::b1"].Categories, []string{"A", "D"}) || m2["fixture::b1"].Category != "A" {
		t.Fatalf("b1 重命名合并后分类异常: %+v", m2["fixture::b1"])
	}
	if !slices.Equal(m2["fixture::b2"].Categories, []string{"D", "C"}) || m2["fixture::b2"].Category != "D" {
		t.Fatalf("b2 重命名合并后分类或主分类异常: %+v", m2["fixture::b2"])
	}

	// 3.3 reorder：故意只传部分分类（不含 "默认" 与 "新专栏"），验证漏传分类保留在末尾绝不丢失。
	beforeCount := len(catResp.Categories)
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/library/categories", map[string]any{
		"operationId":  "cat-reorder-1",
		"baseRevision": sum.Revision,
		"mode":         "reorder",
		"order":        []string{"D", "C"},
	}, http.StatusOK, &catResp)
	if len(catResp.Categories) != beforeCount || catResp.Categories[0] != "D" || catResp.Categories[1] != "C" ||
		!slices.Contains(catResp.Categories, "默认") || !slices.Contains(catResp.Categories, "新专栏") {
		t.Fatalf("reorder 丢失了既有分类或排序错误: %v", catResp.Categories)
	}

	// 3.4 delete：禁止删除 "默认"；删除 Solo 后 b3 回退至 ["默认"]，不删书且不删离线文件！
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/library/categories", map[string]any{
		"operationId": "cat-del-default",
		"mode":        "delete",
		"name":        "默认",
	}, http.StatusBadRequest, nil)

	// 先确保 Solo 在分类表中，再删除 Solo。
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/library/categories", map[string]any{
		"operationId": "cat-add-solo",
		"mode":        "create",
		"name":        "Solo",
	}, http.StatusOK, nil)
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/library/summary", nil, http.StatusOK, &sum)
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/library/categories", map[string]any{
		"operationId":  "cat-del-solo",
		"baseRevision": sum.Revision,
		"mode":         "delete",
		"name":         "Solo",
	}, http.StatusOK, &catResp)
	if slices.Contains(catResp.Categories, "Solo") {
		t.Fatalf("Solo 分类未被移除: %v", catResp.Categories)
	}

	doLoopbackJSON(t, srv, http.MethodGet, "/v1/library/summary", nil, http.StatusOK, &sum)
	if sum.Total != 3 {
		t.Fatalf("删除分类不应删书: total=%d", sum.Total)
	}
	b3AfterDel := byKey(sum)["fixture::b3"]
	if !slices.Equal(b3AfterDel.Categories, []string{"默认"}) || b3AfterDel.Category != "默认" || b3AfterDel.DownloadedChapters != 1 {
		t.Fatalf("删除唯一分类后未回退默认或离线计数异常: %+v", b3AfterDel)
	}
	if _, statErr := os.Stat(offlineManifestPath); statErr != nil {
		t.Fatalf("删除分类误删了离线下载文件: %v", statErr)
	}

	// 验证落盘 shelf.json 中不含 unviewedAddedCount 投影噪音且持久化了多分类。
	rawShelfDisk, err := os.ReadFile(filepath.Join(root, "shelf.json"))
	baselineCheck(t, err)
	if bytes.Contains(rawShelfDisk, []byte("unviewedAddedCount")) {
		t.Fatalf("shelf.json 不应落盘内存投影字段 unviewedAddedCount: %s", string(rawShelfDisk))
	}
}

func countShelfCategory(list []string, target string) int {
	n := 0
	for _, s := range list {
		if s == target {
			n++
		}
	}
	return n
}

// TestSmartShelfBackupMultiCategoriesSettingsAndWatermark 验证 2.0 备份导出与 merge / prefer_backup 恢复：
// 覆盖 4 项新增设置、多分类保序并集、AutoDownload 合并、library-checks.json LastViewedAtMs 水位线合并与幂等性。
func TestSmartShelfBackupMultiCategoriesSettingsAndWatermark(t *testing.T) {
	rootA := t.TempDir()
	srvA, err := StartServer(ServiceOptions{
		DataDir:        rootA,
		GeneralSources: []sources.Source{&stubSource{name: "src"}},
	})
	baselineCheck(t, err)
	t.Cleanup(srvA.Stop)

	// 配置源设备 A：4 项新设置 + 多分类书目 + AutoDownload + 已查看水位线 888888。
	doLoopbackJSON(t, srvA, http.MethodPatch, "/v1/settings", map[string]any{
		"baseRevision": 0,
		"changes": map[string]any{
			"downloadWifiOnly":         true,
			"autoDownloadFollowing":    true,
			"smartUpdateSkipUnread":    true,
			"smartUpdateCooldownHours": 24,
			"shelfCategories":          []string{"默认", "精选", "科幻"},
		},
	}, http.StatusOK, nil)
	// 验证越界 smartUpdateCooldownHours (>168) 被 PATCH 拒绝。
	doLoopbackJSON(t, srvA, http.MethodPatch, "/v1/settings", map[string]any{
		"baseRevision": 1,
		"changes": map[string]any{
			"smartUpdateCooldownHours": 169,
		},
	}, http.StatusBadRequest, nil)

	baselineCheck(t, srvA.Service().Store().UpsertShelf(ShelfEntry{
		SourceID:     "src",
		BookID:       "shared",
		Title:        "共享作品",
		Categories:   []string{"精选", "科幻"},
		AutoDownload: true,
	}))
	doLoopbackJSON(t, srvA, http.MethodPost, "/v1/library/updates/ack", map[string]any{
		"seenThroughMs": int64(888888),
	}, http.StatusOK, nil)

	backupBytes := doLoopbackRaw(t, srvA, http.MethodGet, "/v1/backup/export", nil, "", http.StatusOK)
	var doc backupDocument
	baselineCheck(t, json.Unmarshal(backupBytes, &doc))
	if doc.CoreVersion != "2.0" || doc.UpdatesLastViewedAtMs != 888888 ||
		doc.Settings == nil || !doc.Settings.DownloadWifiOnly || doc.Settings.SmartUpdateCooldownHours != 24 {
		t.Fatalf("2.0 备份导出字段不完整: %+v", doc)
	}

	// 目标设备 B1：测试 merge 模式分类保序并集、设置合并、水位线单调推进与二次导入 100% 幂等。
	rootB1 := t.TempDir()
	srvB1, err := StartServer(ServiceOptions{
		DataDir:        rootB1,
		GeneralSources: []sources.Source{&stubSource{name: "src"}},
	})
	baselineCheck(t, err)
	t.Cleanup(srvB1.Stop)

	baselineCheck(t, srvB1.Service().Store().UpsertShelf(ShelfEntry{
		SourceID:   "src",
		BookID:     "shared",
		Title:      "共享作品",
		Categories: []string{"本机私藏", "精选"},
	}))
	doLoopbackJSON(t, srvB1, http.MethodPost, "/v1/library/updates/ack", map[string]any{
		"seenThroughMs": int64(500000),
	}, http.StatusOK, nil)

	var preview1 BackupPreview
	doLoopbackJSON(t, srvB1, http.MethodPost, "/v1/backup/preview", backupBytes, http.StatusOK, &preview1)
	if preview1.ShelfConflicts != 1 {
		t.Fatalf("预期检测到多分类/自动下载冲突: %+v", preview1)
	}

	applyMerge := BackupApplyRequest{
		PreviewID:       preview1.PreviewID,
		Digest:          preview1.Digest,
		Mode:            "merge",
		IncludeSettings: true,
	}
	var res1 BackupApplyResult
	doLoopbackJSON(t, srvB1, http.MethodPost, "/v1/backup/apply", applyMerge, http.StatusOK, &res1)
	if res1.AppliedShelf != 1 || !res1.AppliedSettings {
		t.Fatalf("merge 恢复统计异常: %+v", res1)
	}

	entryB1, ok := srvB1.Service().Store().GetShelfEntry("src::shared")
	if !ok || !slices.Equal(entryB1.Categories, []string{"本机私藏", "精选", "科幻"}) ||
		entryB1.Category != "本机私藏" || !entryB1.AutoDownload {
		t.Fatalf("merge 多分类并集保序或 AutoDownload 合并错误: %+v", entryB1)
	}
	cfgB1 := srvB1.Service().Store().Settings()
	if !cfgB1.DownloadWifiOnly || !cfgB1.AutoDownloadFollowing || !cfgB1.SmartUpdateSkipUnread ||
		cfgB1.SmartUpdateCooldownHours != 24 ||
		!slices.Contains(cfgB1.ShelfCategories, "本机私藏") || !slices.Contains(cfgB1.ShelfCategories, "科幻") {
		t.Fatalf("merge 4 项新设置或分类并集错误: %+v", cfgB1)
	}
	var inboxB1 libraryUpdatesInboxResponse
	doLoopbackJSON(t, srvB1, http.MethodGet, "/v1/library/updates", nil, http.StatusOK, &inboxB1)
	if inboxB1.LastViewedAtMs != 888888 {
		t.Fatalf("merge 水位线未推进至 888888: got %d", inboxB1.LastViewedAtMs)
	}

	snapAfterFirst := snapshotDirFiles(t, rootB1)
	var res2 BackupApplyResult
	doLoopbackJSON(t, srvB1, http.MethodPost, "/v1/backup/apply", applyMerge, http.StatusOK, &res2)
	if res2 != (BackupApplyResult{}) || !maps.Equal(snapAfterFirst, snapshotDirFiles(t, rootB1)) {
		t.Fatalf("重复执行 merge 恢复未保持零变更幂等: res=%+v", res2)
	}

	// 目标设备 B2：测试 prefer_backup 覆盖分类与水位线。
	rootB2 := t.TempDir()
	srvB2, err := StartServer(ServiceOptions{
		DataDir:        rootB2,
		GeneralSources: []sources.Source{&stubSource{name: "src"}},
	})
	baselineCheck(t, err)
	t.Cleanup(srvB2.Stop)
	baselineCheck(t, srvB2.Service().Store().UpsertShelf(ShelfEntry{
		SourceID:   "src",
		BookID:     "shared",
		Title:      "共享作品",
		Categories: []string{"本机私藏"},
	}))
	doLoopbackJSON(t, srvB2, http.MethodPost, "/v1/library/updates/ack", map[string]any{
		"seenThroughMs": int64(999999),
	}, http.StatusOK, nil)

	var preview2 BackupPreview
	doLoopbackJSON(t, srvB2, http.MethodPost, "/v1/backup/preview", backupBytes, http.StatusOK, &preview2)
	doLoopbackJSON(t, srvB2, http.MethodPost, "/v1/backup/apply", BackupApplyRequest{
		PreviewID:       preview2.PreviewID,
		Digest:          preview2.Digest,
		Mode:            "prefer_backup",
		IncludeSettings: true,
	}, http.StatusOK, nil)
	entryB2, _ := srvB2.Service().Store().GetShelfEntry("src::shared")
	if !slices.Equal(entryB2.Categories, []string{"精选", "科幻"}) || entryB2.Category != "精选" || !entryB2.AutoDownload {
		t.Fatalf("prefer_backup 分类覆盖错误: %+v", entryB2)
	}
	var inboxB2 libraryUpdatesInboxResponse
	doLoopbackJSON(t, srvB2, http.MethodGet, "/v1/library/updates", nil, http.StatusOK, &inboxB2)
	if inboxB2.LastViewedAtMs != 888888 {
		t.Fatalf("prefer_backup 水位线未覆盖为备份值: got %d", inboxB2.LastViewedAtMs)
	}
}

// TestSmartShelfUpdatesInboxThreeStatesAndSmartRefresh 覆盖：
// 1. 更新收件箱 added / unviewed / unread 三态分离；
// 2. POST /v1/library/updates/ack 清零 unviewedAddedCount（且 JSON 显式输出 0）而不改变任何章节 readState；
// 3. 智能追更跳过未读章节 / 跳过冷却期内已查书目（0 网络请求） + force 强制全查穿透 + autoDownload 自动入队下载。
func TestSmartShelfUpdatesInboxThreeStatesAndSmartRefresh(t *testing.T) {
	root := t.TempDir()
	png := makeSamplePNG(t, 20, 20)
	src := &reliabilitySource{
		stubSource: &stubSource{
			name:    "fixture",
			baseURL: "https://jmcomic.invalid",
			detail:  sources.MangaInfo{Title: "追更样书", MangaID: "u1", URL: "u1"},
			chapters: []sources.Chapter{
				{Title: "第 1 话", URL: "c1"},
			},
			pageURLs: map[string][]string{
				"c1": {guardMedia + "good"},
				"c2": {guardMedia + "good"},
				"c3": {guardMedia + "good"},
				"c4": {guardMedia + "good"},
				"c5": {guardMedia + "good"},
			},
		},
	}

	srv, err := StartServer(ServiceOptions{
		DataDir:        root,
		GeneralSources: []sources.Source{src},
	})
	baselineCheck(t, err)
	t.Cleanup(srv.Stop)
	fixtureDownloadImages(srv.Service(), src.stubSource, png)

	bookKey := "fixture::u1"
	baselineCheck(t, srv.Service().Store().UpsertShelf(ShelfEntry{
		SourceID: "fixture",
		BookID:   "u1",
		Title:    "追更样书",
	}))
	var sum librarySnapshot
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/library/summary", nil, http.StatusOK, &sum)
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/library/batch", map[string]any{
		"operationId":  "follow-u1",
		"baseRevision": sum.Revision,
		"action":       "follow",
		"bookKeys":     []string{bookKey},
		"following":    true,
	}, http.StatusOK, nil)

	startRefresh := func(op string, smart, force bool) libraryRefreshReport {
		var started struct {
			TaskID string `json:"taskId"`
		}
		doLoopbackJSON(t, srv, http.MethodPost, "/v1/library/refresh", map[string]any{
			"operationId": op,
			"bookKeys":    []string{bookKey},
			"smart":       smart,
			"force":       force,
		}, http.StatusOK, &started)
		return waitLibraryRefreshDone(t, srv, started.TaskID)
	}

	// 1. 首检建立基线（0 新增）。
	if rep := startRefresh("r-base", false, false); rep.Checked != 1 || rep.Added != 0 {
		t.Fatalf("首检基线结果异常: %+v", rep)
	}

	// 2. 上游更新 c2、c3 两话。
	src.mu.Lock()
	src.chapters = append(src.chapters,
		sources.Chapter{Title: "第 2 话", URL: "c2"},
		sources.Chapter{Title: "第 3 话", URL: "c3"},
	)
	src.mu.Unlock()
	if rep := startRefresh("r-add2", false, false); rep.Checked != 1 || rep.Added != 2 {
		t.Fatalf("预期新增 2 话: %+v", rep)
	}

	doLoopbackJSON(t, srv, http.MethodGet, "/v1/library/summary", nil, http.StatusOK, &sum)
	if sum.Items[0].NewlyAddedCount != 2 || sum.Items[0].UnviewedAddedCount != 2 {
		t.Fatalf("追更后角标计数异常: %+v", sum.Items[0])
	}
	var inbox libraryUpdatesInboxResponse
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/library/updates", nil, http.StatusOK, &inbox)
	if len(inbox.Items) != 2 || inbox.UnviewedCount != 2 || !inbox.Items[0].Unviewed || !inbox.Items[1].Unviewed ||
		inbox.Items[0].ReadState != "unread" || inbox.Items[1].ReadState != "unread" || inbox.Items[0].EditionKey == "" {
		t.Fatalf("收件箱初始三态投影异常: %+v", inbox)
	}

	// 3. 调用 POST /v1/library/updates/ack 清零未查看数，严禁改变任何章节 readState。
	var ackResp struct {
		OK             bool  `json:"ok"`
		LastViewedAtMs int64 `json:"lastViewedAtMs"`
	}
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/library/updates/ack", map[string]any{}, http.StatusOK, &ackResp)
	if !ackResp.OK || ackResp.LastViewedAtMs <= 0 {
		t.Fatalf("ack 返回无效水位线: %+v", ackResp)
	}

	rawSummary := doLoopbackRaw(t, srv, http.MethodGet, "/v1/library/summary", nil, "", http.StatusOK)
	if !bytes.Contains(rawSummary, []byte(`"newlyAddedCount":2`)) || !bytes.Contains(rawSummary, []byte(`"unviewedAddedCount":0`)) {
		t.Fatalf("ack 后 summary JSON 必须同时保留 newlyAddedCount:2 并显式输出 unviewedAddedCount:0: %s", string(rawSummary))
	}
	baselineCheck(t, json.Unmarshal(rawSummary, &sum))
	if sum.Items[0].NewlyAddedCount != 2 || sum.Items[0].UnviewedAddedCount != 0 {
		t.Fatalf("ack 后角标未分离 added 与 unviewed: %+v", sum.Items[0])
	}

	var inboxAfterAck libraryUpdatesInboxResponse
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/library/updates", nil, http.StatusOK, &inboxAfterAck)
	if inboxAfterAck.UnviewedCount != 0 || inboxAfterAck.Items[0].Unviewed || inboxAfterAck.Items[1].Unviewed ||
		inboxAfterAck.Items[0].ReadState != "unread" || inboxAfterAck.Items[1].ReadState != "unread" {
		t.Fatalf("ack 不应把章节标为已读: %+v", inboxAfterAck)
	}

	// 将 c2 标为已读、下载 c3，验证三态投影（added 仍在、unviewed 为 false、c2 read、c3 unread+downloaded）。
	detail, err := srv.Service().GetDetail(t.Context(), "fixture", "u1")
	baselineCheck(t, err)
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/library/batch", map[string]any{
		"operationId":     "read-c2",
		"action":          "chapters",
		"mode":            "read",
		"sourceId":        "fixture",
		"bookId":          "u1",
		"catalogRevision": detail.CatalogRevision,
		"stateRevision":   detail.StateRevision,
		"editionKey":      detail.Chapters[1].EditionKey,
		"chapterKeys":     []string{detail.Chapters[1].ChapterKey},
	}, http.StatusOK, nil)
	srv.Service().Downloader().Enqueue(EnqueueDownloadRequest{
		SourceID: "fixture",
		BookID:   "u1",
		Chapters: []ChapterSummary{detail.Chapters[2]},
	})
	waitDownloaderIdle(t, srv.Service().Downloader())

	var inboxProjected libraryUpdatesInboxResponse
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/library/updates", nil, http.StatusOK, &inboxProjected)
	for _, u := range inboxProjected.Items {
		switch u.ChapterID {
		case "c2":
			if u.ReadState != "read" || u.Downloaded || u.Unviewed {
				t.Fatalf("c2 投影不符: %+v", u)
			}
		case "c3":
			if u.ReadState != "unread" || !u.Downloaded || u.Unviewed {
				t.Fatalf("c3 投影不符: %+v", u)
			}
		}
	}

	// 4. 智能追更：开启 smartUpdateSkipUnread + smartUpdateCooldownHours=6。
	cfg := srv.Service().Store().Settings()
	doLoopbackJSON(t, srv, http.MethodPatch, "/v1/settings", map[string]any{
		"baseRevision": cfg.Revision,
		"changes": map[string]any{
			"smartUpdateSkipUnread":    true,
			"smartUpdateCooldownHours": 6,
		},
	}, http.StatusOK, nil)

	// 4.1 此时 c1、c3 仍为未读，smart:true 应因“尚有未读章节”跳过，0 上游请求。
	callsBefore := src.detailCalls.Load()
	repUnreadSkip := startRefresh("r-skip-unread", true, false)
	if repUnreadSkip.Checked != 0 || repUnreadSkip.Skipped[bookKey] != "尚有未读章节" || src.detailCalls.Load() != callsBefore {
		t.Fatalf("未读跳过失效或触发了网络请求: rep=%+v calls=%d->%d", repUnreadSkip, callsBefore, src.detailCalls.Load())
	}

	// 4.2 将全书标为已读后，因上次检查在 6 小时冷却期内，smart:true 应因“冷却期内已检查”跳过，0 上游请求。
	detail, err = srv.Service().cachedCatalog("fixture", "u1")
	baselineCheck(t, err)
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/library/batch", map[string]any{
		"operationId":     "read-all",
		"action":          "chapters",
		"mode":            "read",
		"sourceId":        "fixture",
		"bookId":          "u1",
		"catalogRevision": detail.CatalogRevision,
		"stateRevision":   detail.StateRevision,
		"editionKey":      detail.Chapters[0].EditionKey,
		"chapterKeys":     []string{detail.Chapters[0].ChapterKey, detail.Chapters[2].ChapterKey},
	}, http.StatusOK, nil)

	callsBefore = src.detailCalls.Load()
	repCooldownSkip := startRefresh("r-skip-cooldown", true, false)
	if repCooldownSkip.Checked != 0 || repCooldownSkip.Skipped[bookKey] != "冷却期内已检查" || src.detailCalls.Load() != callsBefore {
		t.Fatalf("冷却期跳过失效或触发了网络请求: rep=%+v calls=%d->%d", repCooldownSkip, callsBefore, src.detailCalls.Load())
	}

	// 4.3 开启单书 AutoDownload，上游追加 c4、c5，使用 smart:true + force:true 强制全查穿透冷却期并自动入队下载！
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/library/summary", nil, http.StatusOK, &sum)
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/library/batch", map[string]any{
		"operationId":  "enable-book-autodl",
		"baseRevision": sum.Revision,
		"action":       "auto_download",
		"bookKeys":     []string{bookKey},
		"autoDownload": true,
	}, http.StatusOK, nil)

	src.mu.Lock()
	src.chapters = append(src.chapters,
		sources.Chapter{Title: "第 4 话", URL: "c4"},
		sources.Chapter{Title: "第 5 话", URL: "c5"},
	)
	src.mu.Unlock()

	repForce := startRefresh("r-force-auto", true, true)
	if repForce.Checked != 1 || repForce.Added != 2 || repForce.AutoEnqueued != 2 || len(repForce.Skipped) != 0 {
		t.Fatalf("force 强制全查或自动下载入队异常: %+v", repForce)
	}
	waitDownloaderIdle(t, srv.Service().Downloader())

	doLoopbackJSON(t, srv, http.MethodGet, "/v1/library/summary", nil, http.StatusOK, &sum)
	if sum.Items[0].NewlyAddedCount != 4 || sum.Items[0].UnviewedAddedCount != 2 || sum.Items[0].DownloadedChapters != 3 {
		t.Fatalf("自动下载完成后书架三态角标或离线章数异常: %+v", sum.Items[0])
	}
}

// TestSmartShelfSmartEnqueueModes 覆盖 POST /v1/downloads/smart-enqueue：
// next_n（1 话与 5 话跨过已下载与已在队列章节）、all_bookmarked、all_unread、禁源与无目录统计。
func TestSmartShelfSmartEnqueueModes(t *testing.T) {
	root := t.TempDir()
	png := makeSamplePNG(t, 20, 20)

	mainSrc := &reliabilitySource{
		stubSource: &stubSource{
			name:     "main",
			baseURL:  "https://jmcomic.invalid",
			detail:   sources.MangaInfo{Title: "批量下载样书", MangaID: "m1", URL: "m1"},
			pageURLs: map[string][]string{},
		},
	}
	for i := 1; i <= 8; i++ {
		cid := fmt.Sprintf("c%d", i)
		mainSrc.chapters = append(mainSrc.chapters, sources.Chapter{
			Title: fmt.Sprintf("第 %d 话", i),
			URL:   cid,
		})
		mainSrc.pageURLs[cid] = []string{guardMedia + "good"}
	}

	disabledSrc := &stubSource{name: "disabled_src"}
	brokenSrc := &stubSource{name: "broken_src", fail: true}

	srv, err := StartServer(ServiceOptions{
		DataDir:        root,
		GeneralSources: []sources.Source{mainSrc, disabledSrc, brokenSrc},
	})
	baselineCheck(t, err)
	t.Cleanup(srv.Stop)
	fixtureDownloadImages(srv.Service(), mainSrc.stubSource, png)
	_, err = srv.Service().SetSourceEnabled("disabled_src", false)
	baselineCheck(t, err)

	// 预加载 main::m1 目录：
	// c1: 已读 + 书签 + 续读锚点停在 c1
	// c2: 已离线下载完好
	// c3: 已在下载队列（开启 Wi-Fi 门控 + 非 Wi-Fi 使其保持 queued 不执行）
	// c5, c7: 书签
	detail, err := srv.Service().GetDetail(t.Context(), "main", "m1")
	baselineCheck(t, err)

	// 下载 c2 并等待完成。
	srv.Service().Downloader().Enqueue(EnqueueDownloadRequest{
		SourceID: "main",
		BookID:   "m1",
		Chapters: []ChapterSummary{detail.Chapters[1]},
	})
	waitDownloaderIdle(t, srv.Service().Downloader())

	// 重新取投影目录标记 c1 已读，c1/c5/c7 书签，并保存锚点到 c1。
	detail, err = srv.Service().cachedCatalog("main", "m1")
	baselineCheck(t, err)
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/library/batch", map[string]any{
		"operationId":     "mark-c1-read",
		"action":          "chapters",
		"mode":            "read",
		"sourceId":        "main",
		"bookId":          "m1",
		"catalogRevision": detail.CatalogRevision,
		"stateRevision":   detail.StateRevision,
		"editionKey":      detail.Chapters[0].EditionKey,
		"chapterKeys":     []string{detail.Chapters[0].ChapterKey},
	}, http.StatusOK, nil)

	detail, err = srv.Service().cachedCatalog("main", "m1")
	baselineCheck(t, err)
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/library/batch", map[string]any{
		"operationId":     "bookmark-1-5-7",
		"action":          "chapters",
		"mode":            "bookmark",
		"sourceId":        "main",
		"bookId":          "m1",
		"catalogRevision": detail.CatalogRevision,
		"stateRevision":   detail.StateRevision,
		"editionKey":      detail.Chapters[0].EditionKey,
		"chapterKeys": []string{
			detail.Chapters[0].ChapterKey,
			detail.Chapters[4].ChapterKey,
			detail.Chapters[6].ChapterKey,
		},
	}, http.StatusOK, nil)

	baselineCheck(t, srv.Service().Store().SaveProgress(ReadingAnchor{
		SourceID:       "main",
		BookID:         "m1",
		ChapterID:      detail.Chapters[0].ID,
		ChapterTitle:   detail.Chapters[0].Title,
		EditionKey:     detail.Chapters[0].EditionKey,
		ChapterKey:     detail.Chapters[0].ChapterKey,
		ImageIndex:     0,
		TotalInChapter: 1,
		RelativeOffset: 1.0,
		ReadingMode:    "webtoon",
	}, detail.Title, detail.CoverURL, ""))

	// 开启 Wi-Fi 门控 + 非 Wi-Fi 挂起后续入队任务，以便精确检查队列与跳过统计。
	cfg := srv.Service().Store().Settings()
	doLoopbackJSON(t, srv, http.MethodPatch, "/v1/settings", map[string]any{
		"baseRevision": cfg.Revision,
		"changes":      map[string]any{"downloadWifiOnly": true},
	}, http.StatusOK, nil)
	nonWifi := false
	srv.Service().Downloader().SetNetworkState(&nonWifi, nil)

	// 先把 c3 放进队列。
	srv.Service().Downloader().Enqueue(EnqueueDownloadRequest{
		SourceID: "main",
		BookID:   "m1",
		Chapters: []ChapterSummary{detail.Chapters[2]},
	})

	detailCallsBefore := mainSrc.detailCalls.Load()

	// 1. next_n (limit=1)：锚点在已读的 c1 -> 从 c2 起扫，跨过已下载 c2 与已在队列 c3，精确入队 c4！
	// 同时传入 disabled_src::d1 与 broken_src::x1，验证禁源和无目录统计。
	var resNext1 SmartEnqueueResult
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/downloads/smart-enqueue", map[string]any{
		"bookKeys": []string{"main::m1", "disabled_src::d1", "broken_src::x1"},
		"mode":     "next_n",
		"limit":    1,
	}, http.StatusOK, &resNext1)

	if mainSrc.detailCalls.Load() != detailCallsBefore {
		t.Fatal("本地已有缓存目录时 smart-enqueue 不应重复发起 GetDetail 请求")
	}
	if resNext1.EnqueuedChapters != 1 || resNext1.AffectedBooks != 1 ||
		resNext1.SkippedAlreadyDownloaded != 1 || resNext1.SkippedQueued != 1 ||
		resNext1.SkippedDisabledSource != 1 || resNext1.SkippedNoCatalog != 1 {
		t.Fatalf("next_n (limit=1) 统计不符: %+v", resNext1)
	}
	if _, ok := findTaskByChapter(srv.Service().Downloader().Summary().Tasks, "c4"); !ok {
		t.Fatal("next_n (limit=1) 未入队预期的第 4 话 c4")
	}

	// 2. all_bookmarked：书签章为 c1(未下载,已读)、c5(未下载)、c7(未下载) -> 应入队 c1, c5, c7 共 3 话。
	var resBookmarked SmartEnqueueResult
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/downloads/smart-enqueue", map[string]any{
		"bookKeys": []string{"main::m1"},
		"mode":     "all_bookmarked",
	}, http.StatusOK, &resBookmarked)
	if resBookmarked.EnqueuedChapters != 3 || resBookmarked.AffectedBooks != 1 {
		t.Fatalf("all_bookmarked 统计不符: %+v", resBookmarked)
	}

	// 3. next_n (limit=5)：当前锚点在已读 c1 -> 从 c2 起扫：
	// c2 已下载 (skippedAlreadyDownloaded=1)
	// c3, c4, c5, c7 已在队列，c6, c8 尚未在队列 -> 应入队 c6, c8 共 2 话，skippedQueued=4（c3,c4,c5,c7）！
	var resNext5 SmartEnqueueResult
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/downloads/smart-enqueue", map[string]any{
		"bookKeys": []string{"main::m1"},
		"mode":     "next_n",
		"limit":    5,
	}, http.StatusOK, &resNext5)
	if resNext5.EnqueuedChapters != 2 || resNext5.SkippedAlreadyDownloaded != 1 || resNext5.SkippedQueued != 4 {
		t.Fatalf("next_n (limit=5) 跨章扫描统计不符: %+v", resNext5)
	}

	// 4. all_unread：此时未读章节 c2(已下载) + c3..c8(均已在队列) -> enqueued=0, skippedAlreadyDownloaded=1, skippedQueued=6。
	var resUnread SmartEnqueueResult
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/downloads/smart-enqueue", map[string]any{
		"bookKeys": []string{"main::m1"},
		"mode":     "all_unread",
	}, http.StatusOK, &resUnread)
	if resUnread.EnqueuedChapters != 0 || resUnread.AffectedBooks != 0 ||
		resUnread.SkippedAlreadyDownloaded != 1 || resUnread.SkippedQueued != 6 {
		t.Fatalf("all_unread 跳过统计不符: %+v", resUnread)
	}
}

// TestSmartShelfWifiOnlyGateAndAllowCellularOnce 验证：
// 1. downloadWifiOnly=true 且 unmeteredWifi=false 时入队任务完全挂起，waitingForWifi=true 且 0 上游请求；
// 2. allowCellularOnce=true 单次放行完成当前队列下载，队列清空后自动复位 allowCellularOnce=false；
// 3. 再次入队新任务重新被 Wi-Fi 门控阻塞，通过 PATCH /v1/settings 关闭 downloadWifiOnly=false 立即唤醒完成下载。
func TestSmartShelfWifiOnlyGateAndAllowCellularOnce(t *testing.T) {
	root := t.TempDir()
	png := makeSamplePNG(t, 24, 24)
	var imageCalls atomic.Int64

	src := &reliabilitySource{
		stubSource: &stubSource{
			name:    "wifi_src",
			baseURL: "https://jmcomic.invalid",
			detail:  sources.MangaInfo{Title: "WiFi门控样书", MangaID: "w1", URL: "w1"},
			chapters: []sources.Chapter{
				{Title: "第 1 话", URL: "c1"},
				{Title: "第 2 话", URL: "c2"},
				{Title: "第 3 话", URL: "c3"},
			},
			pageURLs: map[string][]string{
				"c1": {guardMedia + "p1"},
				"c2": {guardMedia + "p2"},
				"c3": {guardMedia + "p3"},
			},
		},
	}

	srv, err := StartServer(ServiceOptions{
		DataDir:        root,
		GeneralSources: []sources.Source{src},
	})
	baselineCheck(t, err)
	t.Cleanup(srv.Stop)
	srv.Service().engine.SetJMImageReader(func(_ context.Context, url string) ([]byte, error) {
		imageCalls.Add(1)
		if strings.HasPrefix(url, guardMedia) {
			return png, nil
		}
		return nil, fmt.Errorf("bad url")
	})

	detail, err := srv.Service().GetDetail(t.Context(), "wifi_src", "w1")
	baselineCheck(t, err)

	// 1. 开启仅 Wi-Fi 下载，并将网络状态切为非计费 Wi-Fi = false（蜂窝数据）。
	doLoopbackJSON(t, srv, http.MethodPatch, "/v1/settings", map[string]any{
		"baseRevision": 0,
		"changes":      map[string]any{"downloadWifiOnly": true},
	}, http.StatusOK, nil)

	var netSum DownloadSummary
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/downloads/network-state", map[string]any{
		"unmeteredWifi": false,
	}, http.StatusOK, &netSum)
	if netSum.UnmeteredWifi || netSum.WaitingForWifi || netSum.AllowCellularOnce {
		t.Fatalf("空队列下网络状态摘要异常: %+v", netSum)
	}

	// 重置上游计数器，入队 c1、c2。
	src.manifestCalls.Store(0)
	imageCalls.Store(0)

	doLoopbackJSON(t, srv, http.MethodPost, "/v1/downloads", EnqueueDownloadRequest{
		SourceID: "wifi_src",
		BookID:   "w1",
		Chapters: []ChapterSummary{detail.Chapters[0], detail.Chapters[1]},
	}, http.StatusOK, nil)

	time.Sleep(60 * time.Millisecond)
	var sumBlocked DownloadSummary
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/downloads/summary", nil, http.StatusOK, &sumBlocked)
	if !sumBlocked.WaitingForWifi || sumBlocked.UnmeteredWifi || sumBlocked.AllowCellularOnce || sumBlocked.Active != 2 {
		t.Fatalf("非 Wi-Fi 下未进入 waitingForWifi 挂起态: %+v", sumBlocked)
	}
	var ovBlocked DownloadsOverview
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/downloads", nil, http.StatusOK, &ovBlocked)
	if !ovBlocked.WaitingForWifi || ovBlocked.UnmeteredWifi {
		t.Fatalf("DownloadsOverview 未同步返回 Wi-Fi 门控状态: %+v", ovBlocked)
	}
	if src.manifestCalls.Load() != 0 || imageCalls.Load() != 0 {
		t.Fatalf("仅 Wi-Fi 阻塞期间不得发起任何上游请求: manifest=%d image=%d", src.manifestCalls.Load(), imageCalls.Load())
	}

	// 2. 调用 allowCellularOnce: true 单次放行当前队列，完成后自动复位 allowCellularOnce = false。
	var sumAllowed DownloadSummary
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/downloads/network-state", map[string]any{
		"allowCellularOnce": true,
	}, http.StatusOK, &sumAllowed)
	if !sumAllowed.AllowCellularOnce || sumAllowed.WaitingForWifi {
		t.Fatalf("单次蜂窝放行未解除 waitingForWifi: %+v", sumAllowed)
	}

	final1 := waitDownloaderIdle(t, srv.Service().Downloader())
	if final1.OfflineRevision < 2 || final1.AllowCellularOnce || final1.UnmeteredWifi || final1.WaitingForWifi {
		t.Fatalf("队列清空后 allowCellularOnce 未自动复位或离线发布失败: %+v", final1)
	}
	if imageCalls.Load() != 2 {
		t.Fatalf("预期下载 2 张图片，实际请求 %d 次", imageCalls.Load())
	}

	// 3. 再次入队 c3：由于 allowCellularOnce 已自动复位，必须再次阻塞 0 请求；关闭 downloadWifiOnly 后自动唤醒完成！
	src.manifestCalls.Store(0)
	imageCalls.Store(0)
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/downloads", EnqueueDownloadRequest{
		SourceID: "wifi_src",
		BookID:   "w1",
		Chapters: []ChapterSummary{detail.Chapters[2]},
	}, http.StatusOK, nil)
	time.Sleep(50 * time.Millisecond)
	if s3 := srv.Service().Downloader().Summary(); !s3.WaitingForWifi || src.manifestCalls.Load() != 0 || imageCalls.Load() != 0 {
		t.Fatalf("allowCellularOnce 自动复位后新任务未被重新门控阻塞: summary=%+v manifest=%d img=%d",
			s3, src.manifestCalls.Load(), imageCalls.Load())
	}

	cfgNow := srv.Service().Store().Settings()
	doLoopbackJSON(t, srv, http.MethodPatch, "/v1/settings", map[string]any{
		"baseRevision": cfgNow.Revision,
		"changes":      map[string]any{"downloadWifiOnly": false},
	}, http.StatusOK, nil)

	final2 := waitDownloaderIdle(t, srv.Service().Downloader())
	if final2.WaitingForWifi || imageCalls.Load() != 1 || srv.Service().Downloader().DownloadCounts()["wifi_src::w1"] != 3 {
		t.Fatalf("关闭 downloadWifiOnly 未自动唤醒完成剩余下载: summary=%+v img=%d", final2, imageCalls.Load())
	}
}

// TestSmartShelfReadCleanupPreviewAndExecute 验证 POST /v1/downloads/cleanup-read：
// 覆盖四重硬保护（活跃阅读器会话保护、未读/在读保护、keepRecentPerBook 保留最近 N 话、书签保护）、
// dryRun 零删盘预览、真实删除释放字节与递增 offlineRevision + 清理空父目录。
func TestSmartShelfReadCleanupPreviewAndExecute(t *testing.T) {
	root := t.TempDir()
	png := makeSamplePNG(t, 32, 32)

	srcA := &reliabilitySource{
		stubSource: &stubSource{
			name:     "clean_a",
			baseURL:  "https://jmcomic.invalid",
			detail:   sources.MangaInfo{Title: "待清理漫画A", MangaID: "a", URL: "a"},
			pageURLs: map[string][]string{},
		},
	}
	for i := 1; i <= 6; i++ {
		cid := fmt.Sprintf("c%d", i)
		srcA.chapters = append(srcA.chapters, sources.Chapter{Title: fmt.Sprintf("第 %d 话", i), URL: cid})
		srcA.pageURLs[cid] = []string{guardMedia + "good"}
	}

	srcB := &reliabilitySource{
		stubSource: &stubSource{
			name:    "clean_b",
			baseURL: "https://jmcomic.invalid",
			detail:  sources.MangaInfo{Title: "阅读中漫画B", MangaID: "b", URL: "b"},
			chapters: []sources.Chapter{
				{Title: "第 1 话", URL: "b1"},
				{Title: "第 2 话", URL: "b2"},
			},
			pageURLs: map[string][]string{
				"b1": {guardMedia + "good"},
				"b2": {guardMedia + "good"},
			},
		},
	}

	srv, err := StartServer(ServiceOptions{
		DataDir:        root,
		GeneralSources: []sources.Source{srcA, srcB},
	})
	baselineCheck(t, err)
	t.Cleanup(srv.Stop)
	fixtureDownloadImages(srv.Service(), srcA.stubSource, png)
	srcB.baseURL = "https://jmcomic.invalid"

	keyA := "clean_a::a"
	keyB := "clean_b::b"
	baselineCheck(t, srv.Service().Store().UpsertShelf(ShelfEntry{SourceID: "clean_a", BookID: "a", Title: "待清理漫画A"}))
	baselineCheck(t, srv.Service().Store().UpsertShelf(ShelfEntry{SourceID: "clean_b", BookID: "b", Title: "阅读中漫画B"}))

	detailA, err := srv.Service().GetDetail(t.Context(), "clean_a", "a")
	baselineCheck(t, err)
	detailB, err := srv.Service().GetDetail(t.Context(), "clean_b", "b")
	baselineCheck(t, err)

	// 下载 BookA 全部 6 话与 BookB 全部 2 话。
	srv.Service().Downloader().Enqueue(EnqueueDownloadRequest{SourceID: "clean_a", BookID: "a", Chapters: detailA.Chapters})
	srv.Service().Downloader().Enqueue(EnqueueDownloadRequest{SourceID: "clean_b", BookID: "b", Chapters: detailB.Chapters})
	waitDownloaderIdle(t, srv.Service().Downloader())

	// BookA：将 c1..c5 标为已读（c6 保留为 unread），并将 c2 加上书签。
	detailA, err = srv.Service().cachedCatalog("clean_a", "a")
	baselineCheck(t, err)
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/library/batch", map[string]any{
		"operationId":     "read-a-1-5",
		"action":          "chapters",
		"mode":            "read",
		"sourceId":        "clean_a",
		"bookId":          "a",
		"catalogRevision": detailA.CatalogRevision,
		"stateRevision":   detailA.StateRevision,
		"editionKey":      detailA.Chapters[0].EditionKey,
		"chapterKeys": []string{
			detailA.Chapters[0].ChapterKey,
			detailA.Chapters[1].ChapterKey,
			detailA.Chapters[2].ChapterKey,
			detailA.Chapters[3].ChapterKey,
			detailA.Chapters[4].ChapterKey,
		},
	}, http.StatusOK, nil)

	detailA, err = srv.Service().cachedCatalog("clean_a", "a")
	baselineCheck(t, err)
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/library/batch", map[string]any{
		"operationId":     "bookmark-a-c2",
		"action":          "chapters",
		"mode":            "bookmark",
		"sourceId":        "clean_a",
		"bookId":          "a",
		"catalogRevision": detailA.CatalogRevision,
		"stateRevision":   detailA.StateRevision,
		"editionKey":      detailA.Chapters[1].EditionKey,
		"chapterKeys":     []string{detailA.Chapters[1].ChapterKey},
	}, http.StatusOK, nil)

	// BookB：全部 2 话标为已读，但打开一个活跃阅读器会话以验证 protectedActiveSession 整书保护！
	detailB, err = srv.Service().cachedCatalog("clean_b", "b")
	baselineCheck(t, err)
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/library/batch", map[string]any{
		"operationId":     "read-b-all",
		"action":          "chapters",
		"mode":            "read",
		"sourceId":        "clean_b",
		"bookId":          "b",
		"catalogRevision": detailB.CatalogRevision,
		"stateRevision":   detailB.StateRevision,
		"editionKey":      detailB.Chapters[0].EditionKey,
		"chapterKeys":     []string{detailB.Chapters[0].ChapterKey, detailB.Chapters[1].ChapterKey},
	}, http.StatusOK, nil)

	detailB, err = srv.Service().cachedCatalog("clean_b", "b")
	baselineCheck(t, err)
	var openedReader readerResult
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/reader/open", readerOpen{
		SourceID:        "clean_b",
		BookID:          "b",
		CatalogRevision: detailB.CatalogRevision,
		EditionKey:      detailB.Chapters[0].EditionKey,
		ChapterKey:      detailB.Chapters[0].ChapterKey,
		OpenSeq:         1,
		LocalOnly:       true,
	}, http.StatusOK, &openedReader)
	if openedReader.ReaderID == "" {
		t.Fatal("打开离线阅读器会话失败")
	}

	revBefore := srv.Service().Downloader().Summary().OfflineRevision

	// 1. dryRun: true 预览（keepRecentPerBook=2, protectBookmarked=true）：
	// BookB: 2 话 -> protectedActiveSession = 2
	// BookA: c6 -> protectedUnread = 1; c4, c5 -> protectedRecent = 2; c2 -> protectedBookmarked = 1; c1, c3 -> candidateChapters = 2！
	var preview ReadCleanupResult
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/downloads/cleanup-read", map[string]any{
		"dryRun":            true,
		"keepRecentPerBook": 2,
		"protectBookmarked": true,
	}, http.StatusOK, &preview)

	if !preview.DryRun || preview.CandidateChapters != 2 || preview.AffectedBooks != 1 || preview.FreedBytes <= 0 ||
		preview.ProtectedActiveSession != 2 || preview.ProtectedUnread != 1 ||
		preview.ProtectedRecent != 2 || preview.ProtectedBookmarked != 1 ||
		len(preview.Items) != 1 || preview.Items[0].BookKey != keyA || preview.Items[0].ChapterCount != 2 {
		t.Fatalf("dryRun 清理预览统计不符: %+v", preview)
	}
	if srv.Service().Downloader().Summary().OfflineRevision != revBefore {
		t.Fatal("dryRun 预览不应递增 offlineRevision")
	}
	for i := 1; i <= 6; i++ {
		if _, statErr := os.Stat(srv.Service().Downloader().manifestPath(keyA, fmt.Sprintf("c%d", i))); statErr != nil {
			t.Fatalf("dryRun 预览误删了章节 c%d: %v", i, statErr)
		}
	}

	// 2. dryRun: false 真实执行删除：仅删 BookA 的 c1、c3，保留 c2(书签), c4/c5(最近2话), c6(未读) 及 BookB(活跃会话)。
	var executed ReadCleanupResult
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/downloads/cleanup-read", map[string]any{
		"dryRun":            false,
		"keepRecentPerBook": 2,
		"protectBookmarked": true,
	}, http.StatusOK, &executed)

	if executed.DryRun || executed.CandidateChapters != 2 || executed.FreedBytes != preview.FreedBytes {
		t.Fatalf("真实清理结果与预览不一致: got=%+v want=%+v", executed, preview)
	}
	if srv.Service().Downloader().Summary().OfflineRevision != revBefore+1 {
		t.Fatalf("真实清理后 offlineRevision 未递增: got=%d want=%d", srv.Service().Downloader().Summary().OfflineRevision, revBefore+1)
	}
	for _, deletedID := range []string{"c1", "c3"} {
		if _, statErr := os.Stat(srv.Service().Downloader().chapterDir(keyA, deletedID)); !os.IsNotExist(statErr) {
			t.Fatalf("应被清理的章节 %s 仍留在磁盘: %v", deletedID, statErr)
		}
	}
	for _, keptID := range []string{"c2", "c4", "c5", "c6"} {
		if _, statErr := os.Stat(srv.Service().Downloader().manifestPath(keyA, keptID)); statErr != nil {
			t.Fatalf("受保护章节 %s 被误删: %v", keptID, statErr)
		}
	}
	for _, bID := range []string{"b1", "b2"} {
		if _, statErr := os.Stat(srv.Service().Downloader().manifestPath(keyB, bID)); statErr != nil {
			t.Fatalf("活跃阅读会话书籍章节 %s 被误删: %v", bID, statErr)
		}
	}

	// 书架摘要缓存已自动失效并更新离线章数为 4。
	var sum librarySnapshot
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/library/summary", nil, http.StatusOK, &sum)
	for _, item := range sum.Items {
		if item.BookKey == keyA && item.DownloadedChapters != 4 {
			t.Fatalf("清理后书架 DownloadedChapters 未同步更新为 4: %+v", item)
		}
		if item.BookKey == keyB && item.DownloadedChapters != 2 {
			t.Fatalf("活跃会话书籍 DownloadedChapters 异常: %+v", item)
		}
	}

	// 3. 关闭 BookB 阅读器会话，单独清理 BookB（keepRecentPerBook=0），验证整书清理后顺带移除空父目录。
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/reader/close", map[string]any{
		"readerId": openedReader.ReaderID,
	}, http.StatusOK, nil)

	var cleanBRes ReadCleanupResult
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/downloads/cleanup-read", map[string]any{
		"dryRun":            false,
		"keepRecentPerBook": 0,
		"protectBookmarked": true,
		"bookKeys":          []string{keyB},
	}, http.StatusOK, &cleanBRes)
	if cleanBRes.CandidateChapters != 2 || cleanBRes.AffectedBooks != 1 {
		t.Fatalf("关闭阅读会话后清理 BookB 失败: %+v", cleanBRes)
	}
	bookBDir := filepath.Join(srv.Service().Downloader().root, StableHash(keyB))
	if _, statErr := os.Stat(bookBDir); !os.IsNotExist(statErr) {
		t.Fatalf("整书离线章节清空后未顺带删除空父目录: %v", statErr)
	}
}

// TestSmartShelfCategoriesStaleBaseRevisionAndDefaultFallback 回归验证：
// 1. 当 shelfView == nil（例如书架被 UpsertShelf 修改使快照缓存失效）且书架非空时，POST /v1/library/categories 携带非空过期 baseRevision 必须返回 409；
// 2. 当 settings.ShelfCategories 不含 "默认" 时，POST /v1/library/batch 的 set_categories 移除某书全部所属分类触发回退 "默认"，必须自动头插补回 "默认" 至 ShelfCategories 并持久化。
func TestSmartShelfCategoriesStaleBaseRevisionAndDefaultFallback(t *testing.T) {
	root := t.TempDir()
	srv, err := StartServer(ServiceOptions{
		DataDir:        root,
		GeneralSources: []sources.Source{&stubSource{name: "fixture"}},
	})
	baselineCheck(t, err)
	t.Cleanup(srv.Stop)

	baselineCheck(t, srv.Service().Store().UpsertShelf(ShelfEntry{
		SourceID:   "fixture",
		BookID:     "b1",
		Title:      "测试作品一",
		Categories: []string{"Solo"},
	}))

	var sum librarySnapshot
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/library/summary", nil, http.StatusOK, &sum)
	staleRev := sum.Revision
	if staleRev == "" {
		t.Fatal("summary 未返回有效修订")
	}

	// UpsertShelf 修改书架会将 store.shelfView 置为 nil；此时在未重新 GET summary 的情况下携带非空旧 baseRevision 调分类接口必须返回 409。
	baselineCheck(t, srv.Service().Store().UpsertShelf(ShelfEntry{
		SourceID:   "fixture",
		BookID:     "b2",
		Title:      "测试作品二",
		Categories: []string{"精选"},
	}))
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/library/categories", map[string]any{
		"operationId":  "cat-nil-view-stale",
		"baseRevision": staleRev,
		"mode":         "create",
		"name":         "不应创建",
	}, http.StatusConflict, nil)
	if slices.Contains(srv.Service().Store().Settings().ShelfCategories, "不应创建") {
		t.Fatal("shelfView == nil 时过期 baseRevision 未被拦截")
	}

	// 将 settings.ShelfCategories 显式改为不含 "默认" 的 ["精选", "Solo"]。
	cfg0 := srv.Service().Store().Settings()
	doLoopbackJSON(t, srv, http.MethodPatch, "/v1/settings", map[string]any{
		"baseRevision": cfg0.Revision,
		"changes": map[string]any{
			"shelfCategories": []string{"精选", "Solo"},
		},
	}, http.StatusOK, nil)
	cfg1 := srv.Service().Store().Settings()
	if slices.Contains(cfg1.ShelfCategories, "默认") {
		t.Fatalf("前置条件异常，ShelfCategories 仍含默认: %v", cfg1.ShelfCategories)
	}

	// 重新获取最新 summary 修订，使用 set_categories 移除 b1 唯一的 "Solo" 分类使其回退至 "默认"。
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/library/summary", nil, http.StatusOK, &sum)
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/library/batch", map[string]any{
		"operationId":      "strip-solo-to-default",
		"baseRevision":     sum.Revision,
		"action":           "set_categories",
		"bookKeys":         []string{"fixture::b1"},
		"removeCategories": []string{"Solo"},
	}, http.StatusOK, nil)

	entryB1, ok := srv.Service().Store().GetShelfEntry("fixture::b1")
	if !ok || !slices.Equal(entryB1.Categories, []string{"默认"}) || entryB1.Category != "默认" {
		t.Fatalf("移空分类后书目未回退至默认: %+v", entryB1)
	}
	cfg2 := srv.Service().Store().Settings()
	if cfg2.Revision != cfg1.Revision+1 || !slices.Equal(cfg2.ShelfCategories, []string{"默认", "精选", "Solo"}) {
		t.Fatalf("set_categories 回退默认时未头插补回 settings.ShelfCategories: beforeRev=%d after=%+v", cfg1.Revision, cfg2)
	}
	var diskCfg AppSettings
	baselineCheck(t, readJSONFile(filepath.Join(root, "settings.json"), &diskCfg))
	if diskCfg.Revision != cfg2.Revision || !slices.Equal(diskCfg.ShelfCategories, []string{"默认", "精选", "Solo"}) {
		t.Fatalf("settings.json 磁盘持久化未同步补回默认分类: %+v", diskCfg)
	}
}

type blockingDetailRefreshSource struct {
	*stubSource
	blockNext atomic.Bool
	entered   chan struct{}
	release   chan struct{}
}

func (s *blockingDetailRefreshSource) GetMangaInfo(ctx context.Context, mangaURL string) (sources.MangaInfo, error) {
	if s.blockNext.CompareAndSwap(true, false) {
		s.entered <- struct{}{}
		select {
		case <-s.release:
		case <-ctx.Done():
			return sources.MangaInfo{}, ctx.Err()
		}
	}
	return s.stubSource.GetMangaInfo(ctx, mangaURL)
}

// TestSmartShelfRefreshConcurrentAckWatermarkAndInboxOfflineEdition 回归验证：
// 1. checkLibraryBook 拉取目录耗时期间若并发执行 POST /v1/library/updates/ack 推进了 LastViewedAtMs，publishRefresh 必须抬升本次新增章节的 AddedAtMs，确保新章保持 unviewed: true；
// 2. libraryUpdatesInbox 离线版本判定严格使用 m.chapterIdentity() + sameOfflineEdition（持 d.indexMu），旧无键离线副本绝不被带正式 EditionKey 的更新记录误认领。
func TestSmartShelfRefreshConcurrentAckWatermarkAndInboxOfflineEdition(t *testing.T) {
	root := t.TempDir()
	png := makeSamplePNG(t, 16, 16)
	baseStub := &stubSource{
		name:     "fixture",
		baseURL:  "https://jmcomic.invalid",
		detail:   sources.MangaInfo{Title: "并发水位线样书", MangaID: "ack1", URL: "ack1"},
		chapters: []sources.Chapter{{Title: "第 1 话", URL: "c1"}},
		pageURLs: map[string][]string{
			"c1": {guardMedia + "good"},
			"c2": {guardMedia + "good"},
		},
	}
	src := &blockingDetailRefreshSource{
		stubSource: baseStub,
		entered:    make(chan struct{}, 1),
		release:    make(chan struct{}),
	}

	srv, err := StartServer(ServiceOptions{
		DataDir:        root,
		GeneralSources: []sources.Source{src},
	})
	baselineCheck(t, err)
	t.Cleanup(srv.Stop)
	fixtureDownloadImages(srv.Service(), baseStub, png)

	bookKey := "fixture::ack1"
	baselineCheck(t, srv.Service().Store().UpsertShelf(ShelfEntry{
		SourceID:  "fixture",
		BookID:    "ack1",
		Title:     "并发水位线样书",
		Following: true,
	}))

	// 1. 首检建立基线。
	var started struct {
		TaskID string `json:"taskId"`
	}
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/library/refresh", map[string]any{
		"operationId": "refresh-init",
		"bookKeys":    []string{bookKey},
	}, http.StatusOK, &started)
	if rep := waitLibraryRefreshDone(t, srv, started.TaskID); rep.Checked != 1 || rep.Added != 0 {
		t.Fatalf("首检基线异常: %+v", rep)
	}

	// 2. 追加第 2 话并在 GetMangaDetail 中挂起，模拟检查中途用户并发调用 ack。
	baseStub.chapters = append(baseStub.chapters, sources.Chapter{Title: "第 2 话", URL: "c2"})
	src.blockNext.Store(true)

	doLoopbackJSON(t, srv, http.MethodPost, "/v1/library/refresh", map[string]any{
		"operationId": "refresh-concurrent-ack",
		"bookKeys":    []string{bookKey},
	}, http.StatusOK, &started)

	select {
	case <-src.entered:
	case <-time.After(3 * time.Second):
		t.Fatal("等待追更进入 GetMangaDetail 超时")
	}

	// 在 checkLibraryBook 已读取旧水位线（0）之后、publishRefresh 之前并发 ack 到未来水位线，复现 AddedAtMs <= LastViewedAtMs 窗口。
	futureAckMs := time.Now().UnixMilli() + 30_000
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/library/updates/ack", map[string]any{
		"seenThroughMs": futureAckMs,
	}, http.StatusOK, nil)

	close(src.release)
	if rep := waitLibraryRefreshDone(t, srv, started.TaskID); rep.Checked != 1 || rep.Added != 1 {
		t.Fatalf("并发追更报告异常: %+v", rep)
	}

	var inbox libraryUpdatesInboxResponse
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/library/updates", nil, http.StatusOK, &inbox)
	if len(inbox.Items) != 1 || inbox.LastViewedAtMs != futureAckMs ||
		!inbox.Items[0].Unviewed || inbox.UnviewedCount != 1 || inbox.Items[0].AddedAtMs <= futureAckMs {
		t.Fatalf("并发 ack 吞掉了尚未发布的新增章节未查看状态: %+v", inbox)
	}
	var sum librarySnapshot
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/library/summary", nil, http.StatusOK, &sum)
	if len(sum.Items) != 1 || sum.Items[0].NewlyAddedCount != 1 || sum.Items[0].UnviewedAddedCount != 1 {
		t.Fatalf("summary 未同步保留新增章节未查看计数: %+v", sum.Items)
	}

	// 3. 在磁盘写入 c2 的旧无键离线清单（EditionKey/ChapterKey 为空），验证正式版收件箱记录绝不误认领为 downloaded。
	addOfflineReadChapter(t, srv.Service(), "fixture", "ack1", "c2", 1, png)
	doLoopbackJSON(t, srv, http.MethodGet, "/v1/library/updates", nil, http.StatusOK, &inbox)
	if inbox.Items[0].Downloaded {
		t.Fatalf("带正式 EditionKey 的收件箱更新记录误认领了旧无键离线副本: %+v", inbox.Items[0])
	}

	// 将离线清单补齐为同一正式双键后，收件箱应精确识别 downloaded: true。
	m, ok := srv.Service().Downloader().LoadOfflineChapter(bookKey, "c2")
	if !ok {
		t.Fatal("读取测试离线清单失败")
	}
	m.ChapterTitle = inbox.Items[0].Title
	m.EditionKey = inbox.Items[0].EditionKey
	m.ChapterKey = inbox.Items[0].ChapterKey
	baselineCheck(t, writeJSONAtomic(srv.Service().Downloader().manifestPath(bookKey, "c2"), m))

	doLoopbackJSON(t, srv, http.MethodGet, "/v1/library/updates", nil, http.StatusOK, &inbox)
	if !inbox.Items[0].Downloaded {
		t.Fatalf("同正式版本完好离线副本未被收件箱识别为已下载: %+v", inbox.Items[0])
	}
}

// TestSmartShelfCleanupReaderBookKeyConcurrentAndMisplacedGuard 回归验证：
// 1. beginReader 入表即初始化只读 bookKey，即使 r.detail 尚未填充或并发打开阅读器，activeReaderBookSet 与 CleanupReadChapters 均零竞态识别活跃会话；
// 2. openReader 在线拉取清单期间及并发请求下，CleanupReadChapters(dryRun: false) 严格保护同书已读离线章节不删盘；
// 3. 错放在非标准目录的伪造 manifest.json 被 CleanupReadChapters 忽略，绝不误删。
func TestSmartShelfCleanupReaderBookKeyConcurrentAndMisplacedGuard(t *testing.T) {
	root := t.TempDir()
	png := makeSamplePNG(t, 24, 24)
	baseStub := &stubSource{
		name:    "clean_race",
		baseURL: "https://jmcomic.invalid",
		detail:  sources.MangaInfo{Title: "并发保护样书", MangaID: "r1", URL: "r1"},
		chapters: []sources.Chapter{
			{Title: "第 1 话", URL: "c1"},
			{Title: "第 2 话", URL: "c2"},
		},
		pageURLs: map[string][]string{
			"c1": {guardMedia + "good"},
			"c2": {guardMedia + "good"},
		},
	}
	lateSrc := &lateChapterSource{
		stubSource: baseStub,
		started:    make(chan context.Context, 4),
		release:    make(chan struct{}),
	}

	srv, err := StartServer(ServiceOptions{
		DataDir:        root,
		GeneralSources: []sources.Source{baseStub},
	})
	baselineCheck(t, err)
	t.Cleanup(srv.Stop)
	fixtureDownloadImages(srv.Service(), baseStub, png)

	svc := srv.Service()
	bookKey := "clean_race::r1"
	detail, err := svc.GetDetail(t.Context(), "clean_race", "r1")
	baselineCheck(t, err)

	// 下载第 1 话并标为已读（若无活跃阅读会话保护，keepRecent=0 时 c1 将成为待删除目标）。
	svc.Downloader().Enqueue(EnqueueDownloadRequest{
		SourceID: "clean_race",
		BookID:   "r1",
		Chapters: []ChapterSummary{detail.Chapters[0]},
	})
	waitDownloaderIdle(t, svc.Downloader())

	detail, err = svc.cachedCatalog("clean_race", "r1")
	baselineCheck(t, err)
	doLoopbackJSON(t, srv, http.MethodPost, "/v1/library/batch", map[string]any{
		"operationId":     "read-c1",
		"action":          "chapters",
		"mode":            "read",
		"sourceId":        "clean_race",
		"bookId":          "r1",
		"catalogRevision": detail.CatalogRevision,
		"stateRevision":   detail.StateRevision,
		"editionKey":      detail.Chapters[0].EditionKey,
		"chapterKeys":     []string{detail.Chapters[0].ChapterKey},
	}, http.StatusOK, nil)

	// 1. 验证 beginReader 刚创建会话、r.detail 尚未写入时 activeReaderBookSet 即可通过只读 bookKey 识别该书。
	book := svc.catalog.book(bookKey)
	book.Lock()
	earlySession, err := svc.beginReader(book, bookKey, 1)
	baselineCheck(t, err)
	if !svc.activeReaderBookSet()[bookKey] {
		book.Unlock()
		t.Fatal("r.detail 尚未赋值时 activeReaderBookSet 未通过 r.bookKey 识别活跃阅读会话")
	}
	svc.releaseReader(earlySession)
	book.Unlock()

	// 2. 塞入一个错放目录但内部 BookKey 写成 bookKey 的伪造清单，验证 CleanupReadChapters 忽略错放清单。
	misplacedDir := filepath.Join(svc.Downloader().root, StableHash("other::ghost"), StableHash("wrong-dir"))
	baselineCheck(t, os.MkdirAll(misplacedDir, 0o755))
	misplacedManifest := filepath.Join(misplacedDir, "manifest.json")
	baselineCheck(t, writeJSONAtomic(misplacedManifest, offlineChapterManifest{
		SchemaVersion: 1,
		BookKey:       bookKey,
		SourceID:      "clean_race",
		BookID:        "r1",
		ChapterID:     "c1",
		EditionKey:    detail.Chapters[0].EditionKey,
		ChapterKey:    detail.Chapters[0].ChapterKey,
		Revision:      "fake",
		Pages:         []offlinePageRecord{{ImageID: "p1", Index: 0, FileName: "0001.png", Bytes: 10}},
	}))

	// 3. 切换为慢清单源，后台发起 openReader 打开在线的第 2 话，在其挂起期间并发执行真实 CleanupReadChapters(dryRun: false)。
	svc.generalMap["clean_race"] = lateSrc
	detail, err = svc.cachedCatalog("clean_race", "r1")
	baselineCheck(t, err)

	openDone := make(chan error, 1)
	go func() {
		_, openErr := svc.openReader(t.Context(), readerOpen{
			SourceID:        "clean_race",
			BookID:          "r1",
			CatalogRevision: detail.CatalogRevision,
			EditionKey:      detail.Chapters[1].EditionKey,
			ChapterKey:      detail.Chapters[1].ChapterKey,
			OpenSeq:         2,
		})
		openDone <- openErr
	}()

	select {
	case <-lateSrc.started:
	case <-time.After(3 * time.Second):
		close(lateSrc.release)
		t.Fatal("等待 openReader 进入在线清单拉取超时")
	}

	cleanRes, err := svc.CleanupReadChapters(readCleanupRequest{
		DryRun:            false,
		KeepRecentPerBook: 0,
		ProtectBookmarked: true,
	})
	close(lateSrc.release)
	<-openDone
	baselineCheck(t, err)

	if cleanRes.CandidateChapters != 0 || cleanRes.ProtectedActiveSession != 1 {
		t.Fatalf("openReader 在途期间 CleanupReadChapters 未保护同书章节或误计入了错放清单: %+v", cleanRes)
	}
	if _, statErr := os.Stat(svc.Downloader().manifestPath(bookKey, "c1")); statErr != nil {
		t.Fatalf("活跃阅读中的已读离线章 c1 被误删: %v", statErr)
	}
	if _, statErr := os.Stat(misplacedManifest); statErr != nil {
		t.Fatalf("错放清单目录不应被 CleanupReadChapters 误删: %v", statErr)
	}
}

// TestSmartShelfWifiGateSnapshotWindowNoNetworkLeak 回归验证：
// nextQueuedJob 将任务置为 "downloading" 释放 d.mu 写盘、job.cancel 尚为 nil 的窗口期内触发 Wi-Fi 门控时，
// interruptDownloadingForGateLocked 仍标记 requeueOnGate=true，runJob 立即将任务安全退回 "queued"，严格 0 上游请求。
func TestSmartShelfWifiGateSnapshotWindowNoNetworkLeak(t *testing.T) {
	root := t.TempDir()
	var imageCalls atomic.Int64
	src := &reliabilitySource{
		stubSource: &stubSource{
			name:     "gate_win",
			baseURL:  "https://jmcomic.invalid",
			detail:   sources.MangaInfo{Title: "窗口竞态样书", MangaID: "g1", URL: "g1"},
			chapters: []sources.Chapter{{Title: "第 1 话", URL: "c1"}},
			pageURLs: map[string][]string{"c1": {guardMedia + "p1"}},
		},
	}

	srv, err := StartServer(ServiceOptions{
		DataDir:        root,
		GeneralSources: []sources.Source{src},
	})
	baselineCheck(t, err)
	t.Cleanup(srv.Stop)
	srv.Service().engine.SetJMImageReader(func(_ context.Context, _ string) ([]byte, error) {
		imageCalls.Add(1)
		return nil, fmt.Errorf("unexpected network fetch")
	})

	svc := srv.Service()
	d := svc.Downloader()
	detail, err := svc.GetDetail(t.Context(), "gate_win", "g1")
	baselineCheck(t, err)

	// 先在门控开启（仅 Wi-Fi + 非 Wi-Fi）下入队任务，使后台 workerLoop 不自动消费。
	doLoopbackJSON(t, srv, http.MethodPatch, "/v1/settings", map[string]any{
		"baseRevision": 0,
		"changes":      map[string]any{"downloadWifiOnly": true},
	}, http.StatusOK, nil)
	nonWifi := false
	d.SetNetworkState(&nonWifi, nil)

	tasks := d.Enqueue(EnqueueDownloadRequest{
		SourceID:  "gate_win",
		BookID:    "g1",
		BookTitle: detail.Title,
		CoverURL:  guardMedia + "cover",
		Chapters:  []ChapterSummary{detail.Chapters[0]},
	})
	if len(tasks) != 1 {
		t.Fatalf("入队失败: %+v", tasks)
	}
	taskID := tasks[0].TaskID

	// 模拟 nextQueuedJob 刚在 Wi-Fi 下选中任务（status="downloading", cancel=nil, requeueOnGate=false）并释放 d.mu 写快照的瞬间，
	// 网络切到蜂窝数据触发 interruptDownloadingForGateLocked，甚至随后又短暂波动，runJob 也不得发起任何网络请求。
	d.mu.Lock()
	job := d.jobs[taskID]
	job.task.Status = "downloading"
	job.cancel = nil
	job.requeueOnGate = false
	d.interruptDownloadingForGateLocked()
	requeuedFlag := job.requeueOnGate
	d.mu.Unlock()

	if !requeuedFlag {
		t.Fatal("job.cancel == nil 时 interruptDownloadingForGateLocked 未置 job.requeueOnGate = true")
	}

	src.manifestCalls.Store(0)
	imageCalls.Store(0)
	d.runJob(job)

	if src.manifestCalls.Load() != 0 || imageCalls.Load() != 0 {
		t.Fatalf("门控穿透发起了上游请求: manifest=%d image/cover=%d", src.manifestCalls.Load(), imageCalls.Load())
	}
	sum := d.Summary()
	if len(sum.Tasks) != 1 || sum.Tasks[0].Status != "queued" || !sum.WaitingForWifi {
		t.Fatalf("runJob 门控拦截后任务未安全退回 queued 挂起态: %+v", sum)
	}
}
