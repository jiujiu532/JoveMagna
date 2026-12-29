package mobilecore

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/http"
	"regexp"
	"slices"
	"strings"
	"sync"
	"time"

	"jmgo.invalid/jmgo"
	"jovecomic/internal/httpclient"
	"jovecomic/internal/sources"
)

var jmIDQueryPattern = regexp.MustCompile(`(?i)^(?:jm)?([0-9]{4,12})$`)

type imageTokenTarget struct {
	kind        string // "offline" | "remote" | "jm"
	sourceID    string
	bookKey     string
	chapterID   string
	fileName    string
	publication string // 离线句柄只指向签发时的完整清单
	remoteURL   string
	referer     string
	jmPage      *jmgo.Page
	cacheKey    string
	contentType string
}

type ServiceOptions struct {
	DataDir        string
	GeneralSources []sources.Source
	JMClient       *jmgo.Client
	Engine         *httpclient.Engine
}

// Service 聚合 6 通用源与 JMGo 游客源、离线下载与本地书库，供进程内回环服务调用。
type Service struct {
	store      *LocalStore
	comicMu    sync.Mutex // 限制同一时刻只有一个归档在解压或打包，不占下载与阅读锁。
	library    libraryState
	catalog    catalogState
	browse     browseRequests
	readers    readerSessions
	engine     *httpclient.Engine
	downloader *OfflineDownloader

	generalList []sources.Source
	generalMap  map[string]sources.Source

	jmMu          sync.RWMutex
	jmClient      *jmgo.Client
	jmAlbums      map[string]jmgo.Album
	customJM      bool
	tokenMu       sync.RWMutex
	imageTokens   map[string]imageTokenTarget
	tokenOrder    []string
	images        imageScheduler
	backups       backupManager
	migrations    migrationManager
	memCacheMu    sync.Mutex
	memCache      map[string]memCachedImage
	memCacheKeys  []string
	memCacheBytes int
}

type memCachedImage struct {
	data        []byte
	contentType string
}

const (
	maxImageTokens   = 4096
	maxMemCacheItem  = 64
	maxMemCacheBytes = 24 << 20 // 仅计 Go 持有的压缩图，Android 解码图另计。
)

func NewService(opts ServiceOptions) (*Service, error) {
	store, err := NewLocalStore(opts.DataDir)
	if err != nil {
		return nil, err
	}
	eng := opts.Engine
	if eng == nil {
		eng = httpclient.NewEngine(16)
	}
	var jmTr *dynamicJMTransport
	if opts.JMClient == nil {
		jmTr = newDynamicJMTransport()
	}
	applyProxy := func(mode, host string, port int) {
		eng.SetProxy(mode, host, port)
		if jmTr != nil {
			jmTr.SetProxy(mode, host, port)
		}
	}
	store.applyProxy = applyProxy
	cfg := store.Settings()
	if cfg.ProxyMode != "none" && cfg.ProxyHost != "" && cfg.ProxyPort > 0 {
		applyProxy(cfg.ProxyMode, cfg.ProxyHost, cfg.ProxyPort)
	}

	gen := opts.GeneralSources
	if gen == nil {
		gen = sources.AllSources(eng)
	}
	gen = slices.DeleteFunc(slices.Clone(gen), func(src sources.Source) bool { return src.Name() == LocalSourceID })
	genMap := make(map[string]sources.Source, len(gen))
	for _, src := range gen {
		genMap[src.Name()] = src
	}

	jm := opts.JMClient
	customJM := jm != nil
	if jm == nil {
		jm, err = jmgo.NewClient(jmgo.Options{Media: true, Transport: jmTr})
		if err != nil {
			return nil, err
		}
	}

	svc := &Service{
		store:       store,
		engine:      eng,
		generalList: gen,
		generalMap:  genMap,
		jmClient:    jm,
		jmAlbums:    map[string]jmgo.Album{},
		customJM:    customJM,
		imageTokens: map[string]imageTokenTarget{},
		memCache:    map[string]memCachedImage{},
	}
	// 本机核心独占私有书库，冷启时尚无选择器、导出请求或下载任务。
	cleanupComicExchange(store.Root())
	svc.downloader = NewOfflineDownloader(svc, store.Root())
	store.onSourceDisabled = func(id string) {
		svc.browse.cancelSource(id)
		svc.images.cancelSource(id)
		svc.downloader.pauseSource(id)
	}
	store.onWifiOnlyChange = func(_ bool) {
		svc.downloader.Wake()
	}
	return svc, nil
}

func (s *Service) Close() {
	s.readers.stop()
	s.library.stop()
	s.backups.close()
	if s.downloader != nil {
		s.downloader.Close()
	}
	s.images.close()
	s.memCacheMu.Lock()
	s.memCache = nil
	s.memCacheKeys = nil
	s.memCacheBytes = 0
	s.memCacheMu.Unlock()
	s.jmMu.RLock()
	jm := s.jmClient
	s.jmMu.RUnlock()
	if jm != nil {
		jm.CloseIdleConnections()
	}
}

