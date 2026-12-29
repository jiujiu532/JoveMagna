package api

import (
	"encoding/json"
	"io"
	"mime"
	"net/http"
	"strings"

	"jovecomic/internal/tags"
)

func (s *Server) registerTags(mux *http.ServeMux) {
	mux.HandleFunc("GET /api/tags", s.handleTags)
	mux.HandleFunc("POST /api/tags", s.handleTags)
}

func (s *Server) handleTags(w http.ResponseWriter, r *http.Request) {
	if s.catalog == nil || s.tags == nil {
		ownerError(w, http.StatusServiceUnavailable, "个人目录或标签存储暂不可用")
		return
	}
	var body struct {
		Source string `json:"source"`
		URL    string `json:"url"`
		tags.Change
	}
	if r.Method == http.MethodPost {
		kind, _, _ := mime.ParseMediaType(r.Header.Get("Content-Type"))
		if kind != "application/json" {
			ownerError(w, http.StatusUnsupportedMediaType, "需要 JSON 请求")
			return
		}
		decoder := json.NewDecoder(http.MaxBytesReader(w, r.Body, 16<<10))
		decoder.DisallowUnknownFields()
		if decoder.Decode(&body) != nil || decoder.Decode(new(any)) != io.EOF {
			ownerError(w, http.StatusBadRequest, "标签请求无效")
			return
		}
	} else {
		q := r.URL.Query()
		body.Source, body.URL = q.Get("source"), q.Get("url")
	}
	if strings.TrimSpace(body.Source) == "" || strings.TrimSpace(body.URL) == "" {
		ownerError(w, http.StatusBadRequest, "请提供作品来源和地址")
		return
	}
	// 作品 ID 和来源证据只从本站目录取，不接受客户端指定，也不触发详情补抓。
	entry, ok := s.catalog.Find(body.Source, body.URL)
	if !ok {
		ownerError(w, http.StatusNotFound, "该作品尚未收录到个人目录")
		return
	}
	work := tags.Work{ID: entry.WorkID, Source: entry.Source, Genres: entry.Genres, UpdatedAt: entry.UpdatedAt}
	if r.Method != http.MethodPost {
		writeJSON(w, http.StatusOK, s.tags.Panel(work))
		return
	}
	panel, err := s.tags.Apply(r.Context(), work, body.Change)
	switch err {
	case nil:
		writeJSON(w, http.StatusOK, struct {
			tags.Panel
			Favorited bool `json:"favorited"`
		}{panel, s.favs != nil && s.shelfURL(entry.Source, entry.URL, true) != ""})
	case tags.ErrInvalid, tags.ErrURL:
		ownerError(w, http.StatusBadRequest, err.Error())
	case tags.ErrChanged:
		ownerError(w, http.StatusConflict, err.Error())
	case tags.ErrDisabled:
		ownerError(w, http.StatusServiceUnavailable, err.Error())
	case tags.ErrMissing:
		ownerError(w, http.StatusNotFound, err.Error())
	case tags.ErrUnavailable:
		ownerError(w, http.StatusBadGateway, err.Error())
	default:
		ownerError(w, http.StatusInternalServerError, "标签更新失败，请刷新后重试")
	}
}
