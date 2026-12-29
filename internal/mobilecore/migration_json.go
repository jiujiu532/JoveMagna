package mobilecore

import (
	"bytes"
	"encoding/json"
	"strconv"
	"strings"
	"unicode/utf8"
)

// 按条解码数组，在分配整张章节表前检查数量；不把 64 位来源 ID 转成浮点数。
func migrationJSONArray(dec *json.Decoder, limit int, visit func(json.RawMessage) error) error {
	if token, err := dec.Token(); err != nil || token != json.Delim('[') {
		return errLibraryInvalid
	}
	for n := 0; dec.More(); n++ {
		var item json.RawMessage
		if n >= limit || dec.Decode(&item) != nil || isJSONNull(item) {
			return errLibraryInvalid
		}
		if err := visit(item); err != nil {
			return err
		}
	}
	if token, err := dec.Token(); err != nil || token != json.Delim(']') {
		return errLibraryInvalid
	}
	return nil
}

func (d *migrationDecoder) decodeJSON(raw []byte) error {
	if !utf8.Valid(raw) {
		return errLibraryInvalid
	}
	// 入口已校验单个完整 JSON 对象。忽略未知顶层项，但不接受两份作品表。
	dec := json.NewDecoder(bytes.NewReader(raw))
	_, _ = dec.Token()
	hasBooks := false
	for dec.More() {
		key, err := dec.Token()
		if err != nil {
			return errLibraryInvalid
		}
		switch key {
		case "mangas", "manga", "backupManga":
			if hasBooks {
				return errLibraryInvalid
			}
			hasBooks = true
			err = migrationJSONArray(dec, migrationMaxBooks, d.jsonBook)
		case "categories", "backupCategories":
			err = migrationJSONArray(dec, 1024, d.jsonCategory)
		case "sources", "backupSources":
			err = migrationJSONArray(dec, migrationMaxBooks, d.jsonSource)
		default:
			var skip json.RawMessage
			err = dec.Decode(&skip)
		}
		if err != nil {
			return err
		}
	}
	return nil
}

func migrationJSONText(raw json.RawMessage) string {
	var s string
	if len(raw) > 0 && raw[0] == '"' && json.Unmarshal(raw, &s) == nil {
		return strings.TrimSpace(s)
	}
	var n json.Number
	if json.Unmarshal(raw, &n) == nil {
		return n.String()
	}
	return ""
}

func (d *migrationDecoder) jsonSource(raw json.RawMessage) error {
	if len(raw) > 4096 {
		return errLibraryInvalid
	}
	if raw[0] == '"' {
		id, name, ok := strings.Cut(migrationJSONText(raw), ":")
		if !ok {
			return errLibraryInvalid
		}
		return d.addSource(strings.TrimSpace(id), strings.TrimSpace(name))
	}
	var row struct {
		SourceID json.RawMessage `json:"sourceId"`
		ID       json.RawMessage `json:"id"`
		Name     string          `json:"name"`
	}
	if json.Unmarshal(raw, &row) != nil {
		return errLibraryInvalid
	}
	if row.SourceID == nil {
		row.SourceID = row.ID
	}
	return d.addSource(migrationJSONText(row.SourceID), strings.TrimSpace(row.Name))
}

func (d *migrationDecoder) jsonCategory(raw json.RawMessage) error {
	if len(raw) > 4096 {
		return errLibraryInvalid
	}
	var row struct {
		Name  string `json:"name"`
		Order int64  `json:"order"`
	}
	if raw[0] == '[' {
		var parts []json.RawMessage
		if json.Unmarshal(raw, &parts) != nil || len(parts) < 2 || json.Unmarshal(parts[0], &row.Name) != nil || json.Unmarshal(parts[1], &row.Order) != nil {
			return errLibraryInvalid
		}
	} else if raw[0] == '"' {
		row.Name, row.Order = migrationJSONText(raw), int64(len(d.categories))
	} else if json.Unmarshal(raw, &row) != nil {
		return errLibraryInvalid
	}
	return d.addCategory(row.Order, strings.TrimSpace(row.Name))
}

type migrationJSONManga struct {
	URL        string          `json:"url"`
	Title      string          `json:"title"`
	Source     json.RawMessage `json:"source"`
	SourceID   json.RawMessage `json:"sourceId"`
	SourceName string          `json:"sourceName"`
}