func (s *Service) Store() *LocalStore             { return s.store }
func (s *Service) Downloader() *OfflineDownloader { return s.downloader }

func (s *Service) ListSources() []SourceDescriptor {
	out := make([]SourceDescriptor, 0, len(s.generalList)+1)
	out = append(out, SourceDescriptor{
		ID:          JMSourceID,
		Name:        "JM 游客",
		BaseURL:     "https://18comic.vip",
		Icon:        "JM",
		Enabled:     !s.store.IsSourceDisabled(JMSourceID),
		Kind:        "jm",
		Operations:  []string{"popular", "latest", "search", "searchPage", "id", "tag", "ranking", "category", "weekly"},
		DefaultMode: DefaultReadingModeForSource(JMSourceID),
	})
	for _, src := range s.generalList {
		out = append(out, SourceDescriptor{
			ID:          src.Name(),
			Name:        src.Name(),
			BaseURL:     src.BaseURL(),
			Icon:        src.Icon(),
			Enabled:     !s.store.IsSourceDisabled(src.Name()),
			Kind:        "general",
			Operations:  []string{"popular", "latest", "search"},
			DefaultMode: DefaultReadingModeForSource(src.Name()),
		})
	}
	return out
}

func (s *Service) SetSourceEnabled(sourceID string, enabled bool) ([]SourceDescriptor, error) {
	if _, err := s.store.SetSourceEnabled(sourceID, enabled); err != nil {
		return nil, err
	}
	return s.ListSources(), nil
}

func (s *Service) UpdateSettings(next AppSettings) (AppSettings, error) {
	return s.store.replaceSettings(next)
}

func (s *Service) ProbeSource(ctx context.Context, sourceID string) SourceProbeResult {
	ctx, release := s.sourceContext(ctx, sourceID, 8*time.Second)
	defer release()
	if ctx.Err() != nil {
		return SourceProbeResult{SourceID: sourceID, Error: "来源已停用"}
	}
	start := time.Now()
	if sourceID == JMSourceID {
		s.jmMu.RLock()
		jm := s.jmClient
		s.jmMu.RUnlock()
		pCtx, cancel := context.WithTimeout(ctx, 8*time.Second)
		defer cancel()
		_, err := jm.Browse(pCtx, jmgo.Query{Kind: "popular", Page: 1})
		res := SourceProbeResult{
			SourceID:  JMSourceID,
			OK:        err == nil,
			LatencyMs: time.Since(start).Milliseconds(),
		}
		if err != nil {
			res.Error = err.Error()
		}
		return res
	}
	src, ok := s.generalMap[sourceID]
	if !ok {
		return SourceProbeResult{SourceID: sourceID, OK: false, Error: "未知来源"}
	}
	probeURL := strings.TrimRight(src.BaseURL(), "/") + src.ProbePath()
	okProbe, status, ms := s.engine.Probe(ctx, src.Name(), probeURL)
	res := SourceProbeResult{
		SourceID:  sourceID,
		OK:        okProbe,
		Status:    status,
		LatencyMs: ms,
	}
	if !okProbe {
		res.Error = fmt.Sprintf("连通异常 (HTTP %d)", status)
	}
	return res
}

