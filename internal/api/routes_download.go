package api

import (
	"context"
	"errors"
	"fmt"
	"hash/crc32"
	"io"
	"net/http"
	"net/url"
	"os"
	"strconv"

	"jovecomic/internal/downloader"
	"jovecomic/internal/store"
)

func (s *Server) handleDownloadStart(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Title    string                    `json:"title"`
		MangaURL string                    `json:"manga_url"`
		Source   string                    `json:"source"`
		Chapters []downloader.ChapterInput `json:"chapters"`
	}
	if err := decodeJSON(r, &body); err != nil || len(body.Chapters) == 0 {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "请提供有效的章节清单"})
		return
	}
	if err := downloader.CheckChapterPaths(body.Chapters); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
		return
	}
	src := s.findSource(body.Source)
	if src == nil {
		src = s.findSource(body.MangaURL)
	}
	if src == nil && len(body.Chapters) > 0 {
		src = s.findSource(body.Chapters[0].URL)
	}
	if src == nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "未找到对应的漫画来源"})
		return
	}

	c := s.cfg.Get()
	s.dl.UpdateConcurrency(c.ChapterConcurrency, c.ImageConcurrency)
	count := s.dl.Enqueue(body.Chapters, body.Title, body.MangaURL, s.downloadSource(src), c.DownloadDir)
	if count == 0 {
		writeJSON(w, http.StatusConflict, map[string]string{"error": "目标章节正在下载或与其他任务重名，请检查队列和保存位置"})
		return
	}

	fromCh := downloader.ExtractChapterNumber(body.Chapters[0].Title)
	toCh := downloader.ExtractChapterNumber(body.Chapters[len(body.Chapters)-1].Title)
	s.favs.AddDownloadLog(store.DownloadLogEntry{
		MangaTitle:  body.Title,
		Source:      src.Name(),
		FromChapter: fromCh,
		ToChapter:   toCh,
		Count:       count,
		Type:        "disk",
	})
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "count": count})
}

func (s *Server) handleDownloadStatus(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, s.dl.Status())
}

