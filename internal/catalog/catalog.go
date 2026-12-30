// Package catalog 只索引作品元数据；书架、阅读记录和下载文件仍由原模块管理。
package catalog

import (
	"maps"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"jovecomic/internal/sources"
)

// Entry 是一部来源作品的独立快照。Aliases 只含旧标题，旧地址由 Find 解析。
type Entry struct {
	sources.MangaCard
	WorkID    string            `json:"work_id"`
	SourceID  string            `json:"source_id"`
	Aliases   []string          `json:"aliases"`
	UpdatedAt time.Time         `json:"updated_at"`
	Info      sources.MangaInfo `json:"info"`
	Chapters  []sources.Chapter `json:"chapters"`
}

func (e Entry) snapshot() Entry {
	e.Aliases = slices.Clone(e.Aliases)
	e.Chapters = slices.Clone(e.Chapters)
	return e
}

type record struct {
	Entry
	OldURLs []string `json:"old_urls,omitempty"`
}

type key struct{ source, value string }

type index struct {
	works map[string]*record
	byURL map[key]*record
	byID  map[key]*record
}

// 已发布的记录及其切片均不可变。写入批次首次有改动才浅拷贝索引。
func (i *index) clone() *index {
	return &index{maps.Clone(i.works), maps.Clone(i.byURL), maps.Clone(i.byID)}
}

// Store 每个目录使用一个写入实例。读请求无需等待文件同步或替换。
type Store struct {
	// 初始化时注入只读的人工记录检查。两侧均有独立标注时先保留两条，不能静默覆盖。
	HasAnnotations func(string) bool
	path           string
	digest         [32]byte
	writer         sync.Mutex
	current        atomic.Pointer[index]
}

// Find 按来源精确查找当前或历史地址，返回的 URL 始终是当前地址。
func (s *Store) Find(source, rawURL string) (Entry, bool) {
	r := s.current.Load().byURL[key{strings.TrimSpace(source), strings.TrimSpace(rawURL)}]
	if r == nil {
		return Entry{}, false
	}
	return r.snapshot(), true
}

// Resolve 只读身份，不为每次书架查询复制全部章节。仅传 URL 的旧接口要求来源唯一。
func (s *Store) Resolve(source, rawURL string) (id, currentURL string) {
	if s == nil {
		return "", rawURL
	}
	i := s.current.Load()
	source, rawURL = strings.TrimSpace(source), strings.TrimSpace(rawURL)
	r := i.byURL[key{source, rawURL}]
	if source == "" {
		for k, candidate := range i.byURL {
			if k.value == rawURL {
				if r != nil {
					return "", rawURL
				}
				r = candidate
			}
		}
	}
	if r == nil {
		return "", rawURL
	}
	return r.WorkID, r.URL
}

// AlternateIDs 只从持久化的同源改址链还原曾由搜索生成的临时身份；不靠标题猜测。
func (s *Store) AlternateIDs(id string) []string {
	r := s.current.Load().works[id]
	if r == nil || len(r.OldURLs) == 0 {
		return nil
	}
	// 首次地址派生当前稳定 ID，不重复返回。
	ids := make([]string, 0, len(r.OldURLs))
	for _, raw := range r.OldURLs[1:] {
		ids = append(ids, workID(r.Source, raw))
	}
	return append(ids, workID(r.Source, r.URL))
}

// Search 以元数据更新时间倒序返回命中项。空词列最近，非正 limit 不截断。
func (s *Store) Search(q, source string, limit int) []Entry {
	hits := s.search(q, source, limit)
	out := make([]Entry, len(hits))
	for i, r := range hits {
		out[i] = r.snapshot()
	}
	return out
}

// Summary 只传出卡片所需的值，避免每次按标签筛选都复制整个书库的章节切片。
type Summary struct {
	sources.MangaCard
	WorkID       string
	UpdatedAt    time.Time
	ChapterCount int
}

func (s *Store) Cards(q, source string, limit int) []Summary {
	hits := s.search(q, source, limit)
	out := make([]Summary, len(hits))
	for i, r := range hits {
		out[i] = Summary{r.MangaCard, r.WorkID, r.UpdatedAt, len(r.Chapters)}
	}
	return out
}

func (s *Store) search(q, source string, limit int) []*record {
	q, source = strings.ToLower(strings.TrimSpace(q)), strings.TrimSpace(source)
	matches := func(title string) bool { return strings.Contains(strings.ToLower(title), q) }
	var hits []*record
	for _, r := range s.current.Load().works {
		if source != "" && r.Source != source {
			continue
		}
		if q == "" || matches(r.Title) || slices.ContainsFunc(r.Aliases, matches) {
			hits = append(hits, r)
		}
	}
	slices.SortFunc(hits, func(a, b *record) int {
		if cmp := b.UpdatedAt.Compare(a.UpdatedAt); cmp != 0 {
			return cmp
		}
		return strings.Compare(a.WorkID, b.WorkID)
	})
	if limit > 0 && len(hits) > limit {
		hits = hits[:limit]
	}
	return hits
}
