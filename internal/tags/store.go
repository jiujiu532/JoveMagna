package tags

import (
	"context"
	"encoding/json"
	"errors"
	"maps"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

var (
	ErrInvalid = errors.New("请检查标签操作、原词与标准标签")
	ErrChanged = errors.New("候选或标签已变化，请刷新后重新核对")
)

type Change struct {
	Action      string `json:"action"`
	OfficialURL string `json:"official_url,omitempty"`
	Raw         string `json:"raw,omitempty"`
	Label       string `json:"label,omitempty"`
}

type edit struct {
	Raw         string    `json:"raw"`
	Label       string    `json:"label"`
	UpdatedAt   time.Time `json:"updated_at"`
	OfficialURL string    `json:"official_url,omitempty"`
}

type record struct {
	Official *page   `json:"official,omitempty"`
	Preview  *page   `json:"preview,omitempty"`
	History  []*page `json:"history,omitempty"`
	Edits    []edit  `json:"edits,omitempty"`
	Failure  string  `json:"failure,omitempty"`
}

func (r *record) valid() bool {
	if r == nil || (r.Official != nil && !r.Official.valid()) || (r.Preview != nil && !r.Preview.valid()) ||
		(r.Failure != "" && r.Failure != "missing" && r.Failure != "unavailable") {
		return false
	}
	for _, old := range r.History {
		if !old.valid() {
			return false
		}
	}
	for _, e := range r.Edits {
		if !validTerm(e.Raw) || !validTerm(e.Label) || e.UpdatedAt.IsZero() || (e.OfficialURL != "" && !workURL.MatchString(e.OfficialURL)) {
			return false
		}
	}
	return true
}

type snapshot struct {
	Version int                `json:"version"`
	Works   map[string]*record `json:"works"`
}

// 每个目录一个写入实例。已发布的快照不可修改；读取不等官网或文件同步。
type Store struct {
	// 同源原生 ID 吸收临时卡片后，允许从已核实的历次地址读取原标注。
	AlternateIDs func(string) []string
	path         string
	client       *http.Client
	writer       sync.Mutex
	current      atomic.Pointer[snapshot]
}

func Open(dir string) (*Store, error) {
	return OpenWithTransport(dir, &http.Transport{
		MaxConnsPerHost: 2, IdleConnTimeout: 30 * time.Second, MaxResponseHeaderBytes: 64 << 10,
	})
}

// OpenWithTransport 允许离线测试注入模拟响应；传 nil 仅停用外访，保留已确认记录和本地纠错。
func OpenWithTransport(dir string, transport http.RoundTripper) (*Store, error) {
	s := &Store{path: filepath.Join(dir, "tags.json")}
	if transport != nil {
		s.client = &http.Client{Transport: transport, Timeout: 8 * time.Second,
			CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	}
	var data snapshot
	body, err := os.ReadFile(s.path)
	switch {
	case errors.Is(err, os.ErrNotExist):
		data = snapshot{Version: 1, Works: make(map[string]*record)}
	case err != nil:
		return nil, err
	case json.Unmarshal(body, &data) != nil || data.Version != 1 || data.Works == nil:
		return nil, errors.New("标签文件损坏或版本不兼容")
	}
	for id, r := range data.Works {
		if strings.TrimSpace(id) == "" || !r.valid() {
			return nil, errors.New("标签证据无效")
		}
	}
	s.current.Store(&data)
	return s, nil
}

func (s *Store) get(id string) *record {
	if s == nil {
		return nil
	}
	works := s.current.Load().Works
	if r := works[id]; r != nil || s.AlternateIDs == nil {
		return r
	}
	// 读旧键、写稳定键：即使改址后立即重启，仍能通过目录恢复之前的纠正与官方证据。
	for _, alt := range s.AlternateIDs(id) {
		if r := works[alt]; r != nil {
			return r
		}
	}
	return nil
}

func (s *Store) HasAnnotations(id string) bool {
	// 已撤销的记录也有含义，不能让另一条记录覆盖或重新激活它。
	return s.get(id) != nil
}

// Apply 只在本人明确请求预览时取网页；确认永远使用已预览的同一份快照。
func (s *Store) Apply(ctx context.Context, w Work, c Change) (Panel, error) {
	if strings.TrimSpace(w.ID) == "" {
		return Panel{}, ErrInvalid
	}
	before := s.get(w.ID)
	var candidate *page
	var lookupErr error
	if c.Action == "preview" {
		if before != nil && before.Preview != nil && before.Preview.URL == c.OfficialURL {
			return before.panel(w, true), nil
		}
		candidate, lookupErr = s.fetch(ctx, c.OfficialURL)
		if lookupErr != nil && lookupErr != ErrMissing && lookupErr != ErrUnavailable {
			return Panel{}, lookupErr
		}
	}

	s.writer.Lock()
	defer s.writer.Unlock()
	if err := ctx.Err(); err != nil {
		return Panel{}, err
	}
	// 慢预览不得覆盖另一设备刚刚确认、纠正或撤销的结果。
	if before != s.get(w.ID) {
		return Panel{}, ErrChanged
	}
	var next record
	if before != nil {
		next = *before
	}
	switch c.Action {
	case "preview":
		switch lookupErr {
		case ErrMissing:
			next.Failure = "missing"
		case ErrUnavailable:
			next.Failure = "unavailable"
		default:
			next.Preview, next.Failure = candidate, ""
		}
	case "confirm":
		if next.Preview == nil || next.Preview.URL != c.OfficialURL {
			return Panel{}, ErrChanged
		}
		next.archive()
		next.Official, next.Preview, next.Failure = next.Preview, nil, ""
	case "unlink":
		// 预览替换链接期间撤销，仅取消候选，不误删仍在使用的确认结果。
		target := next.Official
		if next.Preview != nil {
			target = next.Preview
		}
		if target == nil || (c.OfficialURL != "" && c.OfficialURL != target.URL) {
			return Panel{}, ErrChanged
		}
		if next.Preview != nil {
			next.Preview = nil
		} else {
			next.archive()
		}
		next.Failure = ""
	case "correct", "reset":
		if err := next.changeTerm(w, c); err != nil {
			return Panel{}, err
		}
	default:
		return Panel{}, ErrInvalid
	}
	data := &snapshot{Version: 1, Works: maps.Clone(s.current.Load().Works)}
	data.Works[w.ID] = &next
	if err := s.save(data); err != nil {
		return Panel{}, err
	}
	s.current.Store(data)
	if lookupErr != nil {
		return Panel{}, lookupErr
	}
	return next.panel(w, true), nil
}

func (r *record) archive() {
	if r.Official != nil {
		r.History = append(slices.Clone(r.History), r.Official)
		r.Official = nil
	}
}

func (r *record) changeTerm(w Work, c Change) error {
	raw, label := strings.TrimSpace(c.Raw), strings.TrimSpace(c.Label)
	if !validTerm(raw) || (c.Action == "correct" && !validTerm(label)) {
		return ErrInvalid
	}
	key := Normalize(raw)
	matches := func(term string) bool { return Normalize(term) == key }
	remaining := slices.DeleteFunc(slices.Clone(r.Edits), func(e edit) bool { return matches(e.Raw) })
	if c.Action == "reset" {
		if len(remaining) == len(r.Edits) {
			return ErrChanged
		}
		r.Edits = remaining
		return nil
	}
	// 本人可独立补充原词，但不能经此把待核候选变成生效证据。
	e := edit{Raw: raw, Label: Normalize(label), UpdatedAt: time.Now().UTC()}
	// 先查原词再看同义词。例如来源「恋爱」不能让官网专属的 Romance 纠正残留在解除后的作品上。
	source := terms(w.Genres)
	if !slices.Contains(source, raw) && r.Official != nil && slices.Contains(r.Official.Raw, raw) {
		e.OfficialURL = r.Official.URL
	} else if !slices.ContainsFunc(source, matches) && r.Preview != nil && slices.ContainsFunc(r.Preview.Raw, matches) {
		return ErrChanged
	}
	r.Edits = append([]edit{e}, remaining...)
	return nil
}

func (s *Store) save(data *snapshot) error {
	dir := filepath.Dir(s.path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	f, err := os.CreateTemp(dir, ".tags-*.tmp")
	if err != nil {
		return err
	}
	if err = json.NewEncoder(f).Encode(data); err == nil {
		err = f.Sync()
	}
	if closeErr := f.Close(); err == nil {
		err = closeErr
	}
	if err == nil {
		err = os.Rename(f.Name(), s.path)
	}
	if err != nil {
		_ = os.Remove(f.Name()) // 仅清理本次写入未提交的临时文件。
	}
	return err
}