func (s *Service) Discover(ctx context.Context, sourceID, kind string, page int) DiscoverResponse {
	if page < 1 {
		page = 1
	}
	if kind != "latest" {
		kind = "popular"
	}
	if sourceID == "" {
		sourceID = "all"
	}

	resp := DiscoverResponse{
		SourceID: sourceID,
		Kind:     kind,
		Page:     page,
		Items:    []MangaSummary{},
	}

	if sourceID != "all" {
		var release func()
		ctx, release = s.sourceContext(ctx, sourceID, 10*time.Second)
		defer release()
		if ctx.Err() != nil {
			resp.Errors = append(resp.Errors, "来源已停用")
			return resp
		}
	}
	if sourceID == JMSourceID {
		items, err := s.discoverJM(ctx, kind, page)
		if err != nil {
			resp.Errors = append(resp.Errors, "JM: "+err.Error())
		} else {
			resp.Items = items
		}
		return resp
	}

	if sourceID != "all" {
		src, ok := s.generalMap[sourceID]
		if !ok {
			resp.Errors = append(resp.Errors, "未知来源: "+sourceID)
			return resp
		}
		items, err := s.discoverGeneral(ctx, src, kind, page)
		if err != nil {
			resp.Errors = append(resp.Errors, src.Name()+": "+err.Error())
		} else {
			resp.Items = items
		}
		return resp
	}

	// 聚合全部已启用来源，单源失败不影响其他源返回。
	type bucket struct {
		sourceID string
		items    []MangaSummary
		err      error
	}
	var targets []string
	if !s.store.IsSourceDisabled(JMSourceID) {
		targets = append(targets, JMSourceID)
	}
	for _, src := range s.generalList {
		if !s.store.IsSourceDisabled(src.Name()) {
			targets = append(targets, src.Name())
		}
	}

	buckets := make([]bucket, len(targets))
	var wg sync.WaitGroup
	for i, id := range targets {
		wg.Add(1)
		go func(idx int, sid string) {
			defer wg.Done()
			qCtx, cancel := s.sourceContext(ctx, sid, 10*time.Second)
			defer cancel()
			defer func() {
				if qCtx.Err() == context.Canceled {
					buckets[idx] = bucket{}
				}
			}()
			if qCtx.Err() != nil {
				return
			}
			if sid == JMSourceID {
				items, err := s.discoverJM(qCtx, kind, page)
				buckets[idx] = bucket{sourceID: sid, items: items, err: err}
				return
			}
			items, err := s.discoverGeneral(qCtx, s.generalMap[sid], kind, page)
			buckets[idx] = bucket{sourceID: sid, items: items, err: err}
		}(i, id)
	}
	wg.Wait()

	// 交错合并各源结果，保证首页呈现多源多样性。
	maxLen := 0
	for i, b := range buckets {
		if b.sourceID == "" || s.store.IsSourceDisabled(b.sourceID) {
			buckets[i] = bucket{}
			continue
		}
		if b.err != nil {
			resp.Errors = append(resp.Errors, b.sourceID+": "+b.err.Error())
		}
		if len(b.items) > maxLen {
			maxLen = len(b.items)
		}
	}
	for row := 0; row < maxLen; row++ {
		for _, b := range buckets {
			if row < len(b.items) {
				resp.Items = append(resp.Items, b.items[row])
			}
		}
	}
	return resp
}

func (s *Service) discoverJM(ctx context.Context, kind string, page int) ([]MangaSummary, error) {
	s.jmMu.RLock()
	jm := s.jmClient
	s.jmMu.RUnlock()
	cards, err := jm.Browse(ctx, jmgo.Query{Kind: kind, Page: page})
	if err != nil && len(cards) == 0 {
		return nil, err
	}
	return mapJMCards(cards), nil
}

func (s *Service) discoverGeneral(ctx context.Context, src sources.Source, kind string, page int) ([]MangaSummary, error) {
	var cards []sources.MangaCard
	var err error
	if kind == "latest" {
		cards, err = src.GetLatest(ctx, page)
	} else {
		cards, err = src.GetPopular(ctx, page)
	}
	if err != nil && len(cards) == 0 {
		return nil, err
	}
	return mapGeneralCards(src, cards), nil
}

// Search 并发搜索已启用来源并逐源独立报告成功数、耗时与失败原因（满足 A5）。
func (s *Service) Search(ctx context.Context, query, sourceID string, page int) SearchResponse {
	query = strings.TrimSpace(query)
	if page < 1 {
		page = 1
	}
	resp := SearchResponse{
		Query:         query,
		Page:          page,
		Items:         []MangaSummary{},
		SourceResults: []SourceSearchStatus{},
	}
	if query == "" {
		return resp
	}

	var targets []string
	if sourceID != "" && sourceID != "all" {
		targets = []string{sourceID}
	} else {
		if !s.store.IsSourceDisabled(JMSourceID) {
			targets = append(targets, JMSourceID)
		}
		for _, src := range s.generalList {
			if !s.store.IsSourceDisabled(src.Name()) {
				targets = append(targets, src.Name())
			}
		}
	}

	type searchOutcome struct {
		status SourceSearchStatus
		items  []MangaSummary
	}
	outcomes := make([]searchOutcome, len(targets))
	var wg sync.WaitGroup
	for i, sid := range targets {
		wg.Add(1)
		go func(idx int, id string) {
			defer wg.Done()
			start := time.Now()
			qCtx, cancel := s.sourceContext(ctx, id, 10*time.Second)
			defer cancel()
			defer func() {
				if qCtx.Err() == context.Canceled {
					outcomes[idx] = searchOutcome{}
				}
			}()
			if qCtx.Err() != nil {
				return
			}

			if id == JMSourceID {
				s.jmMu.RLock()
				jm := s.jmClient
				s.jmMu.RUnlock()
				var cards []jmgo.Card
				var err error
				if m := jmIDQueryPattern.FindStringSubmatch(query); len(m) == 2 {
					cards, err = jm.Browse(qCtx, jmgo.Query{Kind: "id", Text: m[1], Page: 1})
				} else {
					cards, err = jm.Search(qCtx, query, page)
				}
				items := mapJMCards(cards)
				st := SourceSearchStatus{
					SourceID:  JMSourceID,
					OK:        err == nil || len(items) > 0,
					Count:     len(items),
					LatencyMs: time.Since(start).Milliseconds(),
				}
				if err != nil && len(items) == 0 {
					st.Error = err.Error()
				}
				outcomes[idx] = searchOutcome{status: st, items: items}
				return
			}

			src, ok := s.generalMap[id]
			if !ok {
				outcomes[idx] = searchOutcome{
					status: SourceSearchStatus{SourceID: id, OK: false, Error: "未知来源"},
				}
				return
			}
			cards, err := src.Search(qCtx, query)
			items := mapGeneralCards(src, cards)
			st := SourceSearchStatus{
				SourceID:  src.Name(),
				OK:        err == nil || len(items) > 0,
				Count:     len(items),
				LatencyMs: time.Since(start).Milliseconds(),
			}
			if err != nil && len(items) == 0 {
				st.Error = err.Error()
			}
			outcomes[idx] = searchOutcome{status: st, items: items}
		}(i, sid)
	}
	wg.Wait()

	for _, o := range outcomes {
		if o.status.SourceID == "" || s.store.IsSourceDisabled(o.status.SourceID) {
			continue
		}
		resp.SourceResults = append(resp.SourceResults, o.status)
		resp.Items = append(resp.Items, o.items...)
	}
	return resp
}

