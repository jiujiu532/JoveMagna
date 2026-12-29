package mobilecore

import (
	"net/http"
	"strconv"
	"strings"
)

const currentCoreVersion = "2.0"

// 启动只返回可见区所需的本机投影，下载游标只描述下载域，不能当成全库修订。
type bootstrapData struct {
	CoreVersion      string             `json:"coreVersion"`
	Capabilities     []string           `json:"capabilities"`
	Settings         AppSettings        `json:"settings"`
	Sources          []SourceDescriptor `json:"sources"`
	ShelfPreview     []ShelfEntry       `json:"shelfPreview"`
	ReadLaterPreview []ReadLaterEntry   `json:"readLaterPreview,omitempty"`
	MoreReadLater    bool               `json:"moreReadLater,omitempty"`
	Recent           []HistoryEntry     `json:"recent"`
	MoreHistory      bool               `json:"moreHistory"`
	TaskCounts       DownloadSummary    `json:"taskCounts"`
}

func (s *Service) bootstrap() bootstrapData {
	shelf, history, readLater := s.store.ListShelf(), s.store.ListHistory(), s.store.ListReadLater()
	counts := s.downloader.Summary()
	counts.Tasks = nil
	settings := s.store.Settings()
	sources := s.ListSources()
	for i := range sources {
		sources[i].Enabled = !settings.DisabledSources[sources[i].ID]
	}
	return bootstrapData{
		CoreVersion:      currentCoreVersion,
		Capabilities:     []string{"offlineDetail", "downloadSummary", "settingsPatch", "localCover", "browseStream", "libraryV2", "readerWindow", "reliabilityV1", "readerProV1", "discoverFavV1", "smartShelfV1", "readerLayoutV1", "localComicsV1", "migrationV1"},
		Settings:         settings,
		Sources:          sources,
		TaskCounts:       counts,
		ShelfPreview:     shelf[:min(len(shelf), 48)],
		ReadLaterPreview: readLater[:min(len(readLater), 48)],
		MoreReadLater:    len(readLater) > 48,
		Recent:           history[:min(len(history), 12)],
		MoreHistory:      len(history) > 12,
	}
}

func coverCacheKey(sourceID, bookID, coverURL string) string {
	return "cover::" + sourceID + "::" + bookID + "::" + coverURL
}

// 书架和历史的占位封面不能在启动时意外访问来源。
func (s *Service) cachedCover(key string) (memCachedImage, bool) {
	if image, ok := s.readMemCache(key); ok {
		return image, true
	}
	if data, ok := s.store.ReadDiskCache(key); ok {
		ct := http.DetectContentType(data)
		s.writeMemCache(key, data, ct)
		return memCachedImage{data: data, contentType: ct}, true
	}
	return memCachedImage{}, false
}

func (s *Server) registerLocalReads(mux *http.ServeMux) {
	mux.HandleFunc("GET /v1/bootstrap", func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, http.StatusOK, s.svc.bootstrap())
	})
	mux.HandleFunc("GET /v1/downloads/summary", func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		if !q.Has("after") && !q.Has("epoch") {
			writeJSON(w, http.StatusOK, s.svc.downloader.Summary())
			return
		}
		after, err := strconv.ParseUint(q.Get("after"), 10, 64)
		if err != nil || q.Get("epoch") == "" {
			writeJSONError(w, http.StatusBadRequest, "invalid download cursor")
			return
		}
		state := s.svc.downloader.WaitSummary(r.Context(), q.Get("epoch"), after)
		if r.Context().Err() == nil {
			writeJSON(w, http.StatusOK, state)
		}
	})
	mux.HandleFunc("GET /v1/reader/offline", func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		source, id := q.Get("source"), q.Get("id")
		if strings.TrimSpace(source) == "" || strings.TrimSpace(id) == "" {
			writeJSONError(w, http.StatusBadRequest, "missing source or id")
			return
		}
		detail, ok := s.svc.OfflineDetail(source, id, q.Get("chapter"))
		if !ok {
			writeJSON(w, http.StatusOK, map[string]any{"detail": nil, "code": "OFFLINE_MISSING"})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"detail": detail})
	})
}
