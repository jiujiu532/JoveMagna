package mobilecore

import (
	"errors"
	"net/http"
)

func (s *Server) registerReaderRoutes(mux *http.ServeMux) {
	mux.HandleFunc("POST /v1/reader/open", func(w http.ResponseWriter, r *http.Request) {
		var q readerOpen
		if !decodeLibraryRequest(w, r, &q) {
			return
		}
		res, err := s.svc.openReader(r.Context(), q)
		if err != nil {
			writeLibraryError(w, err)
			return
		}
		writeJSON(w, http.StatusOK, res)
	})
	mux.HandleFunc("POST /v1/reader/window", func(w http.ResponseWriter, r *http.Request) {
		var q readerWindow
		if !decodeLibraryRequest(w, r, &q) {
			return
		}
		res, err := s.svc.readerWindow(r.Context(), q)
		if err != nil {
			writeLibraryError(w, err)
			return
		}
		writeJSON(w, http.StatusOK, res)
	})
	mux.HandleFunc("POST /v1/reader/commit", func(w http.ResponseWriter, r *http.Request) {
		var q readerCommit
		if !decodeLibraryRequest(w, r, &q) {
			return
		}
		if err := s.svc.commitReader(q); err != nil {
			writeLibraryError(w, err)
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"readerId": q.ReaderID, "seq": q.Seq})
	})
	mux.HandleFunc("POST /v1/reader/close", func(w http.ResponseWriter, r *http.Request) {
		var q struct {
			ReaderID string `json:"readerId"`
		}
		if !decodeLibraryRequest(w, r, &q) {
			return
		}
		if q.ReaderID == "" {
			writeLibraryError(w, errLibraryInvalid)
			return
		}
		s.svc.closeReader(q.ReaderID)
		writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
	})
}

func (s *Server) serveReaderImage(w http.ResponseWriter, r *http.Request, tok string) {
	q := r.URL.Query()
	if r.Method != http.MethodGet || len(q["readerId"]) != 1 || q.Get("readerId") == "" || len(q["token"]) != 1 {
		writeLibraryError(w, errLibraryInvalid)
		return
	}
	ctx := r.Context()
	if q.Get("prefetch") == "1" {
		ctx = withImagePrefetch(ctx)
	}
	data, ct, err := s.svc.readerImage(ctx, q.Get("readerId"), tok)
	if errors.Is(err, errLibraryConflict) {
		writeLibraryError(w, err)
		return
	}
	if err != nil {
		writeJSONError(w, http.StatusBadGateway, "本页暂时无法读取")
		return
	}
	w.Header().Set("Content-Type", ct)
	w.Header().Set("Cache-Control", "no-store")
	_, _ = w.Write(data)
}