// GetDetail 回源时不持有目录锁；发布前复查代次与来源开关，旧请求只能读最新的本机快照。
func (s *Service) GetDetail(ctx context.Context, sourceID, bookID string) (MangaDetail, error) {
	if !validCatalogBook(sourceID, bookID) {
		return MangaDetail{}, errLibraryInvalid
	}
	book := s.catalog.book(BookKey(sourceID, bookID))
	book.Lock()
	if sourceID == LocalSourceID {
		defer book.Unlock()
		local, err := s.loadCatalog(sourceID, bookID, "")
		if err != nil {
			return MangaDetail{}, err
		}
		if len(local.detail.Chapters) == 0 {
			return MangaDetail{}, errLibraryInvalid
		}
		return s.projectCatalog(local, false), nil
	}
	book.request++
	request := book.request
	book.Unlock()

	ctx, release := s.sourceContext(ctx, sourceID, 30*time.Second)
	defer release()
	var detail MangaDetail
	var album jmgo.Album
	var fetchErr error
	switch {
	case ctx.Err() != nil:
		fetchErr = ctx.Err()
	case s.store.IsSourceDisabled(sourceID):
		fetchErr = fmt.Errorf("来源已停用")
	case sourceID == JMSourceID:
		detail, album, fetchErr = s.fetchJMDetail(ctx, bookID)
	case s.generalMap[sourceID] != nil:
		detail, fetchErr = s.fetchGeneralDetail(ctx, s.generalMap[sourceID], bookID)
	default:
		fetchErr = fmt.Errorf("未知来源")
	}

	book.Lock()
	defer book.Unlock()
	if fetchErr == nil && !validDirectory(detail, sourceID, bookID) {
		fetchErr = fmt.Errorf("来源目录不完整，已保留本机目录")
	}
	local, err := s.loadCatalog(sourceID, bookID, "")
	if err == errLegacyDirectory && fetchErr == nil {
		// 只为完整的新目录恢复本地状态。不能让无法校验的旧目录参与匹配或成为回退结果。
		local = s.catalogStateFor(sourceID, bookID, "", MangaDetail{}, false)
	} else if err != nil {
		return MangaDetail{}, err
	}
	if fetchErr == nil {
		local.retainMissing(&detail)
		s.store.settingsMu.RLock()
		if ctx.Err() != nil || request != book.request || s.store.settings.DisabledSources[sourceID] {
			fetchErr = errLibraryConflict
		} else if s.store.SaveBookMeta(detail) != nil {
			fetchErr = errLibraryStorage
		}
		s.store.settingsMu.RUnlock()
		if fetchErr != nil && err == errLegacyDirectory {
			return MangaDetail{}, fetchErr
		}
		if fetchErr == nil {
			local.detail, local.complete = detail, true
			if sourceID == JMSourceID {
				s.jmMu.Lock()
				s.jmAlbums[bookID] = album
				s.jmMu.Unlock()
			}
		}
	}
	result := s.projectCatalog(local, fetchErr == nil)
	if fetchErr != nil {
		if len(result.Chapters) == 0 {
			return MangaDetail{}, fetchErr
		}
		result.Warning = strings.TrimSuffix("目录刷新失败，已加载本机目录；"+result.Warning, "；")
	}
	return result, nil
}

