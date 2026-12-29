package api

import (
	"archive/zip"
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"testing"
	"time"

	"jovecomic/internal/downloader"
	"jovecomic/internal/sources"
)

// 两个接口的预期文件名独立于下载器实现，磁盘页号四位，ZIP 三位。
func baselineName(i int, op string) string {
	width := 4
	if op == "zip" {
		width = 3
	}
	return fmt.Sprintf("sample/第%02d话/%0*d.png", i/baselinePages+1, width, i%baselinePages+1)
}

func (b baselineRun) download(t *testing.T, op string) {
	// 显式传同一份三章清单，不使用两种客户端的默认选择范围。
	payload, err := json.Marshal(map[string]any{"title": "sample", "manga_url": b.base + "/a", "source": b.id, "chapters": b.chapters})
	if err != nil {
		t.Fatal("生成下载请求失败")
	}
	root := b.server.cfg.Get().DownloadDir
	state := "cold"
	if b.scenario == "read_cache" {
		state = "read_cache"
	}
	if b.scenario == "existing" || b.scenario == "fragment" {
		state = b.scenario
		for i, data := range b.pages {
			if b.scenario == "fragment" {
				if i != baselineFault {
					continue
				}
				data = data[:64]
			}
			path := filepath.Join(root, baselineName(i, op))
			if os.MkdirAll(filepath.Dir(path), 0o700) != nil || os.WriteFile(path, data, 0o600) != nil {
				t.Fatal("写入已有文件样本失败")
			}
		}
	}
	b.server.favs.Add("sample", b.base+"/a", "", b.id, "")
	fields := map[string]any{"expected_pages": len(b.pages), "expected": "complete"}
	switch b.scenario {
	case "missing":
		fields["expected"] = "failure"
	case "cancel":
		fields["expected"] = "cancelled"
	}
	var files []baselineFile
	var reportedOK bool
	// 即使清单比对、CRC 或终态等待提前失败，也要把样本留在分母中。
	defer func() {
		if t.Failed() {
			fields["sample_failed"] = true
			fields["complete"] = false
			fields["false_success"] = reportedOK
			delete(fields, "valid_bytes_per_s")
		}
		b.report(t, op, state, fields)
	}()
	if op == "disk" {
		reportedOK = b.disk(t, payload, fields)
		files = baselineDiskFiles(t, root)
	} else {
		b.begin()
		w := b.serve(t, "/api/download/zip", payload)
		fields["http_status"], fields["route_us"] = w.Code, w.since(b.start)
		reportedOK = w.Code == 200
		if reportedOK {
			fields["zip_bytes"] = w.Body.Len()
			if !w.first.IsZero() {
				fields["first_write_us"] = w.first.Sub(b.start).Microseconds()
			}
			files = baselineZipFiles(t, w.Body.Bytes())
		} else if b.scenario != "missing" || w.Code < 400 {
			t.Fatalf("意外的 ZIP 响应 HTTP %d", w.Code)
		}
	}
	var valid, size int
	if op == "disk" || reportedOK {
		valid, size = b.checkPages(t, op, files)
	}
	elapsed := time.Since(b.start)
	complete := valid == len(b.pages)
	fields["verified_us"], fields["valid_pages"], fields["valid_bytes"] = elapsed.Microseconds(), valid, size
	fields["complete"], fields["false_success"] = complete, reportedOK && !complete
	if complete && elapsed > 0 {
		fields["valid_bytes_per_s"] = int64(float64(size) / elapsed.Seconds())
	}
	counts := b.snapshot()
	switch b.scenario {
	case "missing":
		if counts.Errors == 0 || reportedOK || (op == "disk" && valid != len(b.pages)-1) {
			t.Error("永久缺页故障与预期不符")
		}
	case "cancel":
		if reportedOK || valid != len(b.pages)-baselinePages {
			t.Error("取消后应仅交付前两章")
		}
	case "fragment":
		if !reportedOK || !complete || counts.Requests != len(b.pages) {
			t.Error("残片必须重新下载并核验全部原图")
		}
	default:
		if !reportedOK || !complete || (state == "existing" && counts.Requests != 0) {
			t.Error("预期完整下载或已有文件复用失败")
		}
	}
}

func (b baselineRun) checkFailedUpdate(t *testing.T) {
	t.Helper()
	// 第三章完成后，按地址补回失败的第二章，即使来源修改标题；不补本人未请求的番外。
	b.chapters = append(b.chapters, sources.Chapter{Title: "序章", URL: b.base + "/extra"})
	for _, title := range []string{b.chapters[1].Title, "番外"} {
		b.chapters[1].Title = title
		var result struct {
			Updates []struct {
				Chapters []downloader.ChapterInput `json:"new_chapters"`
			}
		}
		b.request(t, "/api/favorites/check-updates", []byte("{}"), &result)
		if len(result.Updates) != 1 || len(result.Updates[0].Chapters) != 1 {
			t.Fatalf("追更未准确列出失败章节：%s", title)
		}
		if ch := result.Updates[0].Chapters[0]; ch.URL != b.chapters[1].URL || ch.Title != title {
			t.Errorf("追更补列章节或标题不符：%s", title)
		}
	}
}

