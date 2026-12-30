package catalog

import (
	"cmp"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"net/url"
	"slices"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"jovecomic/internal/sources"
)

var errInvalid = errors.New("个人目录存在无效作品或章节，已跳过")

// ErrIdentity 表示无法把本次详情安全地归入已有记录，不得把旧收藏或标签附到新书上。
var ErrIdentity = errors.New("来源作品身份与已有记录冲突，已保留原记录")

// 初次收录只依赖来源和原地址；后来获得源内 ID 或改名、改址均不改 WorkID。
func workID(source, firstURL string) string {
	sum := sha256.Sum256([]byte(source + "\x00" + firstURL))
	return hex.EncodeToString(sum[:])
}

func sourceID(raw string) string {
	id := strings.TrimSpace(raw)
	switch strings.ToLower(id) {
	case "0", "-", "-1", "unknown", "null", "undefined":
		return ""
	}
	return id
}

func nativeID(source, id string) bool {
	// 这几种适配器可能只提供 URL 末段，不能据此把不同路径的作品归并。
	switch source {
	case "Manga18", "Manhwa18CC", "Manhwa18Net":
		return false
	}
	return id != ""
}

func validLink(raw string) bool {
	if raw == "" || !utf8.ValidString(raw) || strings.ContainsAny(raw, "\\\r\n\t ") {
		return false
	}
	u, err := url.Parse(raw)
	if err != nil || u.User != nil {
		return false
	}
	// 不剥掉参数后再收录：这可能会把不同版本的作品定位到同一链接。
	for _, part := range []string{u.RawQuery, u.Fragment} {
		if part == "" {
			continue
		}
		params, err := url.ParseQuery(part)
		if err != nil {
			return false
		}
		for k := range params {
			switch strings.ToLower(k) {
			case "token", "access_token", "auth", "authorization", "password", "cookie", "session", "sessionid", "session_id", "api_key":
				return false
			}
		}
	}
	// 兼容旧记录中的相对路径；不存内嵌图片、带用户信息的地址和本地文件。
	return (u.Scheme == "" && u.Path != "") || ((u.Scheme == "https" || u.Scheme == "http") && u.Hostname() != "")
}

func cleanCard(c sources.MangaCard) (sources.MangaCard, bool) {
	c.Source, c.URL = strings.TrimSpace(c.Source), strings.TrimSpace(c.URL)
	c.Title, c.Cover, c.Genres = strings.TrimSpace(c.Title), strings.TrimSpace(c.Cover), strings.TrimSpace(c.Genres)
	if c.Cover != "" && !validLink(c.Cover) {
		c.Cover = ""
	}
	return c, c.Source != "" && !strings.ContainsFunc(c.Source, unicode.IsControl) && validLink(c.URL) &&
		utf8.ValidString(c.Source) && utf8.ValidString(c.Title) && utf8.ValidString(c.Genres)
}

func (i *index) put(r *record) {
	i.works[r.WorkID] = r
	i.byURL[key{r.Source, r.URL}] = r
	for _, old := range r.OldURLs {
		i.byURL[key{r.Source, old}] = r
	}
	if nativeID(r.Source, r.SourceID) {
		i.byID[key{r.Source, r.SourceID}] = r
	}
}

func (r *record) addAlias(title string) {
	if title != "" && title != r.Title && title != "Unknown" && !slices.Contains(r.Aliases, title) {
		r.Aliases = append(slices.Clone(r.Aliases), title)
	}
}

// 历史链接或旧书架的命中只补缺，不让一次启动索引把已确认的新地址改回去。
func (r *record) mergeCard(card sources.MangaCard, detail bool) {
	if r.WorkID == "" {
		r.WorkID, r.Source, r.URL = workID(card.Source, card.URL), card.Source, card.URL
	}
	stale := card.URL != r.URL || (!detail && slices.Contains(r.Aliases, card.Title))
	if stale {
		r.addAlias(card.Title)
		r.Cover, r.Genres = cmp.Or(r.Cover, card.Cover), cmp.Or(r.Genres, card.Genres)
	} else {
		if card.Title != "" && card.Title != r.Title && (card.Title != "Unknown" || r.Title == "") {
			old := r.Title
			r.Title = card.Title
			if j := slices.Index(r.Aliases, r.Title); j >= 0 {
				r.Aliases = slices.Delete(slices.Clone(r.Aliases), j, j+1)
			}
			r.addAlias(old)
		}
		r.Cover, r.Genres = cmp.Or(card.Cover, r.Cover), cmp.Or(card.Genres, r.Genres)
	}
	r.Info.Title, r.Info.Source, r.Info.URL = r.Title, r.Source, r.URL
	r.Info.Cover, r.Info.Genres = r.Cover, r.Genres
}

