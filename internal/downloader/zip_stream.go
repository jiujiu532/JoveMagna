package downloader

import (
	"archive/zip"
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"strings"
	"time"

	"golang.org/x/sync/errgroup"

	"jovecomic/internal/httpclient"
)

const (
	zipChapterWindow = 4
	zipPageWindow    = 32 // 覆盖默认主机窗口，实际取图仍受共享限流器和阅读预留约束
	zipFetchTimeout  = 15 * time.Second
)

// ZIPSourceError 只向客户端描述清单位置，不暴露底层请求地址。
type ZIPSourceError struct {
	message string
	cause   error
}

func (e *ZIPSourceError) Error() string { return e.message }
func (e *ZIPSourceError) Unwrap() error { return e.cause }

type zipPage struct {
	name string
	data io.ReadCloser
	last bool
}

// StreamZip 并行解析和取图，按输入章、页顺序写 Store。出错时调用方必须丢弃已写出的内容。
func StreamZip(ctx context.Context, w io.Writer, engine *httpclient.Engine, mangaTitle string, src SourceAdapter, chapters []ChapterInput) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if len(chapters) == 0 {
		return errors.New("未选择章节")
	}
	if err := CheckChapterPaths(chapters); err != nil {
		return err
	}
	mangaDir := SanitizeFilename(mangaTitle)
	referer := strings.TrimRight(src.BaseURL(), "/") + "/"
	group, work := errgroup.WithContext(ctx)

	// 先按序占位再启动下载。写入中的一页也占用窗口，慢首页不会让后续图片无限堆积。
	pages := make(chan chan zipPage, zipPageWindow-1)
	group.Go(func() error { return writeZipPages(work, w, pages) })

	// 每章的地址清单只在入窗后解析；当前章所有页入队才复用它的槽位。
	var plans [zipChapterWindow]chan []string
	resolve := func(i int) {
		ready := make(chan []string, 1)
		plans[i%zipChapterWindow] = ready
		group.Go(func() error {
			fetch, cancel := context.WithTimeout(work, zipFetchTimeout)
			defer cancel()
			images, err := src.GetChapterImages(fetch, chapters[i].URL)
			if err == nil {
				err = fetch.Err()
			}
			if err != nil {
				return &ZIPSourceError{fmt.Sprintf("第 %d 章解析失败", i+1), err}
			}
			if len(images) == 0 {
				return &ZIPSourceError{fmt.Sprintf("第 %d 章没有图片", i+1), nil}
			}
			ready <- images
			return nil
		})
	}
	for i := range min(zipChapterWindow, len(chapters)) {
		resolve(i)
	}

queue:
	for i, ch := range chapters {
		var images []string
		select {
		case <-work.Done():
			break queue
		case images = <-plans[i%zipChapterWindow]:
		}
		dir := chapterDir(ch.Title)
		for j, raw := range images {
			ready := make(chan zipPage)
			select {
			case <-work.Done():
				break queue
			case pages <- ready:
			}
			group.Go(func() error {
				if strings.TrimSpace(raw) == "" {
					return &ZIPSourceError{fmt.Sprintf("第 %d 章第 %d 页没有图片地址", i+1, j+1), nil}
				}
				// 取图超时从获得主机额度后开始，排队时仍响应整包取消。
				data, kind, err := openZipImage(work, engine, src, raw, referer)
				if err != nil {
					var local *os.PathError
					if errors.As(err, &local) {
						return err
					}
					return &ZIPSourceError{fmt.Sprintf("第 %d 章第 %d 页下载失败", i+1, j+1), err}
				}
				ext := strings.TrimPrefix(kind, "image/")
				if ext == "jpeg" {
					ext = "jpg"
				}
				name := fmt.Sprintf("%s/%s/%03d.%s", mangaDir, dir, j+1, ext)
				// 无缓冲交接：写入方接手后负责关闭；取消时尚未交接的页由取图方释放。
				select {
				case ready <- zipPage{name, data, j == len(images)-1}:
					return nil
				case <-work.Done():
					_ = data.Close()
					return work.Err()
				}
			})
		}
		if next := i + zipChapterWindow; next < len(chapters) {
			resolve(next)
		}
	}
	close(pages)
	if err := group.Wait(); err != nil {
		return err
	}
	return ctx.Err()
}

func openZipImage(ctx context.Context, engine *httpclient.Engine, src SourceAdapter, raw, referer string) (io.ReadCloser, string, error) {
	if data, kind, ok := cachedPage(src, raw); ok {
		if len(data) == 0 {
			return nil, "", io.ErrUnexpectedEOF
		}
		return io.NopCloser(bytes.NewReader(data)), kind, nil
	}
	return engine.DownloadArchivePage(ctx, raw, referer)
}

func writeZipPages(ctx context.Context, w io.Writer, pages <-chan chan zipPage) error {
	zw := zip.NewWriter(w)
	for ready := range pages {
		var page zipPage
		select {
		case <-ctx.Done():
			return ctx.Err()
		case page = <-ready:
		}
		if err := ctx.Err(); err != nil {
			_ = page.data.Close()
			return err
		}
		entry, err := zw.CreateHeader(&zip.FileHeader{Name: page.name, Method: zip.Store})
		if err == nil {
			_, err = io.Copy(entry, page.data)
		}
		if closeErr := page.data.Close(); err == nil {
			err = closeErr
		}
		if err != nil {
			return err
		}
		if page.last {
			if err := zw.Flush(); err != nil {
				return err
			}
		}
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	return zw.Close()
}
