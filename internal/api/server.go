package api

import (
	"context"
	"encoding/json"
	"io/fs"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"jovecomic/internal/cache"
	"jovecomic/internal/catalog"
	"jovecomic/internal/config"
	"jovecomic/internal/downloader"
	"jovecomic/internal/httpclient"
	"jovecomic/internal/jm"
	"jovecomic/internal/owner"
	"jovecomic/internal/progress"
	"jovecomic/internal/sources"
	"jovecomic/internal/store"
	"jovecomic/internal/tags"
)

type listingCacheEntry struct {
	items     []sources.MangaCard
	createdAt time.Time
}

type detailSnapshot struct {
	info     sources.MangaInfo
	chapters []sources.Chapter
}

type Server struct {
	cfg        *config.Manager
	engine     *httpclient.Engine
	sources    []sources.Source
	imgCache   *cache.ImageCache
	dl         *downloader.Manager
	favs       *store.FavoritesStore
	sessions   *store.SessionStore
	frontendFS fs.FS
	account    *owner.Manager
	catalog    *catalog.Store
	tags       *tags.Store
	progress   *progress.Store
	jm         *jm.Client
	catalogErr atomic.Bool
	diskStats  cache.Loader[store.DiskStats]

	listMu    sync.RWMutex
	listCache map[string]listingCacheEntry

	sourceEpoch atomic.Uint64
	details     cache.Loader[detailSnapshot]
	chapters    cache.Loader[[]string]
	prefetch    chan struct{}
}

type Options struct {
	JMNative      *jm.Client `json:"-"` // 站主显式启用的进程内实例，与旧回环配置互斥。
	JMProvider    string
	JMProviderKey string `json:"-"` // 仅启动时传入解析后的本机密钥，不进入业务配置。
	NoCatalog     bool
}

func NewServer(frontendFS fs.FS, account *owner.Manager) *Server {
	return NewServerWithOptions(frontendFS, account, Options{})
}

func NewServerWithOptions(frontendFS fs.FS, account *owner.Manager, opts Options) *Server {
	// 初始化前仅显示本机配置提示，不加载私人书库，不预热真实来源。
	if !account.Configured() {
		return &Server{frontendFS: frontendFS, account: account}
	}
	cfg := config.NewManager()
	c := cfg.Get()

	engine := httpclient.NewEngine(c.PerHostConcurrency)
	engine.SetProxy(c.ProxyMode, c.ProxyHost, c.ProxyPort)
	cfg.SetProxyChangeHook(func(mode, host string, port int) {
		engine.SetProxy(mode, host, port)
	})

	srcs := sources.AllSources(engine)
	favs := store.NewFavoritesStore(cfg.Dir())
	sessions := store.NewSessionStore(cfg.Dir())

	// Restore saved cookies into source jars
	for _, s := range srcs {
		if raw, ok := sessions.GetCookie(s.Name()); ok {
			if cookies, err := store.ParseCookieInput(raw, s.BaseURL()); err == nil {
				_ = engine.SetSourceCookies(s.Name(), s.BaseURL(), cookies)
			}
		}
	}

	dl := downloader.NewManager(engine, c.ChapterConcurrency, c.ImageConcurrency)

	srv := &Server{
		cfg:        cfg,
		engine:     engine,
		sources:    srcs,
		imgCache:   cache.NewImageCache(256<<20, 2*time.Hour),
		dl:         dl,
		favs:       favs,
		sessions:   sessions,
		frontendFS: frontendFS,
		account:    account,
		listCache:  make(map[string]listingCacheEntry),
		prefetch:   make(chan struct{}, 4),
	}
	srv.openPlatform(opts)
	dl.SetOnSourceComplete(func(source, mangaURL, chapterNum string, isRaw bool) {
		// 下载进度只跟随同来源的改址，不能把其他版本的完成记录当作本章已下。
		if f, ambiguous := srv.shelfMatch(source, mangaURL, false); !ambiguous && f.URL != "" {
			favs.UpdateDownloadHistoryFor(f.Source, f.URL, chapterNum, isRaw)
		}
	})
	go srv.prewarmHome()
	return srv
}

func (s *Server) prewarmHome() {
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	items := s.fetchListingItems(ctx, "popular", "", 1)
	s.rememberCards(items)
	if len(items) == 0 {
		return
	}
	limit := 18
	if len(items) < limit {
		limit = len(items)
	}
	var group sync.WaitGroup
	for _, it := range items[:limit] {
		if it.Cover != "" {
			group.Go(func() { s.warmImage(ctx, s.findSource(it.Source), it.Cover, true) })
		}
	}
	group.Wait()
}

// Handler 只公开登录需要的静态外壳和两个身份入口。其余路径默认由站主保护。
func (s *Server) Handler(behindTLSProxy bool) http.Handler {
	access := &ownerAccess{account: s.account, proxy: behindTLSProxy}
	entry := http.NewServeMux()
	entry.HandleFunc("GET /api/owner/status", access.status)
	entry.HandleFunc("POST /api/owner/login", access.login)
	if s.frontendFS != nil {
		assets := http.FileServer(http.FS(s.frontendFS))
		entry.Handle("GET /{$}", assets)
		entry.Handle("GET /index.html", assets)
		// 只复用 Vite 内嵌的脚本、字体和样式；业务图片仍逐次检查身份。
		entry.HandleFunc("GET /assets/", func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Cache-Control", "private, max-age=3600")
			assets.ServeHTTP(w, r)
		})
	}
	private := s.businessRoutes()
	private.HandleFunc("GET /api/owner/devices", access.devices)
	private.HandleFunc("POST /api/owner/logout", access.revoke)
	private.HandleFunc("POST /api/owner/devices/{id}/revoke", access.revoke)
	entry.Handle("/", access.private(private))
	return access.protect(entry)
}

