package api

import "jovecomic/internal/store"

// 只有确认关联才共享书架身份。未收录时仍区分来源，不把相对地址相同的作品误认为同作。
func (s *Server) shelfKey(source, raw string) string {
	id, _ := s.catalog.Resolve(source, raw)
	if id == "" {
		return "url:" + source + "\x00" + raw
	}
	if official := s.tags.ConfirmedURL(id); official != "" {
		return "official:" + official
	}
	return id
}

func (s *Server) shelfKeys() map[string]bool {
	keys := make(map[string]bool)
	for _, f := range s.favs.GetAll("") {
		keys[s.shelfKey(f.Source, f.URL)] = true
	}
	return keys
}

// 按精确项、同源改址、已确认跨源关联的顺序查找。并列匹配表示已收藏，
// 但不能替用户选择要变更的那一项；旧客户端省略来源时也不应批量删除同址记录。
func (s *Server) shelfMatch(source, raw string, crossSource bool) (match store.FavoriteItem, ambiguous bool) {
	id, _ := s.catalog.Resolve(source, raw)
	var official string
	if crossSource && id != "" {
		official = s.tags.ConfirmedURL(id)
	}
	best := 0
	for _, f := range s.favs.GetAll("") {
		rank := 0
		if f.URL == raw && (f.Source == source || source == "" || f.Source == "") {
			rank = 3
		} else if id != "" && best < 3 {
			other, _ := s.catalog.Resolve(f.Source, f.URL)
			if other == id {
				rank = 2
			} else if official != "" && s.tags.ConfirmedURL(other) == official {
				rank = 1
			}
		}
		if rank > best {
			best, match, ambiguous = rank, f, false
		} else if rank > 0 && rank == best {
			ambiguous = true
		}
	}
	return match, ambiguous
}

func (s *Server) shelfURL(source, raw string, crossSource bool) string {
	f, _ := s.shelfMatch(source, raw, crossSource)
	return f.URL
}