func (s *Service) fetchJMDetail(ctx context.Context, albumID string) (MangaDetail, jmgo.Album, error) {
	s.jmMu.RLock()
	jm := s.jmClient
	s.jmMu.RUnlock()

	album, err := jm.Album(ctx, albumID)
	if err != nil {
		return MangaDetail{}, jmgo.Album{}, err
	}

	chapters := make([]ChapterSummary, 0, len(album.Episodes))
	for i, ep := range album.Episodes {
		title := strings.TrimSpace(ep.Title)
		if title == "" {
			title = fmt.Sprintf("第 %d 话", i+1)
		}
		chapters = append(chapters, ChapterSummary{
			ID:    ep.PhotoID,
			Index: i,
			Title: title,
			Date:  ep.PubDate,
		})
	}
	bindChapters(BookKey(JMSourceID, album.ID), "source:"+album.ID, chapters)
	return MangaDetail{
		SourceID:     JMSourceID,
		BookID:       album.ID,
		BookKey:      BookKey(JMSourceID, album.ID),
		Title:        album.Name,
		CoverURL:     "jm-cover://" + album.ID,
		Description:  album.Description,
		Authors:      slices.Clone(album.Authors),
		Tags:         slices.Clone(album.Tags),
		Originals:    slices.Clone(album.Originals),
		Characters:   slices.Clone(album.Characters),
		Likes:        album.Likes,
		Views:        album.Views,
		PubDate:      album.PubDate,
		UpdateDate:   album.UpdateDate,
		PageCount:    album.PageCount,
		CommentCount: album.CommentCount,
		Categories:   slices.Clone(album.Categories),
		DefaultMode:  DefaultReadingModeForSource(JMSourceID),
		Chapters:     chapters,
	}, album, nil
}

func (s *Service) fetchGeneralDetail(ctx context.Context, src sources.Source, mangaURL string) (MangaDetail, error) {
	info, chapters, err := sources.FetchDetail(ctx, src, mangaURL)
	if err != nil {
		return MangaDetail{}, err
	}
	if (info.Source != "" && info.Source != src.Name()) || (info.URL != "" && info.URL != mangaURL) {
		return MangaDetail{}, fmt.Errorf("来源返回的作品身份不符")
	}
	// sources.FetchDetail 已统一整理为从第 1 话起的正序排列，这里保持正序供详情页按需切正倒序。
	ordered := make([]ChapterSummary, 0, len(chapters))
	for i, ch := range chapters {
		ordered = append(ordered, ChapterSummary{
			ID:    ch.URL,
			Index: i,
			Title: strings.TrimSpace(ch.Title),
			Date:  ch.Date,
		})
	}
	bindChapters(BookKey(src.Name(), mangaURL), "source:"+strings.TrimSpace(info.MangaID), ordered)
	cover := src.NormalizeCover(info.Cover)
	return MangaDetail{
		SourceID:    src.Name(),
		BookID:      mangaURL,
		BookKey:     BookKey(src.Name(), mangaURL),
		Title:       info.Title,
		CoverURL:    cover,
		AltCoverURL: src.AlternateCoverURL(info.Cover),
		Description: info.Description,
		Tags:        splitGenres(info.Genres),
		DefaultMode: DefaultReadingModeForSource(src.Name()),
		Chapters:    ordered,
	}, nil
}

// GetChapterManifest 离线优先获取章节页面清单：已完整下载直接走本地零网络，否则拉取在线清单。
func (s *Service) GetChapterManifest(ctx context.Context, sourceID, bookID, chapterID, chapterTitle string) (ChapterManifest, error) {
	return s.chapterManifest(ctx, sourceID, bookID, ChapterSummary{ID: chapterID, Title: chapterTitle})
}