func (b baselineRun) disk(t *testing.T, payload []byte, fields map[string]any) bool {
	dl := b.server.dl
	dl.ClearFinished()
	dl.SetOnChapterComplete(b.server.favs.UpdateDownloadHistory)
	defer dl.SetOnChapterComplete(nil)
	updates := dl.Subscribe()
	defer dl.Unsubscribe(updates)
	deadline := time.After(10 * time.Second)
	var ack struct{ Count int }
	b.begin()
	w := b.request(t, "/api/download", payload, &ack)
	fields["enqueue_us"] = w.since(b.start)
	if ack.Count != len(b.chapters) {
		t.Fatal("入队章节数不符")
	}
	if b.scenario == "mixed" || b.scenario == "cancel" {
		select {
		case <-b.blocked:
		case <-deadline:
			t.Fatal("未等到在途图片")
		}
		if b.scenario == "mixed" {
			fields["concurrent_read"] = b.firstPage(t, 0)
			b.release <- struct{}{}
		} else {
			id := dl.Status().Tasks[baselineChapters-1].ID
			b.request(t, fmt.Sprintf("/api/download/cancel/%d", id), []byte("{}"), nil)
		}
	}
	// 入队后可能尚无工作协程开始，不能仅凭 Running=false 判断已结束。
	for {
		status := dl.Status()
		cancelled := 0
		for _, task := range status.Tasks {
			if task.Status == downloader.StatusCancelled {
				cancelled++
			}
		}
		if !status.Running && status.Done+status.Failed+cancelled == len(b.chapters) {
			fields["terminal_us"] = time.Since(b.start).Microseconds()
			fields["done"], fields["failed"], fields["cancelled"] = status.Done, status.Failed, cancelled
			history := b.server.favs.GetAll("")[0].DownloadHistory
			if history == nil || len(history.Chapters) != status.Done {
				t.Fatal("完成记录与队列终态不符")
			}
			for _, task := range status.Tasks {
				if slices.Contains(history.Chapters, task.ChapterNum) != (task.Status == downloader.StatusCompleted) {
					t.Fatal("任务终态和对应章节的完成记录不符")
				}
			}
			if (b.scenario == "cancel" && cancelled != 1) || (b.scenario == "missing" && status.Failed != 1) {
				t.Error("未得到预期的取消或失败终态")
			}
			return status.Done == len(b.chapters)
		}
		select {
		case <-updates:
		case <-deadline:
			dl.CancelAll()
			t.Fatal("等待下载终态超时")
		}
	}
}

type baselineFile struct {
	name string
	data []byte
}

func baselineDiskFiles(t *testing.T, root string) []baselineFile {
	dir := os.DirFS(root)
	var files []baselineFile
	err := fs.WalkDir(dir, ".", func(path string, entry fs.DirEntry, err error) error {
		if err != nil || entry.IsDir() {
			return err
		}
		data, err := fs.ReadFile(dir, path)
		files = append(files, baselineFile{path, data})
		return err
	})
	if err != nil {
		t.Fatal("读取落盘清单失败")
	}
	return files
}

func baselineZipFiles(t *testing.T, raw []byte) []baselineFile {
	z, err := zip.NewReader(bytes.NewReader(raw), int64(len(raw)))
	if err != nil {
		t.Fatal("ZIP 格式错误")
	}
	var files []baselineFile
	for _, file := range z.File {
		r, err := file.Open()
		if err != nil {
			t.Fatal("无法打开 ZIP 条目")
		}
		data, err := io.ReadAll(r)
		if r.Close() != nil || err != nil {
			t.Fatal("ZIP 条目读取或 CRC 校验失败")
		}
		files = append(files, baselineFile{file.Name, data})
	}
	return files
}

func (b baselineRun) checkPages(t *testing.T, op string, files []baselineFile) (valid, size int) {
	// 磁盘按路径字典序遍历，ZIP 必须保持归档顺序；不排序修复、不按文件大小判定。
	for i, want := range b.pages {
		if len(files) == 0 || files[0].name != baselineName(i, op) {
			if (b.scenario == "missing" && i == baselineFault) || (b.scenario == "cancel" && i >= len(b.pages)-baselinePages) {
				continue
			}
			t.Fatalf("第 %d 页缺失或顺序不符", i+1)
		}
		got := files[0].data
		files = files[1:]
		if b.scenario == "fragment" && i == baselineFault && bytes.Equal(got, want[:64]) {
			continue
		}
		if !bytes.Equal(got, want) {
			t.Fatalf("第 %d 页内容不符", i+1)
		}
		valid++
		size += len(got)
	}
	if len(files) != 0 {
		t.Fatal("存在多余或重复页面")
	}
	return valid, size
}
