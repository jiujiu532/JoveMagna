package mobilecore

import (
	"archive/zip"
	"bytes"
	"cmp"
	"encoding/binary"
	"io"
	"io/fs"
	"os"
	"path"
	"slices"
	"strings"
	"unicode"
)

const (
	comicMaxArchive = 1 << 30
	comicMaxPage    = 32 << 20
	comicMaxPages   = 8192
	comicMaxEntries = 16384
	comicMaxXML     = 1 << 20
	comicMaxText    = 16 << 20
)

type comicChapter struct {
	title string
	pages []*zip.File
}

// zip.NewReader 在返回条目列表前就会分配中央目录，先限制建表阶段实际读取量。
// 解压阶段另行按页和全书限量，含 EPUB 多处引用同一张图片的情况。
type comicDirectoryReader struct {
	io.ReaderAt
	remaining int64
}

func (r *comicDirectoryReader) ReadAt(p []byte, offset int64) (int, error) {
	if r.remaining >= 0 {
		if int64(len(p)) > r.remaining {
			return 0, errComicLimit
		}
		r.remaining -= int64(len(p))
	}
	return r.ReaderAt.ReadAt(p, offset)
}

// 按本机上限，无需分卷或 ZIP64 目录。提前核对尾记录，防止标准库按伪造条数预分配。
func checkComicDirectory(file *os.File, size int64) error {
	const endSize = 22
	if size < endSize {
		return errComicArchive
	}
	tail := make([]byte, min(size, 65<<10))
	if _, err := file.ReadAt(tail, size-int64(len(tail))); err != nil {
		return errComicArchive
	}
	at := bytes.LastIndex(tail[:len(tail)-endSize+4], []byte("PK\x05\x06"))
	if at < 0 {
		return errComicArchive
	}
	end := tail[at:]
	le := binary.LittleEndian
	if le.Uint32(end[4:]) != 0 || le.Uint16(end[8:]) != le.Uint16(end[10:]) || int(le.Uint16(end[20:])) != len(end)-endSize {
		return errComicArchive
	}
	if le.Uint16(end[10:]) > comicMaxEntries || le.Uint32(end[12:]) > 4<<20 || le.Uint32(end[16:]) > comicMaxArchive ||
		at >= 20 && string(tail[at-20:at-16]) == "PK\x06\x07" {
		return errComicLimit
	}
	return nil
}

func comicArchive(file *os.File, size int64, format string) ([]comicChapter, string, error) {
	if err := checkComicDirectory(file, size); err != nil {
		return nil, "", err
	}
	source := &comicDirectoryReader{ReaderAt: file, remaining: 4 << 20}
	archive, err := zip.NewReader(source, size)
	if err != nil {
		return nil, "", errComicArchive
	}
	source.remaining = -1
	if len(archive.File) > comicMaxEntries {
		return nil, "", errComicLimit
	}
	files := make(map[string]*zip.File, len(archive.File))
	var total uint64
	for _, f := range archive.File {
		name := strings.TrimSuffix(f.Name, "/")
		if len(name) > 1024 || !validComicPath(name) || f.Flags&1 != 0 || f.Mode()&os.ModeSymlink != 0 {
			return nil, "", errComicArchive
		}
		if f.Mode().IsDir() {
			continue
		}
		if !f.Mode().IsRegular() || files[name] != nil || (f.Method != zip.Store && f.Method != zip.Deflate) {
			return nil, "", errComicArchive
		}
		if f.UncompressedSize64 > comicMaxArchive-total || f.CompressedSize64 > uint64(size) {
			return nil, "", errComicLimit
		}
		total += f.UncompressedSize64
		files[name] = f
	}
	if format == "epub" {
		return epubChapters(files)
	}
	// 归档内路径只作排序和显示，落盘名一律由核心生成。
	groups := make(map[string][]*zip.File)
	for name, f := range files {
		if strings.HasPrefix(name, "__MACOSX/") || strings.HasPrefix(name, ".") || strings.Contains(name, "/.") {
			continue
		}
		switch strings.ToLower(path.Ext(name)) {
		case ".jpg", ".jpeg", ".png", ".gif", ".webp":
			dir := path.Dir(name)
			groups[dir] = append(groups[dir], f)
		}
	}
	var dirs []string
	for dir := range groups {
		dirs = append(dirs, dir)
	}
	slices.SortFunc(dirs, compareComicNames)
	chapters := make([]comicChapter, 0, len(dirs))
	for _, dir := range dirs {
		pages := groups[dir]
		slices.SortFunc(pages, func(a, b *zip.File) int { return compareComicNames(path.Base(a.Name), path.Base(b.Name)) })
		title := strings.TrimSpace(dir)
		if dir == "." || title == "" {
			title = "正文"
		}
		chapters = append(chapters, comicChapter{title: title, pages: pages})
	}
	return chapters, "", nil
}

func validComicPath(name string) bool {
	return name != "." && fs.ValidPath(name) && !strings.ContainsAny(name, `\:`) && strings.IndexFunc(name, unicode.IsControl) < 0
}

// 数字段按有效位数和字面值比较，超长数字不会溢出。相等时用原名决定顺序。
func compareComicNames(a, b string) int {
	x, y := strings.ToLower(a), strings.ToLower(b)
	isDigit := func(c byte) bool { return c >= '0' && c <= '9' }
	for len(x) != 0 && len(y) != 0 {
		if isDigit(x[0]) && isDigit(y[0]) {
			i, j := 1, 1
			for i < len(x) && isDigit(x[i]) {
				i++
			}
			for j < len(y) && isDigit(y[j]) {
				j++
			}
			m, n := strings.TrimLeft(x[:i], "0"), strings.TrimLeft(y[:j], "0")
			if c := cmp.Or(cmp.Compare(len(m), len(n)), strings.Compare(m, n)); c != 0 {
				return c
			}
			x, y = x[i:], y[j:]
			continue
		}
		if x[0] != y[0] {
			return cmp.Compare(x[0], y[0])
		}
		x, y = x[1:], y[1:]
	}
	return cmp.Or(cmp.Compare(len(x), len(y)), strings.Compare(a, b))
}

func validateComicChapters(chapters []comicChapter) error {
	if len(chapters) == 0 {
		return errComicArchive
	}
	var total uint64
	count := 0
	for _, ch := range chapters {
		count += len(ch.pages)
		if count > comicMaxPages || len(ch.pages) > maxImageTokens {
			return errComicLimit
		}
		for _, f := range ch.pages {
			if f == nil || f.UncompressedSize64 == 0 {
				return errComicArchive
			}
			cost := max(f.UncompressedSize64, f.CompressedSize64)
			if f.UncompressedSize64 > comicMaxPage || f.CompressedSize64 > comicMaxPage+(1<<20) || cost > comicMaxArchive-total {
				return errComicLimit
			}
			total += cost
		}
	}
	return nil
}
