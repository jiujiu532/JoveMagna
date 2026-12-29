package httpclient

import (
	"bytes"
	"errors"
	"image"
	"image/png"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"testing"
)

func TestArchivePageSpill(t *testing.T) {
	var encoded bytes.Buffer
	enc := png.Encoder{CompressionLevel: png.NoCompression}
	if err := enc.Encode(&encoded, image.NewGray(image.Rect(0, 0, 2048, 1024))); err != nil {
		t.Fatal(err)
	}
	if encoded.Len() <= archiveMemoryLimit {
		t.Fatal("样本没有触发临时文件")
	}
	small := originalImages(t)["png"]
	host := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/small" {
			_, _ = w.Write(small)
			return
		}
		w.(http.Flusher).Flush()
		_, _ = w.Write(encoded.Bytes())
	}))
	defer host.Close()
	engine := NewEngine(4)
	for _, path := range []string{"/small", "/large"} {
		r, kind, err := engine.DownloadArchivePage(t.Context(), host.URL+path, "")
		if err != nil || kind != "image/png" {
			t.Fatalf("%s 图片未通过验证：%v，%s", path, err, kind)
		}
		want := small
		var tmp string
		file, spilled := r.(archiveFile)
		if spilled {
			tmp = file.Reader.(*os.File).Name()
			want = encoded.Bytes()
		}
		got, readErr := io.ReadAll(r)
		if err := r.Close(); err != nil || readErr != nil || !bytes.Equal(got, want) || spilled != (path == "/large") {
			t.Fatalf("%s 暂存介质、原图或关闭不符：%v / %v", path, readErr, err)
		}
		if tmp != "" {
			if _, err := os.Stat(tmp); !errors.Is(err, os.ErrNotExist) {
				t.Fatal("关闭后仍有临时图片")
			}
		}
	}
}

func TestArchiveBufferBoundary(t *testing.T) {
	b := new(imageBuffer)
	defer b.Close()
	block := bytes.Repeat([]byte{0x5a}, archiveMemoryLimit)
	if _, err := b.Write(block); err != nil || b.file != nil {
		t.Fatal("临界值应留在内存")
	}
	if _, err := b.Write([]byte{0x42}); err != nil || b.file == nil || b.memory.Cap() != 0 {
		t.Fatal("越过预算后未释放内存")
	}
	var boundary [2]byte
	if _, err := b.source().ReadAt(boundary[:], archiveMemoryLimit-1); err != nil || boundary != [2]byte{0x5a, 0x42} {
		t.Fatal("暂存切换时出现字节丢失或乱序")
	}
}
