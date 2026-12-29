package httpclient

import (
	"bufio"
	"bytes"
	"encoding/binary"
	"errors"
	"hash/crc32"
	"image"
	_ "image/gif"
	_ "image/jpeg"
	_ "image/png"
	"io"
	"os"
)

var (
	errImageTooLarge = errors.New("图片超过 32 MiB 上限")
	// ErrBrokenImage 允许进程内来源将已识别的图片残片交回引擎按原有策略重取。
	ErrBrokenImage error = temporaryImageError{errors.New("图片损坏或不完整")}
	// 下载可有数百个并发，但不能同时为数百张图片分配像素缓冲。
	decodeSlots = make(chan struct{}, 4)
)

// ReusableImage 区分可重取的残片与不可安全覆盖的目标；不跟随链接或读取特殊文件。
func ReusableImage(path string) (bool, error) {
	info, err := os.Lstat(path)
	if errors.Is(err, os.ErrNotExist) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	if !info.Mode().IsRegular() {
		return false, errors.New("目标不是普通文件")
	}
	f, err := os.Open(path)
	if err != nil {
		return false, err
	}
	defer f.Close()
	_, err = validateImage(f, info.Size())
	return err == nil, nil
}

// 磁盘和内存走同一检查，不相信 URL 后缀或上游 MIME。只对小图解码，
// 长条漫画按容器边界、头尾和尺寸核验，不按声明的像素数分配内存。
func validateImage(r io.ReaderAt, size int64) (string, error) {
	if size > maxImageBytes {
		return "", errImageTooLarge
	}
	var h [12]byte
	if _, err := r.ReadAt(h[:], 0); err != nil {
		return "", ErrBrokenImage
	}
	switch {
	case string(h[:4]) == "RIFF" && string(h[8:]) == "WEBP":
		if int64(binary.LittleEndian.Uint32(h[4:8]))+8 != size || !webpFrames(r, 12, size, false) {
			return "", ErrBrokenImage
		}
		return "image/webp", nil
	case string(h[4:8]) == "ftyp":
		if !validAVIF(r, size) {
			return "", ErrBrokenImage
		}
		return "image/avif", nil
	}

	reader := io.NewSectionReader(r, 0, size)
	cfg, format, err := image.DecodeConfig(reader)
	var end string
	switch format {
	case "jpeg":
		end = "\xff\xd9"
	case "png":
		end = "\x00\x00\x00\x00IEND\xaeB\x60\x82"
	case "gif":
		end = "\x00;"
	default:
		return "", errors.New("响应不是支持的图片格式")
	}
	if err != nil || cfg.Width <= 0 || cfg.Height <= 0 {
		return "", ErrBrokenImage
	}
	if _, err := r.ReadAt(h[:len(end)], size-int64(len(end))); err != nil || string(h[:len(end)]) != end {
		return "", ErrBrokenImage
	}
	if int64(cfg.Width)*int64(cfg.Height) <= 256<<10 {
		decodeSlots <- struct{}{}
		defer func() { <-decodeSlots }()
		if _, _, err := image.Decode(io.NewSectionReader(r, 0, size)); err != nil {
			return "", ErrBrokenImage
		}
	} else {
		var valid bool
		switch format {
		case "png":
			valid = validPNGChunks(r, size)
		case "jpeg":
			valid = jpegScan(r, size)
		case "gif":
			valid = gifFrame(r, size)
		}
		if !valid {
			return "", ErrBrokenImage
		}
	}
	return "image/" + format, nil
}

// DecodeConfig 有时只读到尺寸。跳过 JPEG 头段，确认 SOS 之后、EOI 之前确有扫描数据。
func jpegScan(r io.ReaderAt, size int64) bool {
	var h [4]byte
	for pos := int64(2); pos < size-2; {
		if _, err := r.ReadAt(h[:], pos); err != nil || h[0] != 0xff {
			return false
		}
		if h[1] == 0xff {
			pos++
			continue
		}
		n := int64(binary.BigEndian.Uint16(h[2:]))
		if n < 2 {
			return false
		}
		pos += n + 2
		if h[1] == 0xda {
			return n >= 8 && pos < size-2
		}
	}
	return false
}

// GIF 的逻辑画布并不代表有帧；跳过全局色表和扩展子块，核对首帧及压缩数据块。
func gifFrame(r io.ReaderAt, size int64) bool {
	br := bufio.NewReader(io.NewSectionReader(r, 0, size-2))
	colors := func(flags byte) int {
		if flags&0x80 == 0 {
			return 0
		}
		return 6 << (flags & 7)
	}
	var h [13]byte
	if _, err := io.ReadFull(br, h[:]); err != nil {
		return false
	}
	br.Discard(colors(h[10]))
	for {
		kind, err := br.ReadByte()
		if err != nil {
			return false
		}
		switch kind {
		case 0x21:
			br.Discard(1)
			for {
				n, err := br.ReadByte()
				if err != nil || n == 0 {
					break
				}
				br.Discard(int(n))
			}
		case 0x2c:
			if _, err := io.ReadFull(br, h[:9]); err != nil || binary.LittleEndian.Uint16(h[4:]) == 0 || binary.LittleEndian.Uint16(h[6:]) == 0 {
				return false
			}
			br.Discard(colors(h[8]))
			if _, err := io.ReadFull(br, h[:2]); err != nil || h[0] < 2 || h[0] > 8 || h[1] == 0 {
				return false
			}
			_, err := br.Discard(int(h[1]))
			return err == nil
		default:
			return false
		}
	}
}

