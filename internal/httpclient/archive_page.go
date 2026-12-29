package httpclient

import (
	"bytes"
	"context"
	"errors"
	"io"
	"os"
)

// 取图并行度不等于整张原图的内存预算。ZIP 每页最多暂存 2 MiB 正文，超过后按页落临时盘。
const archiveMemoryLimit = 2 << 20

type imageBuffer struct {
	memory bytes.Buffer
	file   *os.File
}

// Write 只用于 ZIP。按收到的实际字节切换，分块传输也不会将大图全部留在内存。
func (b *imageBuffer) Write(p []byte) (int, error) {
	if b.file == nil {
		if b.memory.Len()+len(p) <= archiveMemoryLimit {
			return b.memory.Write(p)
		}
		f, err := os.CreateTemp("", "jovecomic-page-*.tmp")
		if err != nil {
			return 0, err
		}
		b.file = f
		if _, err := b.memory.WriteTo(f); err != nil {
			return 0, err
		}
		b.memory = bytes.Buffer{}
	}
	return b.file.Write(p)
}

func (b *imageBuffer) source() io.ReaderAt {
	if b.file != nil {
		return b.file
	}
	return bytes.NewReader(b.memory.Bytes())
}

func (b *imageBuffer) Close() error {
	if b.file == nil {
		return nil
	}
	f := b.file
	b.file = nil
	return errors.Join(f.Close(), os.Remove(f.Name()))
}

type archiveFile struct {
	io.Reader
	io.Closer
}

// DownloadArchivePage 复用阅读的校验和重试。调用方必须在写入归档或放弃该页后关闭返回值。
func (e *Engine) DownloadArchivePage(ctx context.Context, rawURL, referer string) (io.ReadCloser, string, error) {
	b, kind, err := e.downloadVerified(ctx, rawURL, referer, true)
	if err != nil {
		return nil, "", err
	}
	if b.file == nil {
		return io.NopCloser(&b.memory), kind, nil
	}
	if _, err := b.file.Seek(0, io.SeekStart); err != nil {
		_ = b.Close()
		return nil, "", err
	}
	return archiveFile{b.file, b}, kind, nil
}
