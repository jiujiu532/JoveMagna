package api

import (
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"sync"

	"jovecomic/internal/progress"
	"jovecomic/internal/sources"
)

func (s *Server) registerProgress(mux *http.ServeMux) {
	mux.HandleFunc("GET /api/progress", func(w http.ResponseWriter, r *http.Request) {
		if s.progress == nil {
			ownerError(w, http.StatusServiceUnavailable, "阅读进度暂不可用")
			return
		}
		q := r.URL.Query()
		current, err := s.progress.Get(q.Get("source"), q.Get("manga_url"), q.Get("version"))
		if err != nil {
			ownerError(w, http.StatusBadRequest, "请提供来源、作品地址和版本")
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"current": current})
	})

	// 把进度写入和旧历史投影保持在同一顺序，避免慢请求在新修订之后回写旧页。
	var commit sync.Mutex
	mux.HandleFunc("POST /api/progress", func(w http.ResponseWriter, r *http.Request) {
		if s.progress == nil || s.favs == nil {
			ownerError(w, http.StatusServiceUnavailable, "阅读进度暂不可用")
			return
		}
		var body struct {
			BaseRevision *int64            `json:"base_revision"`
			OperationID  string            `json:"operation_id"`
			Position     progress.Position `json:"position"`
		}
		decoder := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64<<10))
		decoder.DisallowUnknownFields()
		if decoder.Decode(&body) != nil || decoder.Decode(new(any)) != io.EOF || body.BaseRevision == nil {
			ownerError(w, http.StatusBadRequest, "阅读进度请求无效")
			return
		}
		commit.Lock()
		if r.Context().Err() != nil {
			commit.Unlock()
			return
		}
		result, err := s.progress.Save(*body.BaseRevision, body.OperationID, body.Position)
		if err == nil && result.Applied {
			s.favs.AddReadingLog(result.Current.ReadingLogEntry)
		}
		commit.Unlock()
		if err == nil && result.Applied && s.catalog != nil {
			p := result.Current
			if id, _ := s.catalog.Resolve(p.Source, p.MangaURL); id == "" {
				s.rememberCards([]sources.MangaCard{{Title: p.MangaTitle, URL: p.MangaURL, Source: p.Source, Cover: p.Cover}})
			}
		}
		if errors.Is(err, progress.ErrInvalid) {
			ownerError(w, http.StatusBadRequest, progress.ErrInvalid.Error())
			return
		}
		if err != nil {
			ownerError(w, http.StatusInternalServerError, "阅读进度未能保存")
			return
		}
		writeJSON(w, http.StatusOK, result)
	})
}
