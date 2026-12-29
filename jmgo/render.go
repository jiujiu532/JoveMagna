package jmgo

import (
	"bytes"
	"context"
	"crypto/md5"
	"encoding/binary"
	"encoding/hex"
	"image"
	"image/draw"
	"image/gif"
	"image/jpeg"
	"image/png"
	"io"
	"strconv"

	"golang.org/x/image/webp"
)

const maxImagePixels = 16 << 20

// 按 jmapi-go v0.1.0 image_decode.go 的公开静态图布局适配。
func pagePieces(id, threshold uint64, stem string) int {
	if id < threshold {
		return 0
	}
	if id < 268850 {
		return 10
	}
	mod := 10
	if id >= 421926 {
		mod = 8
	}
	// 取十六进制文本的最后一个字符，不是其数值。MD5 仅用于选择布局。
	sum := md5.Sum([]byte(strconv.FormatUint(id, 10) + stem))
	h := hex.EncodeToString(sum[:])
	return (int(h[len(h)-1])%mod + 1) * 2
}

// 原图也需独立校验，统一限制驻留的解码缓冲数量。
var renderSlots = make(chan struct{}, 2)

type imageInput struct {
	ctx context.Context
	src *bytes.Reader
}

func (r imageInput) Read(p []byte) (int, error) {
	if err := r.ctx.Err(); err != nil {
		return 0, err
	}
	return r.src.Read(p)
}

type imageOutput struct {
	ctx context.Context
	buf bytes.Buffer
}

func (w *imageOutput) Write(p []byte) (int, error) {
	if err := w.ctx.Err(); err != nil {
		return 0, err
	}
	if len(p) > maxImageBytes-w.buf.Len() {
		return 0, ErrUnavailable
	}
	return w.buf.Write(p)
}

func (p *pageImage) render(ctx context.Context, data []byte) ([]byte, error) {
	if len(data) == 0 || len(data) > maxImageBytes {
		return nil, ErrUnavailable
	}
	select {
	case renderSlots <- struct{}{}:
		defer func() { <-renderSlots }()
	case <-ctx.Done():
		return nil, ctx.Err()
	}
	src, err := p.decode(ctx, data)
	if ctx.Err() != nil {
		return nil, ctx.Err()
	}
	if err != nil {
		return nil, err
	}
	if p.pieces == 0 {
		return data, nil
	}
	// 逆序搬移整块，余数归输出首块。仅需排版的静态图转换为无损 PNG。
	w, h := src.Bounds().Dx(), src.Bounds().Dy()
	dst := image.NewNRGBA(image.Rect(0, 0, w, h))
	for i, y := 0, 0; i < p.pieces; i++ {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		size := h / p.pieces
		if i == 0 {
			size += h % p.pieces
		}
		draw.Draw(dst, image.Rect(0, y, w, y+size), src, src.Bounds().Min.Add(image.Pt(0, h-y-size)), draw.Src)
		y += size
	}
	out := imageOutput{ctx: ctx}
	enc := png.Encoder{CompressionLevel: png.BestSpeed}
	err = enc.Encode(&out, dst)
	if ctx.Err() != nil {
		return nil, ctx.Err()
	}
	if err != nil {
		return nil, ErrUnavailable
	}
	return out.buf.Bytes(), nil
}

func (p *pageImage) decode(ctx context.Context, data []byte) (image.Image, error) {
	// 只调用清单指定的解码器，不依赖调用方注册的格式或响应 MIME。
	var config func(io.Reader) (image.Config, error)
	var decode func(io.Reader) (image.Image, error)
	switch p.ext {
	case ".jpg", ".jpeg":
		config, decode = jpeg.DecodeConfig, jpeg.Decode
	case ".png":
		config, decode = png.DecodeConfig, png.Decode
	case ".gif":
		config = gif.DecodeConfig
	case ".webp":
		config, decode = webp.DecodeConfig, webp.Decode
	default:
		return nil, ErrUnavailable
	}
	r := imageInput{ctx: ctx, src: bytes.NewReader(data)}
	cfg, err := config(r)
	if err != nil || cfg.Width <= 0 || cfg.Height <= 0 || cfg.Height < p.pieces || cfg.Width > maxImagePixels/cfg.Height {
		return nil, ErrUnavailable
	}
	// 仅在已识别格式和尺寸后标记残片，不能把 HTML、预算超限或不支持的布局交给调用方重取。
	r.src.Reset(data)
	switch p.ext {
	case ".jpg", ".jpeg":
		if !bytes.HasSuffix(data, []byte("\xff\xd9")) {
			return nil, ErrBrokenImage
		}
	case ".gif":
		if data[len(data)-1] != 0x3b {
			return nil, ErrBrokenImage
		}
		if p.pieces != 0 || !gifWithinBudget(data) {
			return nil, ErrUnavailable
		}
		animation, err := gif.DecodeAll(r)
		if err != nil {
			return nil, ErrBrokenImage
		}
		return animation.Image[0], nil
	case ".webp":
		if len(data) >= 12 && binary.LittleEndian.Uint32(data[4:]) > uint32(len(data)-8) {
			return nil, ErrBrokenImage
		}
		if !validWebP(data, cfg) {
			return nil, ErrUnavailable
		}
	}
	src, err := decode(r)
	if err != nil || src.Bounds().Size() != image.Pt(cfg.Width, cfg.Height) || (p.ext == ".png" && r.src.Len() != 0) {
		return nil, ErrBrokenImage
	}
	return src, nil
}