// Remember 一批最多落盘一次。无效项不会影响其余有效的旧书架、历史或发现记录。
func (s *Store) Remember(cards []sources.MangaCard) error {
	s.writer.Lock()
	defer s.writer.Unlock()
	prev := s.current.Load()
	next := prev
	var invalid error
	for _, raw := range cards {
		if hit := next.byURL[key{raw.Source, raw.URL}]; hit != nil && hit.MangaCard == raw {
			continue
		}
		card, ok := cleanCard(raw)
		old := next.byURL[key{card.Source, card.URL}]
		if !ok || (old == nil && card.Title == "") {
			invalid = errInvalid
			continue
		}
		var r record
		if old != nil {
			r = *old
		}
		r.mergeCard(card, false)
		if old != nil && old.MangaCard == r.MangaCard && slices.Equal(old.Aliases, r.Aliases) {
			continue
		}
		if next == prev {
			next = prev.clone()
		}
		r.UpdatedAt = time.Now().UTC()
		next.put(&r)
	}
	if next != prev {
		if err := s.commit(next); err != nil {
			return err
		}
	}
	return invalid
}

// Detail 只有同来源的明确 ID 命中才允许改址；冲突时保留两端原状。
func (s *Store) Detail(info sources.MangaInfo, chapters []sources.Chapter) error {
	card, ok := cleanCard(sources.MangaCard{Source: info.Source, URL: info.URL, Title: info.Title, Cover: info.Cover, Genres: info.Genres})
	id, desc := sourceID(info.MangaID), strings.TrimSpace(info.Description)
	if !ok || !utf8.ValidString(id) || !utf8.ValidString(desc) || strings.ContainsFunc(id, unicode.IsControl) {
		return errInvalid
	}
	s.writer.Lock()
	defer s.writer.Unlock()
	prev := s.current.Load()
	atURL := prev.byURL[key{card.Source, card.URL}]
	if atURL != nil && id != "" && atURL.SourceID != "" && id != atURL.SourceID {
		return ErrIdentity
	}
	old := prev.byID[key{card.Source, id}]
	var r record
	if old == nil {
		old = atURL
	}
	if old != nil {
		r = *old
	}
	if old != atURL {
		// 新地址可能已被搜索结果提前收录。确认后吸收这张临时卡，沿用原作品身份。
		r.OldURLs = append(slices.Clone(r.OldURLs), r.URL)
		r.URL = card.URL
		if atURL != nil {
			if s.HasAnnotations != nil && s.HasAnnotations(old.WorkID) && s.HasAnnotations(atURL.WorkID) {
				return ErrIdentity
			}
			r.mergeCard(atURL.MangaCard, false)
			for _, alias := range atURL.Aliases {
				r.addAlias(alias)
			}
			r.Info.Description = cmp.Or(atURL.Info.Description, r.Info.Description)
			if len(atURL.Chapters) > 0 {
				r.Chapters = atURL.Chapters
			}
		}
	}
	r.mergeCard(card, true)
	if r.Title == "" {
		return errInvalid
	}
	r.SourceID = cmp.Or(id, r.SourceID)
	r.Info.MangaID = r.SourceID
	if card.URL == r.URL || r.Info.Description == "" {
		r.Info.Description = cmp.Or(desc, r.Info.Description)
	}
	if len(chapters) > 0 && (card.URL == r.URL || len(r.Chapters) == 0) {
		var err error
		r.Chapters, err = mergeChapters(r.Chapters, chapters)
		if err != nil {
			return err
		}
	}
	if old != nil && r.Info == old.Info && slices.Equal(r.Chapters, old.Chapters) && slices.Equal(r.Aliases, old.Aliases) {
		return nil
	}
	r.UpdatedAt = time.Now().UTC()
	next := prev.clone()
	if old != atURL && atURL != nil {
		delete(next.works, atURL.WorkID)
	}
	next.put(&r)
	return s.commit(next)
}

func mergeChapters(old, incoming []sources.Chapter) ([]sources.Chapter, error) {
	if slices.Equal(old, incoming) {
		return old, nil
	}
	byURL := make(map[string]sources.Chapter, len(old))
	for _, ch := range old {
		byURL[ch.URL] = ch
	}
	out := slices.Clone(incoming)
	for j, ch := range out {
		ch.URL = strings.TrimSpace(ch.URL)
		if !validLink(ch.URL) || !utf8.ValidString(ch.Title) || !utf8.ValidString(ch.Date) {
			return nil, errInvalid
		}
		before := byURL[ch.URL]
		ch.Title = cmp.Or(strings.TrimSpace(ch.Title), before.Title)
		ch.Date = cmp.Or(strings.TrimSpace(ch.Date), before.Date)
		out[j] = ch
	}
	return out, nil
}
