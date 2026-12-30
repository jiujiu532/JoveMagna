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

// ArchiveBuffer 复用分页缓冲的溢写策略。小型整包不产生临时文件，大包也不随页数占用内存。
// 调用方先写完整个 ZIP，再调用 Seal 一次；不论成功与否都须 Close。
type ArchiveBuffer struct{ imageBuffer }

func (b *ArchiveBuffer) Seal() (io.Reader, int64, error) {
	if b.file == nil {
		return bytes.NewReader(b.memory.Bytes()), int64(b.memory.Len()), nil
	}
	// 写文件必须先成功关闭，再从头只读打开；关闭或读取元数据失败都不能发送 200。
	f := b.file
	b.file = nil
	if err := f.Close(); err != nil {
		_ = os.Remove(f.Name())
		return nil, 0, err
	}
	reader, err := os.Open(f.Name())
	if err != nil {
		_ = os.Remove(f.Name())
		return nil, 0, err
	}
	b.file = reader
	info, err := reader.Stat()
	if err != nil {
		return nil, 0, err
	}
	return reader, info.Size(), nil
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
