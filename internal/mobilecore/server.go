package mobilecore

import (
	"context"
	"crypto/rand"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"strconv"
	"strings"
	"time"
)

// Server 在进程内 127.0.0.1 随机端口提供受随机令牌保护的 REST + 二进制图片接口。
type Server struct {
	svc      *Service
	token    string
	listener net.Listener
	httpSrv  *http.Server
}

func StartServer(opts ServiceOptions) (*Server, error) {
	svc, err := NewService(opts)
	if err != nil {
		return nil, err
	}
	rawTok := make([]byte, 24)
	if _, err := rand.Read(rawTok); err != nil {
		svc.Close()
		return nil, err
	}
	tok := hex.EncodeToString(rawTok)

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		svc.Close()
		return nil, err
	}

	s := &Server{
		svc:      svc,
		token:    tok,
		listener: ln,
	}
	mux := http.NewServeMux()
	s.registerRoutes(mux)
	s.httpSrv = &http.Server{
		Handler:           s.authMiddleware(mux),
		ReadHeaderTimeout: 10 * time.Second,
	}
	go func() {
		_ = s.httpSrv.Serve(ln)
	}()
	return s, nil
}

func (s *Server) Addr() string      { return s.listener.Addr().String() }
func (s *Server) Token() string     { return s.token }
func (s *Server) Service() *Service { return s.svc }

func (s *Server) Stop() {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	// 先唤醒下载长轮询，否则 Shutdown 会等到请求超时。
	if s.svc != nil {
		s.svc.readers.stop()
		s.svc.Downloader().Close()
	}
	if s.httpSrv != nil {
		_ = s.httpSrv.Shutdown(ctx)
	}
	if s.svc != nil {
		s.svc.Close()
	}
}

func (s *Server) authMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		got := r.Header.Get("X-Jove-Token")
		if got == "" {
			got = r.URL.Query().Get("token_auth")
		}
		if subtle.ConstantTimeCompare([]byte(got), []byte(s.token)) != 1 {
			writeJSONError(w, http.StatusUnauthorized, "unauthorized")
			return
		}
		next.ServeHTTP(w, r)
	})
}

