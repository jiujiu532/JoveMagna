// Package tags 将官网证据和本人决定按目录作品 ID 隔离，不按标题推断同作。
package tags

import (
	"strings"
	"time"
	"unicode"
	"unicode/utf8"
)

// Work 只接受目录快照。来源词和更新时间由目录维护，不由客户端提交。
type Work struct {
	ID, Source, Genres string
	UpdatedAt          time.Time
}

type Evidence struct {
	Raw       string    `json:"raw"`
	Label     string    `json:"label"`
	Kind      string    `json:"kind"`
	Origin    string    `json:"origin"`
	UpdatedAt time.Time `json:"updated_at"`
	Active    bool      `json:"active"`
	Reason    string    `json:"reason,omitempty"`
}

type Panel struct {
	WorkID        string     `json:"work_id"`
	Labels        []string   `json:"labels"`
	Evidence      []Evidence `json:"evidence"`
	OfficialURL   string     `json:"official_url"`
	OfficialTitle string     `json:"official_title"`
	Status        string     `json:"status"`
	OfficialTags  string     `json:"official_tags,omitempty"`
}

// 仅归并明确的同义词；未收录的词仍按原文检索，不用标题、描述或路径猜标签。
var synonyms = map[string]string{
	"romance": "恋爱", "爱情": "恋爱", "戀愛": "恋爱", "愛情": "恋爱",
	"fantasy": "奇幻", "comedy": "喜剧", "喜劇": "喜剧", "action": "动作", "動作": "动作",
	"drama": "剧情", "劇情": "剧情", "slice of life": "日常", "slice-of-life": "日常",
	"sci-fi": "科幻", "science fiction": "科幻", "supernatural": "超自然", "superhero": "超级英雄",
	"horror": "恐怖", "thriller": "惊悚", "mystery": "悬疑", "懸疑": "悬疑",
	"historical": "历史", "歷史": "历史", "sports": "体育", "heartwarming": "治愈",
	"ongoing": "连载中", "連載中": "连载中", "completed": "已完结", "已完結": "已完结", "hiatus": "休刊中",
}

func Normalize(raw string) string {
	raw = strings.Join(strings.Fields(raw), " ")
	if label, ok := synonyms[strings.ToLower(raw)]; ok {
		return label
	}
	return raw
}

const delimiters = ",，、;；\r\n"

func validTerm(text string) bool {
	return strings.TrimSpace(text) != "" && utf8.ValidString(text) && utf8.RuneCountInString(text) <= 100 &&
		!strings.ContainsAny(text, delimiters) && strings.IndexFunc(text, unicode.IsControl) == -1
}

func terms(genres string) []string {
	var out []string
	seen := make(map[string]bool)
	for _, part := range strings.FieldsFunc(genres, func(r rune) bool { return strings.ContainsRune(delimiters, r) }) {
		if raw := strings.TrimSpace(part); validTerm(raw) && !seen[raw] {
			seen[raw] = true
			out = append(out, raw)
		}
	}
	return out
}

func (s *Store) Labels(workID, genres string) []string {
	return s.get(workID).panel(Work{ID: workID, Genres: genres}, false).Labels
}

func (s *Store) Panel(w Work) Panel { return s.get(w.ID).panel(w, true) }

// ConfirmedURL 仅返回本人已确认的关联。预览新候选期间，原来的决定仍有效。
func (s *Store) ConfirmedURL(workID string) string {
	if r := s.get(workID); r != nil && r.Official != nil {
		return r.Official.URL
	}
	return ""
}

// 筛选和详情共用同一决策顺序：本人纠正 > 已确认官网 > 来源补充。
// 仅对确实互斥的状态判冲突，不把官网未列出的其他题材误判为冲突。
func (r *record) panel(w Work, details bool) Panel {
	p := Panel{WorkID: w.ID, Labels: []string{}, Evidence: []Evidence{}, Status: "unmatched"}
	if r == nil {
		r = &record{}
	}
	if r.Failure != "" {
		p.Status = r.Failure
	}
	if r.Official != nil {
		p.Status = "confirmed"
	}
	visible := r.Official
	if r.Preview != nil {
		visible, p.Status = r.Preview, "preview"
	}
	if visible != nil {
		p.OfficialURL, p.OfficialTitle = visible.URL, visible.Title
		switch {
		case !visible.HasGenres:
			p.OfficialTags = "missing"
		case len(visible.Raw) == 0:
			p.OfficialTags = "empty"
		default:
			p.OfficialTags = "available"
		}
	}

	seen, corrected := map[string]bool{}, map[string]bool{}
	var serialStatus string
	add := func(e Evidence) {
		if e.Reason == "" {
			switch {
			case e.Kind != "manual" && corrected[e.Label]:
				e.Reason = "corrected"
			case seen[e.Label]:
				e.Reason = "duplicate"
			case e.Label == "已完结" || e.Label == "连载中" || e.Label == "休刊中":
				if serialStatus != "" {
					e.Reason = "conflict"
				} else {
					serialStatus = e.Label
				}
			}
			if e.Reason == "" {
				e.Active, seen[e.Label] = true, true
				p.Labels = append(p.Labels, e.Label)
				if e.Kind == "source" {
					e.Reason = "supplement"
				}
			}
		}
		if details {
			p.Evidence = append(p.Evidence, e)
		}
	}
	for _, edit := range r.Edits {
		e := Evidence{Kind: "manual", Raw: edit.Raw, Label: edit.Label, Origin: "本人", UpdatedAt: edit.UpdatedAt}
		if edit.OfficialURL != "" && (r.Official == nil || r.Official.URL != edit.OfficialURL) {
			e.Reason = "history"
		} else {
			corrected[Normalize(e.Raw)] = true
		}
		add(e)
	}
	addPage := func(page *page, reason string) {
		for _, raw := range page.Raw {
			add(Evidence{Kind: "official", Raw: raw, Label: Normalize(raw), Origin: page.URL, UpdatedAt: page.UpdatedAt, Reason: reason})
		}
	}
	if r.Official != nil {
		addPage(r.Official, "")
	}
	for _, raw := range terms(w.Genres) {
		add(Evidence{Kind: "source", Raw: raw, Label: Normalize(raw), Origin: w.Source, UpdatedAt: w.UpdatedAt})
	}
	if details {
		if r.Preview != nil {
			addPage(r.Preview, "preview")
		}
		for _, old := range r.History {
			addPage(old, "history")
		}
	}
	return p
}