func (s *Service) chapterManifest(ctx context.Context, sourceID, bookID string, selected ChapterSummary) (ChapterManifest, error) {
	bookKey, chapterID := BookKey(sourceID, bookID), selected.ID
	keyed := selected.EditionKey != "" || selected.ChapterKey != ""
	if !validCatalogBook(sourceID, bookID) || chapterID == "" || (keyed && !validChapterIdentity(bookKey, selected)) {
		return ChapterManifest{}, errLibraryInvalid
	}
	off, exists, err := s.downloader.readOfflineChapter(bookKey, chapterID)
	if err != nil {
		return ChapterManifest{}, err
	}
	copy := off.chapterIdentity()
	// 稳定键完全相符的副本即使已从来源消失也可读。其余请求先核对当前目录，不能把旧键发到复用的网址。
	useCopy := exists && keyed && sameOfflineEdition(selected, copy)
	if !useCopy {
		target, err := s.manifestTarget(sourceID, bookID, selected, copy)
		if err != nil {
			return ChapterManifest{}, err
		}
		selected = target
		useCopy = exists && sameOfflineEdition(selected, copy)
	}
	if useCopy {
		if !offlinePagesPresent(s.downloader.chapterDir(bookKey, chapterID), off.Pages) {
			return ChapterManifest{}, fmt.Errorf("本话离线副本不完整或身份不符，请重新下载")
		}
		pages := make([]PageEntry, len(off.Pages))
		publication := off.publicationKey()
		for i, rec := range off.Pages {
			tok := s.registerImageToken(imageTokenTarget{
				kind:        "offline",
				bookKey:     bookKey,
				chapterID:   chapterID,
				fileName:    rec.FileName,
				publication: publication,
				cacheKey:    pageResourceKey(bookKey, selected, publication, rec.Index, rec.FileName),
			})
			pages[i] = PageEntry{
				ImageID:      rec.ImageID,
				Index:        rec.Index,
				Width:        rec.Width,
				Height:       rec.Height,
				ImageToken:   tok,
				OfflineReady: true,
			}
		}
		return ChapterManifest{
			SourceID:     sourceID,
			BookID:       bookID,
			BookKey:      bookKey,
			ChapterID:    chapterID,
			ChapterTitle: off.ChapterTitle,
			EditionKey:   selected.EditionKey,
			ChapterKey:   selected.ChapterKey,
			Revision:     off.Revision,
			Offline:      true,
			Pages:        pages,
		}, nil
	}
	return s.checkedLiveManifest(ctx, sourceID, bookID, selected)
}

func (s *Service) checkedLiveManifest(ctx context.Context, sourceID, bookID string, selected ChapterSummary) (ChapterManifest, error) {
	if s.store.IsSourceDisabled(sourceID) {
		return ChapterManifest{}, fmt.Errorf("来源已停用，且本话没有可用的离线副本")
	}
	manifest, err := s.liveChapterManifest(ctx, sourceID, bookID, selected)
	if err != nil {
		return ChapterManifest{}, err
	}
	// 网络等待期间若换版或首次出现有键目录，旧结果不能沿用原身份写进度。
	current, err := s.manifestTarget(sourceID, bookID, selected, ChapterSummary{})
	if err != nil {
		return ChapterManifest{}, err
	}
	if current.ChapterKey != selected.ChapterKey || current.EditionKey != selected.EditionKey {
		return ChapterManifest{}, errLibraryConflict
	}
	return manifest, nil
}

// 同一个资源键贯穿句柄、内存、磁盘和并发合并。旧请求无双键时仍隔离明示的译本。
func pageResourceKey(book string, ch ChapterSummary, revision string, index int, resource string) string {
	edition := ch.EditionKey
	if edition == "" {
		edition = "legacy:" + editionLabel(ch.ID, ch.Title)
	}
	data, _ := json.Marshal([]any{book, edition, ch.ChapterKey, ch.ID, revision, index, resource})
	return "page::" + StableHash(string(data))
}

// FetchLiveChapterManifest 兼容没有目录双键的旧调用。
func (s *Service) FetchLiveChapterManifest(ctx context.Context, sourceID, bookID, chapterID, chapterTitle string) (ChapterManifest, error) {
	if !validCatalogBook(sourceID, bookID) || chapterID == "" {
		return ChapterManifest{}, errLibraryInvalid
	}
	selected, err := s.manifestTarget(sourceID, bookID, ChapterSummary{ID: chapterID, Title: chapterTitle}, ChapterSummary{})
	if err != nil {
		return ChapterManifest{}, err
	}
	return s.checkedLiveManifest(ctx, sourceID, bookID, selected)
}

