// Package progress 保存站主的跨端阅读位置，独立于可清空的最近阅读历史。
package progress

import (
	"encoding/json"
	"errors"
	"maps"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"sync"
	"time"

	"jovecomic/internal/store"
)

var ErrInvalid = errors.New("阅读位置或操作号无效")

// 与章节图片清单和离线客户端共用 SHA-256 的小写十六进制表示。
var manifestPattern = regexp.MustCompile(`^[a-f0-9]{64}$`)

type Position struct {
	store.ReadingLogEntry
	Manifest string `json:"manifest"`
	Revision int64  `json:"revision"`
}

type Result struct {
	Current  Position `json:"current"`
	Conflict bool     `json:"conflict"`
	Applied  bool     `json:"-"`
}

type record struct {
	Current Position `json:"current"`
	// 每个成功修订只保留操作号，不保存逐页浏览轨迹。下标即该操作的基础修订。
	Operations []string `json:"operations"`
}

type Store struct {
	mu      sync.RWMutex
	path    string
	records map[string]record
}

// 用结构化键保留原地址及大小写，不按标题、章节号或分隔符拼接猜测身份。
func key(source, mangaURL, version string) string {
	if strings.TrimSpace(source) == "" || strings.TrimSpace(mangaURL) == "" ||
		(version != "all" && version != "raw" && version != "translated") {
		return ""
	}
	b, _ := json.Marshal([3]string{source, mangaURL, version})
	return string(b)
}

func (p Position) valid() bool {
	return strings.TrimSpace(p.MangaTitle) != "" && strings.TrimSpace(p.ChapterTitle) != "" &&
		strings.TrimSpace(p.ChapterURL) != "" && manifestPattern.MatchString(p.Manifest) &&
		p.ChapterIndex >= 0 && p.Page > 0 && p.Page <= p.TotalPages
}

func Open(dir string) (*Store, error) {
	if strings.TrimSpace(dir) == "" {
		return nil, errors.New("缺少阅读进度目录")
	}
	s := &Store{path: filepath.Join(dir, "progress.json"), records: make(map[string]record)}
	raw, err := os.ReadFile(s.path)
	if errors.Is(err, os.ErrNotExist) {
		return s, nil
	}
	if err != nil {
		return nil, err
	}
	invalid := errors.New("阅读进度文件损坏")
	if json.Unmarshal(raw, &s.records) != nil || s.records == nil {
		return nil, invalid
	}
	for k, r := range s.records {
		p := r.Current
		_, err := time.Parse(time.RFC3339, p.Time)
		if err != nil || !p.valid() || k == "" || k != key(p.Source, p.MangaURL, p.Version) ||
			p.Revision <= 0 || p.Revision != int64(len(r.Operations)) {
			return nil, invalid
		}
		seen := make(map[string]bool, len(r.Operations))
		for _, id := range r.Operations {
			if strings.TrimSpace(id) == "" || seen[id] {
				return nil, invalid
			}
			seen[id] = true
		}
	}
	return s, nil
}

func (s *Store) Get(source, mangaURL, version string) (*Position, error) {
	k := key(source, mangaURL, version)
	if k == "" {
		return nil, ErrInvalid
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	r, ok := s.records[k]
	if !ok {
		return nil, nil
	}
	return &r.Current, nil
}

func (s *Store) Save(base int64, operationID string, p Position) (Result, error) {
	k := key(p.Source, p.MangaURL, p.Version)
	if k == "" || !p.valid() || base < 0 || strings.TrimSpace(operationID) == "" || len(operationID) > 128 {
		return Result{}, ErrInvalid
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	previous := s.records[k]
	current := previous.Current
	if i := slices.Index(previous.Operations, operationID); i >= 0 {
		// 已确认操作的迟到重传只读最新快照，不能把历史倒退到该次请求。
		if int64(i) != base {
			return Result{}, ErrInvalid
		}
		return Result{Current: current}, nil
	}
	if current.Revision != base {
		if current.Revision == 0 {
			return Result{}, ErrInvalid
		}
		return Result{Current: current, Conflict: true}, nil
	}

	// 只按服务器修订串行提交，允许主动重读。客户端时间和位置里的修订均不参与仲裁。
	p.Time = time.Now().UTC().Format(time.RFC3339)
	p.Revision = base + 1
	next := maps.Clone(s.records)
	next[k] = record{Current: p, Operations: append(previous.Operations, operationID)}
	if err := s.persist(next); err != nil {
		return Result{}, err
	}
	s.records = next
	return Result{Current: p, Applied: true}, nil
}

func (s *Store) persist(next map[string]record) error {
	dir := filepath.Dir(s.path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	f, err := os.CreateTemp(dir, ".progress-*.tmp")
	if err != nil {
		return err
	}
	name := f.Name()
	defer os.Remove(name)
	if err = json.NewEncoder(f).Encode(next); err == nil {
		err = f.Sync()
	}
	if closeErr := f.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return err
	}
	return os.Rename(name, s.path)
}
