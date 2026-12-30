package catalog

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"unicode"
	"unicode/utf8"
)

const filename = "catalog.json"

var (
	errRead        = errors.New("无法读取个人目录")
	errInvalidFile = errors.New("个人目录损坏或版本不支持，已保留原文件")
	errWrite       = errors.New("无法保存个人目录，未更新快照")
)

type catalogFile struct {
	Version int       `json:"version"`
	Items   []*record `json:"items"`
}

// Open 不导入或修改书架文件。仅当目录文件不存在时从空索引开始。
func Open(dir string) (*Store, error) {
	if strings.TrimSpace(dir) == "" || os.MkdirAll(dir, 0o700) != nil {
		return nil, errRead
	}
	s := &Store{path: filepath.Join(dir, filename)}
	raw, err := readFile(s.path)
	if err != nil {
		return nil, err
	}
	i := &index{make(map[string]*record), make(map[key]*record), make(map[key]*record)}
	if raw != nil {
		var file catalogFile
		dec := json.NewDecoder(bytes.NewReader(raw))
		dec.DisallowUnknownFields()
		if !utf8.Valid(raw) || dec.Decode(&file) != nil || dec.Decode(new(any)) != io.EOF ||
			file.Version != 1 || file.Items == nil {
			return nil, errInvalidFile
		}
		for _, r := range file.Items {
			if r == nil || !i.restore(r) {
				return nil, errInvalidFile
			}
		}
		s.digest = sha256.Sum256(raw)
	}
	s.current.Store(i)
	return s, nil
}

// restore 在发布快照前全量校验身份和各索引的唯一性，拒绝后项静默覆盖前项。
func (i *index) restore(r *record) bool {
	card, ok := cleanCard(r.MangaCard)
	if !ok || card != r.MangaCard || r.Title == "" || r.UpdatedAt.IsZero() || i.works[r.WorkID] != nil ||
		i.byID[key{r.Source, r.SourceID}] != nil || r.SourceID != r.Info.MangaID ||
		r.Info.Source != r.Source || r.Info.URL != r.URL || r.Info.Title != r.Title ||
		r.Info.Cover != r.Cover || r.Info.Genres != r.Genres {
		return false
	}
	if sourceID(r.SourceID) != r.SourceID || strings.ContainsFunc(r.SourceID, unicode.IsControl) {
		return false
	}
	titles := map[string]bool{r.Title: true}
	for _, title := range r.Aliases {
		if title == "" || title != strings.TrimSpace(title) || titles[title] {
			return false
		}
		titles[title] = true
	}
	first := r.URL
	if len(r.OldURLs) > 0 {
		if !nativeID(r.Source, r.SourceID) {
			return false
		}
		first = r.OldURLs[0]
	}
	if workID(r.Source, first) != r.WorkID {
		return false
	}
	for _, raw := range append([]string{r.URL}, r.OldURLs...) {
		if !validLink(raw) || i.byURL[key{r.Source, raw}] != nil {
			return false
		}
		i.byURL[key{r.Source, raw}] = r
	}
	for _, ch := range r.Chapters {
		if !validLink(ch.URL) {
			return false
		}
	}
	i.put(r)
	return true
}

func readFile(path string) ([]byte, error) {
	fi, err := os.Lstat(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil || !fi.Mode().IsRegular() {
		return nil, errRead
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, errRead
	}
	if len(raw) == 0 {
		return nil, errInvalidFile
	}
	return raw, nil
}

// commit 在单写者锁内调用。仅有变更的批次走磁盘；若运行中原件被改坏，
// 不用内存中的旧数据覆盖它。先原子替换，再一次性发布全部索引。
func (s *Store) commit(next *index) error {
	old, err := readFile(s.path)
	var digest [sha256.Size]byte
	if old != nil {
		digest = sha256.Sum256(old)
	}
	if err != nil || digest != s.digest {
		return errors.New("个人目录文件已变更或不可读，已停止覆盖")
	}
	file := catalogFile{Version: 1, Items: make([]*record, 0, len(next.works))}
	for _, r := range next.works {
		file.Items = append(file.Items, r)
	}
	raw, err := json.Marshal(file)
	if err != nil {
		return errWrite
	}
	f, err := os.CreateTemp(filepath.Dir(s.path), ".catalog-*.tmp")
	if err != nil {
		return errWrite
	}
	if _, err = f.Write(raw); err == nil {
		err = f.Sync()
	}
	closeErr := f.Close()
	if err != nil || closeErr != nil || os.Rename(f.Name(), s.path) != nil {
		_ = os.Remove(f.Name()) // 只清理本次创建、未交付的临时文件。
		return errWrite
	}
	s.digest = sha256.Sum256(raw)
	s.current.Store(next)
	return nil
}