func (s *Server) registerRoutes(mux *http.ServeMux) {
	s.registerLocalReads(mux)
	s.registerReaderRoutes(mux)
	s.registerLibraryRoutes(mux)
	s.registerBackupRoutes(mux)
	s.registerBookPrefsRoutes(mux)
	s.registerImageFavoritesRoutes(mux)
	s.registerDiscoverFavRoutes(mux)
	s.registerSmartShelfDownloadRoutes(mux)
	s.registerLocalComicRoutes(mux)
	s.registerMigrationRoutes(mux)
	mux.HandleFunc("GET /v1/browse/stream", s.handleBrowseStream)
	mux.HandleFunc("GET /v1/books/chapters", s.handleBookChapters)
	mux.HandleFunc("/v1/health", func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "sources": len(s.svc.ListSources())})
	})

	mux.HandleFunc("/v1/sources", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet {
			writeJSONError(w, http.StatusMethodNotAllowed, "method not allowed")
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"sources": s.svc.ListSources()})
	})

	mux.HandleFunc("/v1/sources/toggle", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			writeJSONError(w, http.StatusMethodNotAllowed, "method not allowed")
			return
		}
		var req struct {
			SourceID string `json:"sourceId"`
			Enabled  bool   `json:"enabled"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil || req.SourceID == "" {
			writeJSONError(w, http.StatusBadRequest, "invalid payload")
			return
		}
		list, err := s.svc.SetSourceEnabled(req.SourceID, req.Enabled)
		if err != nil {
			writeJSONError(w, http.StatusInternalServerError, err.Error())
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"sources": list})
	})

	mux.HandleFunc("/v1/sources/probe", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			writeJSONError(w, http.StatusMethodNotAllowed, "method not allowed")
			return
		}
		var req struct {
			SourceID string `json:"sourceId"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil || req.SourceID == "" {
			writeJSONError(w, http.StatusBadRequest, "invalid payload")
			return
		}
		writeJSON(w, http.StatusOK, s.svc.ProbeSource(r.Context(), req.SourceID))
	})

	mux.HandleFunc("/v1/discover", func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		page, _ := strconv.Atoi(q.Get("page"))
		resp := s.svc.Discover(r.Context(), q.Get("source"), q.Get("kind"), page)
		writeJSON(w, http.StatusOK, resp)
	})

	mux.HandleFunc("/v1/search", func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		page, _ := strconv.Atoi(q.Get("page"))
		resp := s.svc.Search(r.Context(), q.Get("q"), q.Get("source"), page)
		writeJSON(w, http.StatusOK, resp)
	})

	mux.HandleFunc("/v1/detail", func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		sourceID := q.Get("source")
		bookID := q.Get("id")
		if sourceID == "" || bookID == "" {
			writeJSONError(w, http.StatusBadRequest, "missing source or id")
			return
		}
		detail, err := s.svc.GetDetail(r.Context(), sourceID, bookID)
		if err != nil {
			writeBookError(w, err)
			return
		}
		writeJSON(w, http.StatusOK, detail)
	})

	mux.HandleFunc("/v1/chapter/manifest", func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		sourceID := q.Get("source")
		bookID := q.Get("book")
		chapterID := q.Get("chapter")
		title := q.Get("title")
		if sourceID == "" || bookID == "" || chapterID == "" {
			writeJSONError(w, http.StatusBadRequest, "missing chapter parameters")
			return
		}
		selected := ChapterSummary{ID: chapterID, Title: title, EditionKey: q.Get("editionKey"), ChapterKey: q.Get("chapterKey")}
		manifest, err := s.svc.chapterManifest(r.Context(), sourceID, bookID, selected)
		if err != nil {
			writeBookError(w, err)
			return
		}
		writeJSON(w, http.StatusOK, manifest)
	})

	mux.HandleFunc("/v1/image", func(w http.ResponseWriter, r *http.Request) {
		tok := r.URL.Query().Get("token")
		if tok == "" {
			writeJSONError(w, http.StatusBadRequest, "missing token")
			return
		}
		if r.URL.Query().Has("readerId") {
			s.serveReaderImage(w, r, tok)
			return
		}
		data, ct, err := s.svc.FetchImageByToken(r.Context(), tok)
		if err != nil {
			writeJSONError(w, http.StatusBadGateway, err.Error())
			return
		}
		w.Header().Set("Content-Type", ct)
		w.Header().Set("Cache-Control", "private, max-age=3600")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(data)
	})

	mux.HandleFunc("/v1/cover", func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		sourceID := q.Get("source")
		bookID := q.Get("id")
		coverURL := q.Get("url")
		altURL := q.Get("alt")
		if sourceID == "" && coverURL == "" {
			writeJSONError(w, http.StatusBadRequest, "missing cover parameters")
			return
		}
		if data, ct, ok, isCustom := s.svc.Store().ReadCustomCoverBytes(sourceID, bookID, coverURL); ok {
			w.Header().Set("Content-Type", ct)
			w.Header().Set("Cache-Control", "private, max-age=86400")
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write(data)
			return
		} else if isCustom {
			writeJSONError(w, http.StatusNotFound, "cover not cached")
			return
		}
		// 本地书封面来自应用私有书库，首次读取也不依赖网络封面缓存。
		if q.Get("localOnly") == "1" && sourceID != LocalSourceID {
			img, ok := s.svc.cachedCover(coverCacheKey(sourceID, bookID, coverURL))
			if !ok {
				writeJSONError(w, http.StatusNotFound, "cover not cached")
				return
			}
			w.Header().Set("Content-Type", img.contentType)
			w.Header().Set("Cache-Control", "private, max-age=86400")
			_, _ = w.Write(img.data)
			return
		}
		data, ct, err := s.svc.FetchCover(r.Context(), sourceID, bookID, coverURL, altURL)
		if err != nil {
			writeJSONError(w, http.StatusBadGateway, err.Error())
			return
		}
		w.Header().Set("Content-Type", ct)
		w.Header().Set("Cache-Control", "private, max-age=86400")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(data)
	})

	mux.HandleFunc("/v1/shelf", func(w http.ResponseWriter, r *http.Request) {
		switch r.Method {
		case http.MethodGet:
			writeJSON(w, http.StatusOK, map[string]any{"items": s.svc.ListShelfWithStats()})
		case http.MethodPost:
			var entry ShelfEntry
			if err := json.NewDecoder(r.Body).Decode(&entry); err != nil || entry.SourceID == "" || entry.BookID == "" {
				writeJSONError(w, http.StatusBadRequest, "invalid shelf entry")
				return
			}
			if err := s.svc.Store().UpsertShelf(entry); err != nil {
				writeJSONError(w, http.StatusInternalServerError, err.Error())
				return
			}
			writeJSON(w, http.StatusOK, map[string]any{"ok": true, "items": s.svc.ListShelfWithStats()})
		case http.MethodDelete:
			bookKey := r.URL.Query().Get("bookKey")
			if bookKey == "" {
				writeJSONError(w, http.StatusBadRequest, "missing bookKey")
				return
			}
			if err := s.svc.Store().RemoveShelf(bookKey); err != nil {
				writeJSONError(w, http.StatusInternalServerError, err.Error())
				return
			}
			writeJSON(w, http.StatusOK, map[string]any{"ok": true, "items": s.svc.ListShelfWithStats()})
		default:
			writeJSONError(w, http.StatusMethodNotAllowed, "method not allowed")
		}
	})

	mux.HandleFunc("/v1/history", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet {
			writeJSONError(w, http.StatusMethodNotAllowed, "method not allowed")
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"items": s.svc.Store().ListHistory()})
	})

	mux.HandleFunc("POST /v1/history/clear", s.handleHistoryClear)
	mux.HandleFunc("/v1/search/history", s.handleSearchHistory)

	mux.HandleFunc("/v1/progress", func(w http.ResponseWriter, r *http.Request) {
		switch r.Method {
		case http.MethodGet:
			bookKey := r.URL.Query().Get("bookKey")
			anchor, ok := s.svc.Store().GetAnchor(bookKey)
			writeJSON(w, http.StatusOK, map[string]any{"found": ok, "anchor": anchor})
		case http.MethodPost:
			var req struct {
				Anchor      ReadingAnchor `json:"anchor"`
				Title       string        `json:"title"`
				CoverURL    string        `json:"coverUrl"`
				AltCoverURL string        `json:"altCoverUrl"`
			}
			if err := json.NewDecoder(r.Body).Decode(&req); err != nil || req.Anchor.SourceID == "" || req.Anchor.BookID == "" {
				writeJSONError(w, http.StatusBadRequest, "invalid progress payload")
				return
			}
			a := req.Anchor
			key := BookKey(a.SourceID, a.BookID)
			if !validCatalogBook(a.SourceID, a.BookID) || (a.BookKey != "" && a.BookKey != key) ||
				((a.EditionKey != "" || a.ChapterKey != "") && !validChapterIdentity(key, ChapterSummary{ID: a.ChapterID, EditionKey: a.EditionKey, ChapterKey: a.ChapterKey})) {
				writeLibraryError(w, errLibraryInvalid)
				return
			}
			if err := s.svc.Store().SaveProgress(req.Anchor, req.Title, req.CoverURL, req.AltCoverURL); err != nil {
				if errors.Is(err, errLibraryConflict) || errors.Is(err, errLibraryInvalid) {
					writeLibraryError(w, err)
				} else {
					writeLibraryError(w, errLibraryStorage)
				}
				return
			}
			writeJSON(w, http.StatusOK, map[string]any{"ok": true})
		default:
			writeJSONError(w, http.StatusMethodNotAllowed, "method not allowed")
		}
	})

	mux.HandleFunc("/v1/downloads", func(w http.ResponseWriter, r *http.Request) {
		switch r.Method {
		case http.MethodGet:
			writeJSON(w, http.StatusOK, s.svc.Downloader().Overview(s.svc.Store().CacheBytes()))
		case http.MethodPost:
			var req EnqueueDownloadRequest
			if err := json.NewDecoder(r.Body).Decode(&req); err != nil || req.SourceID == "" || req.BookID == "" || len(req.Chapters) == 0 {
				writeJSONError(w, http.StatusBadRequest, "invalid download enqueue payload")
				return
			}
			tasks, err := s.svc.Downloader().enqueue(req)
			if err != nil {
				writeLibraryError(w, err)
				return
			}
			writeJSON(w, http.StatusOK, map[string]any{"tasks": tasks})
		default:
			writeJSONError(w, http.StatusMethodNotAllowed, "method not allowed")
		}
	})

	mux.HandleFunc("/v1/downloads/action", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			writeJSONError(w, http.StatusMethodNotAllowed, "method not allowed")
			return
		}
		var req struct {
			TaskID    string `json:"taskId"`
			Action    string `json:"action"` // pause | resume | cancel | deleteChapter
			BookKey   string `json:"bookKey"`
			ChapterID string `json:"chapterId"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			writeJSONError(w, http.StatusBadRequest, "invalid action payload")
			return
		}
		switch strings.TrimSpace(req.Action) {
		case "pause":
			s.svc.Downloader().Pause(req.TaskID)
		case "resume":
			if !s.svc.Downloader().Resume(req.TaskID) {
				writeJSONError(w, http.StatusBadRequest, "任务不可用或来源已停用")
				return
			}
		case "cancel":
			s.svc.Downloader().Cancel(req.TaskID)
		case "deleteChapter":
			if req.BookKey == "" || req.ChapterID == "" {
				writeLibraryError(w, errLibraryInvalid)
				return
			}
			if err := s.svc.Downloader().DeleteChapter(req.BookKey, req.ChapterID); err != nil {
				if err == errLibraryInvalid {
					writeLibraryError(w, err)
				} else {
					writeLibraryError(w, errLibraryStorage)
				}
				return
			}
		case "resumePending", "resume_pending":
			s.svc.Downloader().ResumePending()
		case "resumeAll", "resume_all":
			s.svc.Downloader().ResumeAll()
		case "pauseAll", "pause_all":
			s.svc.Downloader().PauseAll()
		case "retryFailed", "retry_failed":
			s.svc.Downloader().RetryFailed()
		case "clearFinished", "clear_finished":
			s.svc.Downloader().ClearFinished()
		case "repairChapter", "repair_chapter":
			if err := s.svc.Downloader().RepairChapter(req.BookKey, req.ChapterID); err != nil {
				writeLibraryError(w, err)
				return
			}
		default:
			writeJSONError(w, http.StatusBadRequest, "unknown action")
			return
		}
		writeJSON(w, http.StatusOK, s.svc.Downloader().Overview(s.svc.Store().CacheBytes()))
	})

	mux.HandleFunc("/v1/cache/clear", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			writeJSONError(w, http.StatusMethodNotAllowed, "method not allowed")
			return
		}
		if err := s.svc.Store().ClearDiskCache(); err != nil {
			writeJSONError(w, http.StatusInternalServerError, err.Error())
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"ok": true, "cacheBytes": s.svc.Store().CacheBytes()})
	})

	mux.HandleFunc("/v1/settings", func(w http.ResponseWriter, r *http.Request) {
		switch r.Method {
		case http.MethodGet:
			writeJSON(w, http.StatusOK, s.svc.Store().Settings())
		case http.MethodPatch:
			s.handleSettingsPatch(w, r)
		case http.MethodPost:
			var next AppSettings
			if err := json.NewDecoder(r.Body).Decode(&next); err != nil {
				writeJSONError(w, http.StatusBadRequest, "invalid settings payload")
				return
			}
			saved, err := s.svc.UpdateSettings(next)
			if err != nil {
				writeJSONError(w, http.StatusInternalServerError, err.Error())
				return
			}
			writeJSON(w, http.StatusOK, saved)
		default:
			writeJSONError(w, http.StatusMethodNotAllowed, "method not allowed")
		}
	})
}

// 详情和清单既可能回源失败，也可能读到损坏的本机数据。包装后的错误保留书库错误码。
func writeBookError(w http.ResponseWriter, err error) {
	if errors.Is(err, errLibraryInvalid) || errors.Is(err, errLibraryConflict) || errors.Is(err, errLibraryStorage) {
		writeLibraryError(w, err)
		return
	}
	writeJSONError(w, http.StatusBadGateway, err.Error())
}

func writeJSON(w http.ResponseWriter, status int, payload any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(payload)
}

func writeJSONError(w http.ResponseWriter, status int, message string) {
	writeJSON(w, status, map[string]any{"error": fmt.Sprintf("%s", message)})
}