func (s *Server) businessRoutes() *http.ServeMux {
	mux := http.NewServeMux()

	mux.HandleFunc("GET /api/catalog", s.handleCatalog)
	s.registerTags(mux)
	s.registerProgress(mux)
	s.registerJM(mux)

	// Sources & browse
	mux.HandleFunc("GET /api/sources", s.handleSources)
	mux.HandleFunc("GET /api/search", s.handleSearch)
	mux.HandleFunc("GET /api/popular", s.handlePopular)
	mux.HandleFunc("GET /api/latest", s.handleLatest)
	mux.HandleFunc("GET /api/manga", s.handleMangaDetail)
	mux.HandleFunc("GET /api/chapter-images", s.handleChapterImages)
	mux.HandleFunc("GET /api/cross-source", s.handleCrossSource)

	// Image proxy & prefetch
	mux.HandleFunc("GET /api/img-proxy", s.handleImgProxy)
	mux.HandleFunc("POST /api/img-prefetch", s.handleImgPrefetch)

	// Downloads & SSE
	mux.HandleFunc("POST /api/download", s.handleDownloadStart)
	mux.HandleFunc("GET /api/download/status", s.handleDownloadStatus)
	mux.HandleFunc("GET /api/download/events", s.handleDownloadEvents)
	mux.HandleFunc("POST /api/download/pause/{id}", s.handleDownloadPause)
	mux.HandleFunc("POST /api/download/resume/{id}", s.handleDownloadResume)
	mux.HandleFunc("POST /api/download/cancel/{id}", s.handleDownloadCancel)
	mux.HandleFunc("POST /api/download/cancel-all", s.handleDownloadCancelAll)
	mux.HandleFunc("POST /api/download/clear-finished", s.handleDownloadClearFinished)
	mux.HandleFunc("POST /api/download/zip", s.handleDownloadZip)
	mux.HandleFunc("GET /api/download/logs", s.handleDownloadLogs)
	mux.HandleFunc("GET /api/download/history", s.handleDownloadHistory)
	mux.HandleFunc("POST /api/download/history/clear", s.handleDownloadHistoryClear)

	// Favorites & reading history
	mux.HandleFunc("GET /api/favorites", s.handleFavoritesList)
	mux.HandleFunc("POST /api/favorites/add", s.handleFavoritesAdd)
	mux.HandleFunc("POST /api/favorites/remove", s.handleFavoritesRemove)
	mux.HandleFunc("POST /api/favorites/update-group", s.handleFavoritesUpdateGroup)
	mux.HandleFunc("GET /api/favorites/check", s.handleFavoritesCheck)
	mux.HandleFunc("POST /api/favorites/groups/add", s.handleFavoritesAddGroup)
	mux.HandleFunc("POST /api/favorites/groups/remove", s.handleFavoritesRemoveGroup)
	mux.HandleFunc("POST /api/favorites/import-urls", s.handleFavoritesImportURLs)
	mux.HandleFunc("POST /api/favorites/sync-from-source", s.handleFavoritesSyncFromSource)
	mux.HandleFunc("POST /api/favorites/check-updates", s.handleFavoritesCheckUpdates)

	mux.HandleFunc("GET /api/reading-history", s.handleReadingHistoryList)
	mux.HandleFunc("POST /api/reading-history", s.handleReadingHistoryAdd)
	mux.HandleFunc("POST /api/reading-history/clear", s.handleReadingHistoryClear)

	// Source sessions (Cookie)
	mux.HandleFunc("GET /api/source-sessions", s.handleSessionsList)
	mux.HandleFunc("POST /api/source-sessions", s.handleSessionsSave)
	mux.HandleFunc("DELETE /api/source-sessions", s.handleSessionsClear)

	// Config, health & stats
	mux.HandleFunc("GET /api/config", s.handleConfigGet)
	mux.HandleFunc("POST /api/config", s.handleConfigSave)
	mux.HandleFunc("POST /api/search-history/clear", s.handleClearSearchHistory)
	mux.HandleFunc("GET /api/health", s.handleHealth)
	mux.HandleFunc("GET /api/stats", s.handleStats)

	// Embedded SPA frontend
	if s.frontendFS != nil {
		fileServer := http.FileServer(http.FS(s.frontendFS))
		mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
			if strings.HasPrefix(r.URL.Path, "/api/") {
				http.NotFound(w, r)
				return
			}
			clean := strings.TrimPrefix(r.URL.Path, "/")
			if clean == "" {
				clean = "index.html"
			}
			if _, err := fs.Stat(s.frontendFS, clean); err == nil {
				fileServer.ServeHTTP(w, r)
				return
			}
			// SPA fallback to index.html
			r2 := r.Clone(r.Context())
			r2.URL.Path = "/"
			fileServer.ServeHTTP(w, r2)
		})
	}

	return mux
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

func decodeJSON(r *http.Request, dst any) error {
	defer r.Body.Close()
	return json.NewDecoder(r.Body).Decode(dst)
}

func (s *Server) findSource(nameOrURL string) sources.Source {
	if nameOrURL == "" {
		return nil
	}
	for _, src := range s.sources {
		if strings.EqualFold(src.Name(), nameOrURL) {
			return src
		}
	}
	if u, err := url.Parse(nameOrURL); err == nil && u.Hostname() != "" {
		host := strings.ToLower(u.Hostname())
		for _, src := range s.sources {
			if bu, err := url.Parse(src.BaseURL()); err == nil {
				bh := strings.ToLower(bu.Hostname())
				if host == bh || strings.HasSuffix(host, "."+bh) || strings.HasSuffix(bh, "."+host) {
					return src
				}
			}
		}
	}
	return nil
}