func (s *Service) liveChapterManifest(ctx context.Context, sourceID, bookID string, selected ChapterSummary) (ChapterManifest, error) {
	if sourceID == LocalSourceID {
		return ChapterManifest{}, errLibraryStorage
	}
	chapterID, chapterTitle := selected.ID, selected.Title
	ctx, release := s.sourceContext(ctx, sourceID, 30*time.Second)
	defer release()
	if err := ctx.Err(); err != nil {
		return ChapterManifest{}, err
	}
	bookKey := BookKey(sourceID, bookID)
	if sourceID == JMSourceID {
		s.jmMu.RLock()
		jm := s.jmClient
		album, hasAlbum := s.jmAlbums[bookID]
		s.jmMu.RUnlock()
		if !hasAlbum {
			var err error
			album, err = jm.Album(ctx, bookID)
			if err != nil {
				return ChapterManifest{}, err
			}
			if err := ctx.Err(); err != nil {
				return ChapterManifest{}, err
			}
			s.jmMu.Lock()
			s.jmAlbums[album.ID] = album
			s.jmMu.Unlock()
		}
		jmPages, err := jm.Pages(ctx, album, chapterID)
		if err != nil {
			return ChapterManifest{}, err
		}
		if err := ctx.Err(); err != nil {
			return ChapterManifest{}, err
		}
		pages := make([]PageEntry, len(jmPages))
		rev := ""
		for i := range jmPages {
			p := jmPages[i]
			if rev == "" {
				rev = p.Version()
			}
			tok := s.registerImageToken(imageTokenTarget{
				kind:     "jm",
				sourceID: sourceID,
				jmPage:   &p,
				cacheKey: pageResourceKey(bookKey, selected, p.Version(), p.Index(), "jm"),
			})
			pages[i] = PageEntry{
				ImageID:    fmt.Sprintf("p%03d", p.Index()),
				Index:      i,
				ImageToken: tok,
			}
		}
		return ChapterManifest{
			SourceID:     JMSourceID,
			BookID:       bookID,
			BookKey:      bookKey,
			ChapterID:    chapterID,
			ChapterTitle: chapterTitle,
			EditionKey:   selected.EditionKey,
			ChapterKey:   selected.ChapterKey,
			Revision:     rev,
			Offline:      false,
			Pages:        pages,
		}, nil
	}

	src, ok := s.generalMap[sourceID]
	if !ok {
		return ChapterManifest{}, fmt.Errorf("未知来源: %s", sourceID)
	}
	imgURLs, err := src.GetChapterImages(ctx, chapterID)
	if err != nil {
		return ChapterManifest{}, err
	}
	if err := ctx.Err(); err != nil {
		return ChapterManifest{}, err
	}
	hasher := sha256.New()
	for _, raw := range imgURLs {
		hasher.Write([]byte(raw))
		hasher.Write([]byte{'\n'})
	}
	rev := hex.EncodeToString(hasher.Sum(nil)[:12])
	pages := make([]PageEntry, len(imgURLs))
	referer := strings.TrimRight(src.BaseURL(), "/") + "/"
	for i, raw := range imgURLs {
		tok := s.registerImageToken(imageTokenTarget{
			kind:      "remote",
			sourceID:  sourceID,
			remoteURL: raw,
			referer:   referer,
			cacheKey:  pageResourceKey(bookKey, selected, rev, i, raw),
		})
		pages[i] = PageEntry{
			ImageID:    fmt.Sprintf("p%03d", i+1),
			Index:      i,
			ImageToken: tok,
		}
	}
	return ChapterManifest{
		SourceID:     sourceID,
		BookID:       bookID,
		BookKey:      bookKey,
		ChapterID:    chapterID,
		ChapterTitle: chapterTitle,
		EditionKey:   selected.EditionKey,
		ChapterKey:   selected.ChapterKey,
		Revision:     rev,
		Offline:      false,
		Pages:        pages,
	}, nil
}

func (s *Service) FetchImageByToken(ctx context.Context, token string) ([]byte, string, error) {
	if err := ctx.Err(); err != nil {
		return nil, "", err
	}
	s.tokenMu.RLock()
	target, ok := s.imageTokens[token]
	s.tokenMu.RUnlock()
	if !ok {
		return nil, "", fmt.Errorf("图片令牌已过期或无效")
	}

	if target.kind == "offline" {
		data, err := s.downloader.readPublishedImage(target)
		if err != nil {
			return nil, "", err
		}
		return data, http.DetectContentType(data), nil
	}

	priority, _ := ctx.Value(imagePriorityKey{}).(imagePriority)
	return s.scheduledImage(ctx, target.sourceID, target.cacheKey, priority, func(shared context.Context) ([]byte, string, error) {
		if target.kind == "jm" && target.jmPage != nil {
			s.jmMu.RLock()
			jm := s.jmClient
			s.jmMu.RUnlock()
			data, err := jm.ReadImage(shared, *target.jmPage)
			return data, "", err
		}
		return s.engine.DownloadBytes(shared, target.remoteURL, target.referer)
	})
}

func (s *Service) FetchCover(ctx context.Context, sourceID, bookID, coverURL, altCoverURL string) ([]byte, string, error) {
	if data, ct, ok, isCustom := s.store.ReadCustomCoverBytes(sourceID, bookID, coverURL); ok {
		return data, ct, nil
	} else if isCustom {
		return nil, "", fmt.Errorf("custom cover not found")
	}
	if sourceID == LocalSourceID {
		return s.localComicCover(bookID)
	}
	cacheKey := coverCacheKey(sourceID, bookID, coverURL)
	if strings.HasPrefix(coverURL, "jm-cover://") {
		sourceID = JMSourceID
	}
	return s.scheduledImage(ctx, sourceID, cacheKey, imageCover, func(shared context.Context) ([]byte, string, error) {
		if sourceID == JMSourceID {
			id := strings.TrimPrefix(coverURL, "jm-cover://")
			if id == "" {
				id = bookID
			}
			s.jmMu.RLock()
			jm := s.jmClient
			s.jmMu.RUnlock()
			data, err := jm.Cover(shared, id)
			return data, "", err
		}
		referer := ""
		if src, ok := s.generalMap[sourceID]; ok {
			referer = src.BaseURL() + "/"
		}
		data, ct, err := s.engine.DownloadBytes(shared, coverURL, referer)
		if err != nil && shared.Err() == nil && altCoverURL != "" && altCoverURL != coverURL {
			return s.engine.DownloadBytes(shared, altCoverURL, referer)
		}
		return data, ct, err
	})
}