// DecodeAll 会同时保存各帧。先遍历子块限制总帧像素及调色板数量，拒绝缺帧或截断的动画。
func gifWithinBudget(data []byte) bool {
	if len(data) < 13 {
		return false
	}
	paletteBytes := func(flags byte) int {
		if flags&0x80 == 0 {
			return 0
		}
		return 6 << (flags & 7)
	}
	frames, remaining := 0, maxImagePixels
	for pos := 13 + paletteBytes(data[10]); pos < len(data); {
		switch data[pos] {
		case 0x3b:
			return frames > 0 && pos == len(data)-1
		case 0x21:
			// 文本扩展的头固定为 12 字节，应用扩展须有标识；不能让预检和解码从不同位置读子块。
			if len(data)-pos < 3 || (data[pos+1] == 0x01 && data[pos+2] != 12) || (data[pos+1] == 0xff && data[pos+2] == 0) {
				return false
			}
			pos += 2 // 扩展块及标签
		case 0x2c:
			if len(data)-pos < 10 {
				return false
			}
			w := int(binary.LittleEndian.Uint16(data[pos+5:]))
			h := int(binary.LittleEndian.Uint16(data[pos+7:]))
			frames++
			if frames > 4096 || w == 0 || h == 0 || w > remaining/h {
				return false
			}
			remaining -= w * h
			pos += 10 + paletteBytes(data[pos+9]) + 1 // 图像描述、局部色表及码长
		default:
			return false
		}
		for {
			if pos >= len(data) {
				return false
			}
			n := int(data[pos])
			pos += 1 + n
			if n == 0 {
				break
			}
		}
	}
	return false
}

// WebP 的 DecodeConfig 可能只读 VP8X 画布。分配像素前另查实际帧尺寸、RIFF 总长和所有块边界。
func validWebP(data []byte, cfg image.Config) bool {
	if len(data) < 12 || binary.LittleEndian.Uint32(data[4:]) != uint32(len(data)-8) {
		return false
	}
	frame := false
	for pos := 12; pos < len(data); {
		if len(data)-pos < 8 {
			return false
		}
		kind := string(data[pos : pos+4])
		size := uint64(binary.LittleEndian.Uint32(data[pos+4:]))
		pos += 8
		if size+(size&1) > uint64(len(data)-pos) {
			return false
		}
		chunk := data[pos : pos+int(size)]
		var w, h int
		switch kind {
		case "VP8X":
			if pos != 20 || size != 10 || chunk[0]&2 != 0 {
				return false
			}
		case "ANIM", "ANMF":
			return false
		case "VP8 ":
			if size <= 10 || chunk[0]&1 != 0 || string(chunk[3:6]) != "\x9d\x01\x2a" {
				return false
			}
			w = int(binary.LittleEndian.Uint16(chunk[6:]) & 0x3fff)
			h = int(binary.LittleEndian.Uint16(chunk[8:]) & 0x3fff)
		case "VP8L":
			if size <= 5 || chunk[0] != 0x2f {
				return false
			}
			bits := binary.LittleEndian.Uint32(chunk[1:])
			w, h = int(bits&0x3fff)+1, int((bits>>14)&0x3fff)+1
		}
		if kind == "VP8 " || kind == "VP8L" {
			if frame || w != cfg.Width || h != cfg.Height {
				return false
			}
			frame = true
		}
		pos += int(size) + int(size&1)
	}
	return frame
}
