package jmgo

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"hash/crc32"
	"image"
	"image/color"
	"image/gif"
	"image/jpeg"
	"image/png"
	"net/http"
	"testing"
)

func mediaGIF(t *testing.T) []byte {
	t.Helper()
	palette := color.Palette{color.Black, color.White}
	a := image.NewPaletted(image.Rect(0, 0, 2, 2), palette)
	b := image.NewPaletted(image.Rect(0, 0, 2, 2), palette)
	b.SetColorIndex(1, 0, 1)
	var buf bytes.Buffer
	if err := gif.EncodeAll(&buf, &gif.GIF{Image: []*image.Paletted{a, b}, Delay: []int{2, 3}}); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

func mediaJPEG(t *testing.T) []byte {
	t.Helper()
	var buf bytes.Buffer
	if err := jpeg.Encode(&buf, image.NewGray(image.Rect(0, 0, 3, 2)), nil); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

func mediaPNG(t *testing.T) []byte {
	t.Helper()
	im := image.NewNRGBA(image.Rect(0, 0, 2, 23))
	for y := 0; y < 23; y++ {
		im.SetNRGBA(0, y, color.NRGBA{R: uint8(y), A: 255})
		im.SetNRGBA(1, y, color.NRGBA{G: uint8(y), A: 255})
	}
	var buf bytes.Buffer
	if err := png.Encode(&buf, im); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

// 合成纯黑无损 WebP：不使用变换或缓存，五张码表各只有一个符号。
func mediaWebP(w, h int) []byte {
	data := []byte("RIFF\x16\x00\x00\x00WEBPVP8L\x09\x00\x00\x00\x2f\x00\x00\x00\x00\x88\x88\xfe\x07\x00")
	binary.LittleEndian.PutUint32(data[21:], uint32(w-1)|uint32(h-1)<<14)
	return data
}

func TestMediaSingleAndRenderOrder(t *testing.T) {
	data := mediaPNG(t)
	c := mediaClient(t, true, func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/photo/91/":
			fmt.Fprint(w, `<meta property="og:url" content="/photo/91/"><script>var series_id=0;var page_arr=['p.png'];var scramble_id=91;</script>
			<img id="album_photo_0" data-page="0" data-original="https://cdn-msp12.jmdanjonproxy.xyz/media/photos/91/p.png">`)
		case "/media/photos/91/p.png":
			if r.URL.Host != "cdn-msp12.jmdanjonproxy.xyz" || r.URL.RawQuery != "" {
				t.Error("不应改写图床或注入动态版本")
			}
			w.Write(data)
		default:
			t.Error("意外回源")
		}
	})
	a := Album{ID: "91", source: &albumRef{client: c, id: "91", episodes: []Episode{{PhotoID: "91"}}, count: 1}}
	pages, err := c.Pages(t.Context(), a, "91")
	if err != nil || len(pages) != 1 {
		t.Fatal(err)
	}
	out, err := c.ReadImage(t.Context(), pages[0])
	if err != nil {
		t.Fatal(err)
	}
	im, err := png.Decode(bytes.NewReader(out))
	if err != nil || im.Bounds() != image.Rect(0, 0, 2, 23) {
		t.Fatal("图片尺寸改变", err)
	}
	// 23 行切为十块，末尾五行应整体移到最前面，不可颠倒块内顺序。
	for y, want := range []int{18, 19, 20, 21, 22, 16, 17, 14, 15, 12, 13, 10, 11, 8, 9, 6, 7, 4, 5, 2, 3, 0, 1} {
		r, _, _, _ := im.At(0, y).RGBA()
		_, g, _, _ := im.At(1, y).RGBA()
		if int(r>>8) != want || int(g>>8) != want {
			t.Errorf("第 %d 行像素不符", y)
		}
	}
}

func TestMediaLayoutThresholds(t *testing.T) {
	for _, tc := range []struct {
		id   uint64
		want int
	}{
		{49, 0}, {50, 10}, {268849, 10}, {268850, 20}, {421925, 16}, {421926, 14},
	} {
		if got := pagePieces(tc.id, 50, "001"); got != tc.want {
			t.Errorf("%d: %d != %d", tc.id, got, tc.want)
		}
	}
}

func TestMediaContainers(t *testing.T) {
	ctx := t.Context()
	for ext, data := range map[string][]byte{
		".png": mediaPNG(t), ".jpeg": mediaJPEG(t), ".gif": mediaGIF(t), ".webp": mediaWebP(2, 3),
	} {
		p := pageImage{ext: ext}
		if got, err := p.render(ctx, data); err != nil || !bytes.Equal(got, data) {
			t.Errorf("%s 原图被改写或拒绝: %v", ext, err)
		}
		for _, end := range []int{0, len(data) / 2, len(data) - 1} {
			if got, err := p.render(ctx, data[:end]); !errors.Is(err, ErrUnavailable) || got != nil || (end == len(data)-1 && !errors.Is(err, ErrBrokenImage)) {
				t.Errorf("%s 的 %d 字节残片未拒绝", ext, end)
			}
		}
	}
	badCRC := mediaPNG(t)
	badCRC[len(badCRC)-13] ^= 1
	large := mediaPNG(t)
	binary.BigEndian.PutUint32(large[16:], 4097)
	binary.BigEndian.PutUint32(large[20:], 4096)
	binary.BigEndian.PutUint32(large[29:], crc32.ChecksumIEEE(large[12:29]))
	broken := mediaGIF(t)
	broken = append(broken[:len(broken)-5:len(broken)-5], 0, 0x3b)
	// VP8X 画布仅 1×1，实际帧更大，不能仅相信配置头就展开像素。
	extended := []byte("RIFF\x28\x00\x00\x00WEBPVP8X\x0a\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00")
	extended = append(extended, mediaWebP(2, 3)[12:]...)
	badChunk := mediaWebP(2, 3)
	binary.LittleEndian.PutUint32(badChunk[16:], 0xffffffff)
	for _, tc := range []struct {
		ext    string
		pieces int
		data   []byte
	}{
		{".png", 0, mediaJPEG(t)}, {".jpg", 0, []byte("<html></html>")}, {".gif", 0, broken},
		{".png", 10, badCRC}, {".png", 0, large}, {".jpeg", 10, mediaJPEG(t)},
		{".webp", 0, extended}, {".webp", 0, badChunk}, {".webp", 0, mediaWebP(4097, 4096)},
	} {
		p := pageImage{ext: tc.ext, pieces: tc.pieces}
		if got, err := p.render(ctx, tc.data); !errors.Is(err, ErrUnavailable) || got != nil || (bytes.Equal(tc.data, large) && errors.Is(err, ErrBrokenImage)) {
			t.Errorf("未拒绝异常图片 %s: %v", tc.ext, err)
		}
	}
}

func TestMediaGIFBudget(t *testing.T) {
	data := mediaGIF(t)
	pos := bytes.Index(data, []byte{0x2c, 0, 0, 0, 0, 2, 0, 2, 0})
	if pos < 0 || !gifWithinBudget(data) {
		t.Fatal("双帧样本无效")
	}
	for _, ext := range [][]byte{{0x21, 0x01, 0}, {0x21, 0xff, 0}} {
		bad := append(bytes.Clone(data[:pos]), ext...)
		if gifWithinBudget(append(bad, data[pos:]...)) {
			t.Fatal("不完整扩展块通过预检")
		}
	}
	// 首帧耗尽预算，必须在分配所有帧之前发现第二帧超限。
	binary.LittleEndian.PutUint16(data[pos+5:], 4096)
	binary.LittleEndian.PutUint16(data[pos+7:], 4096)
	if gifWithinBudget(data) {
		t.Fatal("未限制动画总像素")
	}
}

func TestMediaRenderCancellation(t *testing.T) {
	for range cap(renderSlots) {
		renderSlots <- struct{}{}
		defer func() { <-renderSlots }()
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	p := pageImage{ext: ".png", pieces: 10}
	if _, err := p.render(ctx, mediaPNG(t)); err != context.Canceled {
		t.Fatal("等待解码时不响应取消", err)
	}
	out := imageOutput{ctx: ctx}
	if _, err := out.Write([]byte{1}); err != context.Canceled {
		t.Fatal("编码时不响应取消", err)
	}
}