func (s *Service) ListShelfWithStats() []ShelfEntry {
	items := s.store.ListShelf()
	if len(items) == 0 {
		return items
	}
	counts := s.downloader.DownloadCounts()
	for i := range items {
		items[i].DownloadedChapters = counts[items[i].BookKey]
	}
	return items
}

func (s *Service) registerImageToken(target imageTokenTarget) string {
	tok := StableHash(target.kind + "\x00" + target.cacheKey)

	s.tokenMu.Lock()
	if _, exists := s.imageTokens[tok]; !exists {
		s.tokenOrder = append(s.tokenOrder, tok)
		if len(s.tokenOrder) > maxImageTokens {
			evict := s.tokenOrder[0]
			s.tokenOrder = s.tokenOrder[1:]
			delete(s.imageTokens, evict)
		}
	}
	s.imageTokens[tok] = target
	s.tokenMu.Unlock()
	return tok
}

func (s *Service) readMemCache(key string) (memCachedImage, bool) {
	s.memCacheMu.Lock()
	defer s.memCacheMu.Unlock()
	v, ok := s.memCache[key]
	if ok {
		s.touchMemCache(key)
	}
	return v, ok
}

// 最多 64 项，直接维护从最旧到最新的键序，避免另建一份图像引用。
func (s *Service) touchMemCache(key string) {
	if i := slices.Index(s.memCacheKeys, key); i >= 0 {
		s.memCacheKeys = slices.Delete(s.memCacheKeys, i, i+1)
	}
	s.memCacheKeys = append(s.memCacheKeys, key)
}

func (s *Service) writeMemCache(key string, data []byte, ct string) {
	// 按底层数组而非有效载荷计费，单张大图可显示、落盘，但不挤掉整屏热图。
	if len(data) == 0 || cap(data) > maxMemCacheBytes/4 {
		return
	}
	s.memCacheMu.Lock()
	defer s.memCacheMu.Unlock()
	if s.memCache == nil {
		return // 核心已关闭
	}
	s.touchMemCache(key)
	s.memCacheBytes += cap(data) - cap(s.memCache[key].data)
	s.memCache[key] = memCachedImage{data: data, contentType: ct}
	for s.memCacheBytes > maxMemCacheBytes || len(s.memCacheKeys) > maxMemCacheItem {
		evict := s.memCacheKeys[0]
		s.memCacheKeys = slices.Delete(s.memCacheKeys, 0, 1)
		s.memCacheBytes -= cap(s.memCache[evict].data)
		delete(s.memCache, evict)
	}
}

func mapJMCards(cards []jmgo.Card) []MangaSummary {
	out := make([]MangaSummary, 0, len(cards))
	for _, c := range cards {
		var authors []string
		if strings.TrimSpace(c.Author) != "" {
			authors = []string{strings.TrimSpace(c.Author)}
		}
		out = append(out, MangaSummary{
			SourceID:    JMSourceID,
			BookID:      c.ID,
			BookKey:     BookKey(JMSourceID, c.ID),
			Title:       c.Name,
			CoverURL:    "jm-cover://" + c.ID,
			Authors:     authors,
			Tags:        c.Tags,
			DefaultMode: DefaultReadingModeForSource(JMSourceID),
		})
	}
	return out
}

func mapGeneralCards(src sources.Source, cards []sources.MangaCard) []MangaSummary {
	out := make([]MangaSummary, 0, len(cards))
	for _, c := range cards {
		out = append(out, MangaSummary{
			SourceID:    src.Name(),
			BookID:      c.URL,
			BookKey:     BookKey(src.Name(), c.URL),
			Title:       c.Title,
			CoverURL:    src.NormalizeCover(c.Cover),
			AltCoverURL: src.AlternateCoverURL(c.Cover),
			Tags:        splitGenres(c.Genres),
			DefaultMode: DefaultReadingModeForSource(src.Name()),
		})
	}
	return out
}

func splitGenres(raw string) []string {
	if strings.TrimSpace(raw) == "" {
		return nil
	}
	parts := strings.Split(raw, ",")
	out := make([]string, 0, len(parts))
	for _, p := range parts {
		p = strings.TrimSpace(p)
		if p != "" {
			out = append(out, p)
		}
	}
	return out
}