func (d *migrationDecoder) jsonBook(raw json.RawMessage) error {
	var entry struct {
		migrationJSONManga
		Manga      json.RawMessage `json:"manga"`
		Chapters   json.RawMessage `json:"chapters"`
		Categories json.RawMessage `json:"categories"`
	}
	if json.Unmarshal(raw, &entry) != nil {
		return errLibraryInvalid
	}
	// Tachiyomi 旧版把书目压缩为 [url, title, source, viewer, flags, ...]，
	// 章节和分类仍与 manga 同级。也接受这些字段直接位于书目对象中的导出。
	meta := entry.migrationJSONManga
	if len(entry.Manga) > 0 {
		if entry.Manga[0] == '[' {
			var parts []json.RawMessage
			if len(entry.Manga) > 16384 || json.Unmarshal(entry.Manga, &parts) != nil || len(parts) < 3 ||
				json.Unmarshal(parts[0], &meta.URL) != nil || json.Unmarshal(parts[1], &meta.Title) != nil {
				return errLibraryInvalid
			}
			meta.Source = parts[2]
		} else if json.Unmarshal(entry.Manga, &meta) != nil {
			return errLibraryInvalid
		}
	}
	if meta.Source == nil {
		meta.Source = meta.SourceID
	}
	b := migrationBook{URL: strings.TrimSpace(meta.URL), Title: strings.TrimSpace(meta.Title), Source: migrationJSONText(meta.Source), SourceName: strings.TrimSpace(meta.SourceName)}
	if !isJSONNull(entry.Categories) {
		err := migrationJSONArray(json.NewDecoder(bytes.NewReader(entry.Categories)), migrationMaxCategories, func(raw json.RawMessage) error {
			if raw[0] == '"' {
				name := migrationJSONText(raw)
				if !migrationText(name, 256) {
					return errLibraryInvalid
				}
				b.Categories = append(b.Categories, name)
			} else {
				order, err := strconv.ParseInt(string(raw), 10, 64)
				if err != nil {
					return errLibraryInvalid
				}
				b.orders = append(b.orders, order)
			}
			return nil
		})
		if err != nil {
			return err
		}
	}
	if !isJSONNull(entry.Chapters) {
		err := migrationJSONArray(json.NewDecoder(bytes.NewReader(entry.Chapters)), min(migrationMaxPerBook, migrationMaxChapters-d.chapters), func(raw json.RawMessage) error {
			ch, err := migrationJSONChapter(raw)
			if err != nil {
				return err
			}
			b.Chapters = append(b.Chapters, ch)
			d.chapters++
			return nil
		})
		if err != nil {
			return err
		}
	}
	d.books = append(d.books, b)
	return nil
}

func migrationJSONChapter(raw json.RawMessage) (migrationChapter, error) {
	var ch migrationChapter
	if len(raw) > 64<<10 {
		return ch, errLibraryInvalid
	}
	if raw[0] == '[' {
		// 旧元组 [url, read, lastPageRead, bookmark] 没有可靠章名。保留标记，
		// 不从网址或页码猜话号。兼容带 name 的元组以及 bookmark 在前的变体。
		var fields []json.RawMessage
		if json.Unmarshal(raw, &fields) != nil || len(fields) < 2 || json.Unmarshal(fields[0], &ch.URL) != nil {
			return ch, errLibraryInvalid
		}
		fields = fields[1:]
		if fields[0][0] == '"' {
			ch.Title = migrationJSONText(fields[0])
			fields = fields[1:]
		}
		if len(fields) == 0 || isJSONNull(fields[0]) || json.Unmarshal(fields[0], &ch.Read) != nil {
			return ch, errLibraryInvalid
		}
		for _, field := range fields[1:] {
			if string(field) == "true" || string(field) == "false" {
				ch.Bookmark = string(field) == "true"
				break
			}
		}
	} else {
		var row struct {
			URL           string          `json:"url"`
			Name          string          `json:"name"`
			Title         string          `json:"title"`
			Scanlator     string          `json:"scanlator"`
			Scanlators    []string        `json:"scanlators"`
			Language      string          `json:"language"`
			Volume        json.RawMessage `json:"volume"`
			Number        json.RawMessage `json:"number"`
			ChapterNumber json.RawMessage `json:"chapterNumber"`
			Read          bool            `json:"read"`
			Bookmark      bool            `json:"bookmark"`
			Bookmarked    bool            `json:"bookmarked"`
		}
		if json.Unmarshal(raw, &row) != nil {
			return ch, errLibraryInvalid
		}
		if row.Name == "" {
			row.Name = row.Title
		}
		if len(row.Scanlators) > 0 {
			row.Scanlator = strings.Join(row.Scanlators, ", ")
		}
		ch = migrationChapter{Title: strings.TrimSpace(row.Name), URL: row.URL, Read: row.Read, Bookmark: row.Bookmark || row.Bookmarked,
			Number: migrationJSONText(row.Number), Scanlator: row.Scanlator, Volume: migrationJSONText(row.Volume), Language: row.Language}
		if n := migrationJSONText(row.ChapterNumber); ch.Number == "" && n != "-1" && n != "0" {
			ch.Number = n
		}
	}
	if ch.Title == "" && migrationText(ch.URL, 4096) {
		ch.Title, ch.Untitled = "未命名章节", true
	}
	return ch, nil
}
