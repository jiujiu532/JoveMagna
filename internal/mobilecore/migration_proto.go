package mobilecore

import (
	"encoding/binary"
	"math"
	"strconv"
	"strings"
	"unicode/utf8"
)

// 只遍历 Backup → BackupManga → BackupChapter 三层。未知字段按线型跳过，
// 不展开偏好、扩展仓库、追踪器或任意嵌套内容。字段号对照本地 Mihon backup/models。
type migrationField struct {
	number int
	wire   int
	value  uint64
	data   []byte
}

func migrationProtoFields(raw []byte, visit func(migrationField) error) error {
	for len(raw) > 0 {
		tag, n := binary.Uvarint(raw)
		if n <= 0 || tag < 8 || tag > math.MaxUint32 {
			return errLibraryInvalid
		}
		raw = raw[n:]
		field := migrationField{number: int(tag >> 3), wire: int(tag & 7)}
		switch field.wire {
		case 0:
			field.value, n = binary.Uvarint(raw)
			if n <= 0 {
				return errLibraryInvalid
			}
			raw = raw[n:]
		case 1, 5:
			size := 8
			if field.wire == 5 {
				size = 4
			}
			if len(raw) < size {
				return errLibraryInvalid
			}
			field.data, raw = raw[:size], raw[size:]
		case 2:
			size, used := binary.Uvarint(raw)
			if used <= 0 || size > uint64(len(raw)-used) {
				return errLibraryInvalid
			}
			raw = raw[used:]
			field.data, raw = raw[:size], raw[size:]
		default:
			return errLibraryInvalid
		}
		if err := visit(field); err != nil {
			return err
		}
	}
	return nil
}

func (f migrationField) text(dst *string, limit int) error {
	if f.wire != 2 || len(f.data) > limit || !utf8.Valid(f.data) {
		return errLibraryInvalid
	}
	*dst = strings.TrimSpace(string(f.data))
	return nil
}

func (d *migrationDecoder) addSource(id, name string) error {
	if !migrationText(id, 128) || len(name) > 256 || len(d.sources) >= migrationMaxBooks {
		return errLibraryInvalid
	}
	if old, ok := d.sources[id]; ok && old != name {
		return errLibraryInvalid
	}
	d.sources[id] = name
	return nil
}

func (d *migrationDecoder) addCategory(order int64, name string) error {
	if len(d.categories) >= 1024 || !migrationText(name, 256) {
		return errLibraryInvalid
	}
	if old, ok := d.categories[order]; ok && old != name {
		return errLibraryInvalid
	}
	d.categories[order] = name
	return nil
}

func (d *migrationDecoder) decodeProto(raw []byte) error {
	return migrationProtoFields(raw, func(f migrationField) error {
		switch f.number {
		case 1:
			if f.wire != 2 || len(d.books) >= migrationMaxBooks {
				return errLibraryInvalid
			}
			var b migrationBook
			if err := d.protoBook(f.data, &b); err != nil {
				return err
			}
			d.books = append(d.books, b)
		case 2, 101:
			if f.wire != 2 {
				return errLibraryInvalid
			}
			var name string
			var number int64 // 分类的 order 缺省为 0。引用的是 order，非字段 3 的 id。
			hasNumber := false
			err := migrationProtoFields(f.data, func(sub migrationField) error {
				switch sub.number {
				case 1:
					return sub.text(&name, 256)
				case 2:
					if sub.wire != 0 {
						return errLibraryInvalid
					}
					number, hasNumber = int64(sub.value), true
				}
				return nil
			})
			if err != nil {
				return err
			}
			if f.number == 2 {
				return d.addCategory(number, name)
			}
			if !hasNumber {
				return errLibraryInvalid
			}
			return d.addSource(strconv.FormatInt(number, 10), name)
		}
		return nil
	})
}

func (d *migrationDecoder) protoBook(raw []byte, b *migrationBook) error {
	return migrationProtoFields(raw, func(f migrationField) error {
		switch f.number {
		case 1:
			if f.wire != 0 {
				return errLibraryInvalid
			}
			b.Source = strconv.FormatInt(int64(f.value), 10)
		case 2:
			return f.text(&b.URL, 4096)
		case 3:
			return f.text(&b.Title, 1024)
		case 16:
			if f.wire != 2 || len(b.Chapters) >= migrationMaxPerBook || d.chapters >= migrationMaxChapters {
				return errLibraryInvalid
			}
			var ch migrationChapter
			if err := migrationProtoChapter(f.data, &ch); err != nil {
				return err
			}
			d.chapters++
			b.Chapters = append(b.Chapters, ch)
		case 17:
			if len(b.orders) >= migrationMaxCategories {
				return errLibraryInvalid
			}
			switch f.wire {
			case 0:
				b.orders = append(b.orders, int64(f.value))
			case 2: // 同时兼容 packed 与逐个写入的 Long。
				for len(f.data) > 0 {
					value, n := binary.Uvarint(f.data)
					if n <= 0 || len(b.orders) >= migrationMaxCategories {
						return errLibraryInvalid
					}
					b.orders = append(b.orders, int64(value))
					f.data = f.data[n:]
				}
			default:
				return errLibraryInvalid
			}
		}
		return nil
	})
}

func migrationProtoChapter(raw []byte, ch *migrationChapter) error {
	var legacyNumber, legacyGroup string
	err := migrationProtoFields(raw, func(f migrationField) error {
		switch f.number {
		case 1:
			return f.text(&ch.URL, 4096)
		case 2:
			return f.text(&ch.Title, 1024)
		case 3:
			return f.text(&legacyGroup, 512)
		case 4, 5:
			if f.wire != 0 || f.value > 1 {
				return errLibraryInvalid
			}
			if f.number == 4 {
				ch.Read = f.value == 1
			} else {
				ch.Bookmark = f.value == 1
			}
		case 9:
			if f.wire != 5 {
				return errLibraryInvalid
			}
			n := float64(math.Float32frombits(binary.LittleEndian.Uint32(f.data)))
			if math.IsNaN(n) || math.IsInf(n, 0) {
				return errLibraryInvalid
			}
			if n > 0 {
				legacyNumber = strconv.FormatFloat(n, 'f', -1, 32)
			}
		case 14:
			return f.text(&ch.Volume, 64)
		case 15:
			return f.text(&ch.Number, 64)
		case 16:
			var group string
			if err := f.text(&group, 512); err != nil {
				return err
			}
			if ch.Scanlator != "" {
				ch.Scanlator += ", "
			}
			ch.Scanlator += group
			if len(ch.Scanlator) > 512 {
				return errLibraryInvalid
			}
		case 17:
			return f.text(&ch.Language, 64)
		}
		return nil
	})
	if ch.Number == "" {
		ch.Number = legacyNumber
	}
	if ch.Scanlator == "" {
		ch.Scanlator = legacyGroup
	}
	return err
}
