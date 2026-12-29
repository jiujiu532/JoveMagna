package api

import (
	"encoding/json"
	"io"
	"mime"
	"net/http"
	"strconv"

	"jovecomic/internal/jm"
	"jovecomic/internal/sources"
)

// 只挂在 businessRoutes 下。提供方拒绝授权不等于本站退出，不能返回 401。
func (s *Server) registerJM(mux *http.ServeMux) {
	mux.HandleFunc("GET /api/jm/status", func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, http.StatusOK, s.jm.Status(r.Context()))
	})
	mux.HandleFunc("GET /api/jm/browse", func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		cards, err := s.jm.Browse(r.Context(), q.Get("kind"), q.Get("q"), q.Get("period"), jmPage(r))
		if err != nil && err != sources.ErrPartialListing {
			jmError(w, err)
			return
		}
		s.rememberCards(cards)
		response := map[string]any{"items": cards}
		// 原生周选只有一期，旧回环则按页码查往期。
		if q.Get("kind") == "weekly" && !s.jm.IsNative() {
			response["weekly_archive"] = true
		}
		if err == sources.ErrPartialListing {
			response["partial"] = true
		}
		writeJSON(w, http.StatusOK, response)
	})
	mux.HandleFunc("GET /api/jm/album", func(w http.ResponseWriter, r *http.Request) {
		album, err := s.jm.Album(r.Context(), r.URL.Query().Get("id"))
		if err != nil {
			jmError(w, err)
			return
		}
		writeJSON(w, http.StatusOK, album)
	})
	mux.HandleFunc("GET /api/jm/favorites", func(w http.ResponseWriter, r *http.Request) {
		items, err := s.jm.Favorites(r.Context(), r.URL.Query().Get("folder"), jmPage(r))
		if err != nil {
			jmError(w, err)
			return
		}
		writeJSON(w, http.StatusOK, items)
	})
	mux.HandleFunc("POST /api/jm/action", func(w http.ResponseWriter, r *http.Request) {
		var body jm.Action
		if !jmBody(w, r, &body) {
			return
		}
		err := s.jm.Action(r.Context(), body)
		// 即便回执丢失，提供方也可能已切换身份，后续请求必须重新取数。
		if body.Action == "link" || body.Action == "unlink" {
			s.sourceEpoch.Add(1)
		}
		if err != nil {
			jmError(w, err)
			return
		}
		writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
	})
	mux.HandleFunc("POST /api/jm/import", func(w http.ResponseWriter, r *http.Request) {
		var body jm.ImportRequest
		if !jmBody(w, r, &body) {
			return
		}
		result, err := s.jm.Import(r.Context(), body, s.favs)
		if err != nil {
			jmError(w, err)
			return
		}
		if body.Action == "confirm" && result.Added != 0 {
			s.rememberCards(result.Items)
		}
		writeJSON(w, http.StatusOK, result)
	})
}

func jmPage(r *http.Request) int {
	raw := r.URL.Query().Get("page")
	if raw == "" {
		return 1
	}
	page, err := strconv.Atoi(raw)
	if err != nil {
		return 0
	}
	return page
}

func jmBody(w http.ResponseWriter, r *http.Request, dst any) bool {
	kind, _, _ := mime.ParseMediaType(r.Header.Get("Content-Type"))
	if kind != "application/json" {
		writeJSON(w, http.StatusUnsupportedMediaType, map[string]string{"error": "需要 JSON 请求"})
		return false
	}
	dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, 32<<10))
	dec.DisallowUnknownFields()
	if dec.Decode(dst) != nil || dec.Decode(new(any)) != io.EOF {
		jmError(w, jm.ErrInvalid)
		return false
	}
	return true
}

func jmError(w http.ResponseWriter, err error) {
	code := http.StatusBadGateway
	switch err {
	case jm.ErrInvalid:
		code = http.StatusBadRequest
	case jm.ErrIdentity, jm.ErrPreview, jm.ErrOperation, jm.ErrCheckin:
		code = http.StatusConflict
	case jm.ErrUnsupported:
		code = http.StatusNotImplemented
	case jm.ErrDisabled:
		code = http.StatusServiceUnavailable
	case jm.ErrShelf:
		code = http.StatusInternalServerError
	case jm.ErrRejected:
		code = http.StatusUnprocessableEntity
	case jm.ErrUnknown, jm.ErrUnavailable:
	default:
		err = jm.ErrUnavailable
	}
	writeJSON(w, code, map[string]string{"error": err.Error()})
}