// handleDownloadEvents streams real-time download speed & task progress over SSE.
func (s *Server) handleDownloadEvents(w http.ResponseWriter, r *http.Request) {
	flusher, ok := w.(http.Flusher)
	if !ok {
		http.Error(w, "streaming unsupported", http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("Cache-Control", "private, no-store")
	w.Header().Set("Connection", "keep-alive")
	w.Header().Set("X-Accel-Buffering", "no")

	ch := s.dl.Subscribe()
	defer s.dl.Unsubscribe(ch)

	// Send initial snapshot immediately
	if raw, err := jsonMarshal(s.dl.Status()); err == nil {
		_, _ = fmt.Fprintf(w, "data: %s\n\n", raw)
		flusher.Flush()
	}

	ctx := r.Context()
	for {
		select {
		case <-ctx.Done():
			return
		case msg := <-ch:
			_, _ = fmt.Fprintf(w, "data: %s\n\n", msg)
			flusher.Flush()
		}
	}
}

func (s *Server) handleDownloadPause(w http.ResponseWriter, r *http.Request) {
	id, _ := strconv.Atoi(r.PathValue("id"))
	s.dl.PauseTask(id)
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleDownloadResume(w http.ResponseWriter, r *http.Request) {
	id, _ := strconv.Atoi(r.PathValue("id"))
	s.dl.ResumeTask(id)
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleDownloadCancel(w http.ResponseWriter, r *http.Request) {
	id, _ := strconv.Atoi(r.PathValue("id"))
	s.dl.CancelTask(id)
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleDownloadCancelAll(w http.ResponseWriter, r *http.Request) {
	s.dl.CancelAll()
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleDownloadClearFinished(w http.ResponseWriter, r *http.Request) {
	s.dl.ClearFinished()
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleDownloadZip(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "private, no-store")
	var body struct {
		Title    string                    `json:"title"`
		MangaURL string                    `json:"manga_url"`
		Source   string                    `json:"source"`
		Chapters []downloader.ChapterInput `json:"chapters"`
	}
	if err := decodeJSON(r, &body); err != nil || len(body.Chapters) == 0 {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "请提供有效的章节清单"})
		return
	}
	if err := downloader.CheckChapterPaths(body.Chapters); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
		return
	}
	src := s.findSource(body.Source)
	if src == nil {
		src = s.findSource(body.MangaURL)
	}
	if src == nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "未找到对应的漫画来源"})
		return
	}

	// 先完整生成并关闭归档，避免缺页或磁盘写入失败后仍返回 200。
	ctx := r.Context()
	tmp, err := os.CreateTemp("", "jovecomic-*.zip")
	if err != nil {
		writeZipError(w, err)
		return
	}
	defer os.Remove(tmp.Name())
	checksum := crc32.NewIEEE()
	err = downloader.StreamZip(ctx, io.MultiWriter(tmp, checksum), s.engine, body.Title, s.downloadSource(src), body.Chapters)
	if closeErr := tmp.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		writeZipError(w, err)
		return
	}
	archive, err := os.Open(tmp.Name())
	if err != nil {
		writeZipError(w, err)
		return
	}
	defer archive.Close()
	info, err := archive.Stat()
	if err != nil || info.Size() == 0 {
		writeZipError(w, err)
		return
	}
	if err := ctx.Err(); err != nil {
		writeZipError(w, err)
		return
	}

	safeName := downloader.SanitizeFilename(body.Title) + ".zip"
	w.Header().Set("Content-Type", "application/zip")
	w.Header().Set("Content-Disposition", fmt.Sprintf("attachment; filename*=UTF-8''%s", url.PathEscape(safeName)))
	w.Header().Set("Content-Length", strconv.FormatInt(info.Size(), 10))
	w.Header().Set("X-Archive-CRC32", fmt.Sprintf("%08x", checksum.Sum32()))
	w.Header().Set("X-Accel-Buffering", "no")
	if _, err := io.CopyN(zipResponse{ctx, w}, archive, info.Size()); err != nil || ctx.Err() != nil {
		// 已开始发送后不能改写为 JSON，客户端通过长度识别中断。
		return
	}

	// 仅记录已生成并写出响应的请求，不代表浏览器已保存文件。
	s.favs.AddDownloadLog(store.DownloadLogEntry{
		MangaTitle:  body.Title,
		Source:      src.Name(),
		FromChapter: downloader.ExtractChapterNumber(body.Chapters[0].Title),
		ToChapter:   downloader.ExtractChapterNumber(body.Chapters[len(body.Chapters)-1].Title),
		Count:       len(body.Chapters),
		Type:        "zip",
	})
}

func writeZipError(w http.ResponseWriter, err error) {
	status, message := http.StatusInternalServerError, "无法生成压缩包，请检查服务器临时空间后重试"
	var sourceErr *downloader.ZIPSourceError
	switch {
	case errors.Is(err, context.Canceled):
		status, message = http.StatusRequestTimeout, "压缩包请求已取消"
	case errors.Is(err, context.DeadlineExceeded):
		status, message = http.StatusGatewayTimeout, "生成压缩包超时，请重试"
	case errors.As(err, &sourceErr):
		status, message = http.StatusBadGateway, sourceErr.Error()+"，未生成压缩包，请重试"
	}
	writeJSON(w, status, map[string]string{"error": message})
}

// 分块检查请求上下文，登录失效时不再继续发送后续内容。
type zipResponse struct {
	ctx context.Context
	w   io.Writer
}

func (z zipResponse) Write(p []byte) (int, error) {
	if err := z.ctx.Err(); err != nil {
		return 0, err
	}
	return z.w.Write(p)
}

func (s *Server) handleDownloadLogs(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, s.dl.Logs())
}

func (s *Server) handleDownloadHistory(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, s.favs.GetDownloadLog())
}

func (s *Server) handleDownloadHistoryClear(w http.ResponseWriter, r *http.Request) {
	s.favs.ClearDownloadLog()
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}