// 大 PNG 不展开像素；逐块核对长度和 CRC，防止仅保留 IHDR/IEND 的空壳被复用。
func validPNGChunks(r io.ReaderAt, size int64) bool {
	var h [8]byte
	var data bool
	buf := make([]byte, 32<<10)
	sum := crc32.NewIEEE()
	for pos := int64(8); pos < size; {
		if _, err := r.ReadAt(h[:], pos); err != nil {
			return false
		}
		n := int64(binary.BigEndian.Uint32(h[:4]))
		if pos+12+n > size {
			return false
		}
		switch string(h[4:]) {
		case "IDAT":
			data = data || n > 0
		case "IEND":
			return data && pos+12 == size
		}
		sum.Reset()
		if copied, err := io.CopyBuffer(sum, io.NewSectionReader(r, pos+4, n+4), buf); err != nil || copied != n+4 {
			return false
		}
		pos += 12 + n
		if _, err := r.ReadAt(h[:4], pos-4); err != nil || binary.BigEndian.Uint32(h[:4]) != sum.Sum32() {
			return false
		}
	}
	return false
}

// RIFF 的长度不含前八字节，奇数长度的块另有一个对齐字节。VP8X 自身不是图像帧。
func webpFrames(r io.ReaderAt, pos, end int64, nested bool) bool {
	var h [10]byte
	var frame, animation bool
	for pos < end {
		if _, err := r.ReadAt(h[:8], pos); err != nil {
			return false
		}
		kind := string(h[:4])
		n := int64(binary.LittleEndian.Uint32(h[4:]))
		pos += 8
		if pos+n+n%2 > end {
			return false
		}
		switch kind {
		case "VP8 ":
			if _, err := r.ReadAt(h[:], pos); err != nil || n <= 10 || h[0]&1 != 0 || string(h[3:6]) != "\x9d\x01\x2a" ||
				binary.LittleEndian.Uint16(h[6:])&0x3fff == 0 || binary.LittleEndian.Uint16(h[8:])&0x3fff == 0 {
				return false
			}
			frame = true
		case "VP8L":
			if _, err := r.ReadAt(h[:5], pos); err != nil || n <= 5 || h[0] != 0x2f || h[4]>>5 != 0 {
				return false
			}
			frame = true
		case "VP8X":
			if _, err := r.ReadAt(h[:1], pos); err != nil || n != 10 || nested {
				return false
			}
			animation = h[0]&2 != 0
		case "ANMF":
			if !animation || nested || n <= 16 || !webpFrames(r, pos+16, pos+n, true) {
				return false
			}
			frame = true
		}
		pos += n + n%2
	}
	return frame
}

// AVIF 使用 ISO BMFF。除品牌外还要求完整的图像元数据和媒体数据，
// 不能把仅含 ftyp 的前缀、其他 MP4 或截断的 mdat 当成原图。
func validAVIF(r io.ReaderAt, size int64) bool {
	var brand, meta, media bool
	for pos := int64(0); pos < size; {
		kind, start, next := avifBox(r, pos, size)
		switch kind {
		case "":
			return false
		case "ftyp":
			if pos != 0 || next-start < 8 || (next-start)%4 != 0 {
				return false
			}
			var brands [256]byte
			n := min(int64(len(brands)), next-start)
			if _, err := r.ReadAt(brands[:n], start); err != nil {
				return false
			}
			for i := int64(0); i < n; i += 4 {
				b := brands[i : i+4]
				if i != 4 && (bytes.Equal(b, []byte("avif")) || bytes.Equal(b, []byte("avis"))) {
					brand = true
				}
			}
		case "meta":
			var location, info, properties bool
			for p := start + 4; p < next; {
				key, body, after := avifBox(r, p, next)
				switch key {
				case "":
					return false
				case "iloc":
					location = after-body >= 8
				case "iinf":
					info = after-body > 6
				case "iprp":
					properties = after-body > 8
				}
				p = after
			}
			meta = location && info && properties
		case "mdat":
			media = media || next-start > 1
		}
		pos = next
	}
	return brand && meta && media
}

func avifBox(r io.ReaderAt, pos, end int64) (string, int64, int64) {
	var h [16]byte
	if _, err := r.ReadAt(h[:8], pos); err != nil {
		return "", 0, 0
	}
	n, header := int64(binary.BigEndian.Uint32(h[:4])), int64(8)
	if n == 1 {
		if _, err := r.ReadAt(h[8:], pos+8); err != nil {
			return "", 0, 0
		}
		n, header = int64(binary.BigEndian.Uint64(h[8:])), 16
	}
	if n < header || n > end-pos {
		return "", 0, 0
	}
	return string(h[4:8]), pos + header, pos + n
}
