package mobilecore

import (
	"context"
	"encoding/json"
	"errors"
	"math"
	"net"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"

	"jmgo.invalid/jmgo"
	"jovecomic/internal/sources"
)

// 同一来源可以同时有多个页面或查询在等待，不能用客户端的 requestId 覆盖旧请求。
type browseRequests struct {
	mu     sync.Mutex
	active map[*browseCall]struct{}
}

type browseCall struct {
	sourceID string
	cancel   context.CancelFunc
}

// 共享图片请求独立于单个视口的生命周期，但和检索、目录一样必须响应来源停用。
func (s *Service) sourceContext(parent context.Context, sourceID string, timeout time.Duration) (context.Context, func()) {
	b := &s.browse
	ctx, cancel := context.WithTimeout(parent, timeout)
	call := &browseCall{sourceID, cancel}
	b.mu.Lock()
	if b.active == nil {
		b.active = make(map[*browseCall]struct{})
	}
	b.active[call] = struct{}{}
	b.mu.Unlock()
	// 登记后再读开关；不能持有请求锁等待设置锁。
	if s.store.IsSourceDisabled(sourceID) {
		cancel()
	}
	return ctx, func() {
		b.mu.Lock()
		delete(b.active, call)
		b.mu.Unlock()
		cancel()
	}
}

func (b *browseRequests) cancelSource(sourceID string) {
	b.mu.Lock()
	defer b.mu.Unlock()
	for call := range b.active {
		if call.sourceID == sourceID {
			call.cancel()
		}
	}
}

type browseQuery struct {
	requestID string
	sourceIDs []string
	kind      string
	text      string
	period    string
	page      int
}

func parseBrowseQuery(raw string) (browseQuery, bool) {
	v, err := url.ParseQuery(raw)
	q := browseQuery{requestID: v.Get("requestId"), kind: v.Get("kind"), page: 1}
	if err != nil || strings.TrimSpace(q.requestID) == "" || len(q.requestID) > 128 {
		return q, false
	}
	for _, values := range v {
		if len(values) != 1 {
			return q, false
		}
	}
	if v.Has("period") {
		q.period = v.Get("period")
		switch q.period {
		case "", "day", "week", "month", "all":
		default:
			return q, false
		}
	}
	switch q.kind {
	case "popular", "latest", "ranking", "weekly":
		if strings.TrimSpace(v.Get("query")) != "" {
			return q, false
		}
	case "category":
		q.text = strings.TrimSpace(v.Get("query"))
	case "search", "tag", "id":
		q.text = strings.TrimSpace(v.Get("query"))
		if q.text == "" {
			return q, false
		}
		// 仅显式编号直查剥去 JM 前缀。纯数字关键词仍交给搜索页。
		if q.kind == "id" {
			if m := jmIDQueryPattern.FindStringSubmatch(q.text); m != nil {
				q.text = m[1]
			}
		}
	default:
		return q, false
	}
	seen := make(map[string]bool)
	for id := range strings.SplitSeq(v.Get("sourceIds"), ",") {
		id = strings.TrimSpace(id)
		if id == "" || len(id) > 128 {
			return q, false
		}
		if !seen[id] {
			seen[id] = true
			q.sourceIDs = append(q.sourceIDs, id)
			if len(q.sourceIDs) > 64 { // 限制单次请求扇出，不接受无限个未知来源。
				return q, false
			}
		}
	}
	if v.Has("cursor") {
		cursor := v.Get("cursor")
		q.page, err = strconv.Atoi(cursor)
		if err != nil || len(q.sourceIDs) != 1 || q.page < 2 || strconv.Itoa(q.page) != cursor {
			return q, false
		}
	}
	return q, true
}

type browseResult struct {
	SourceID   string         `json:"sourceId"`
	Status     string         `json:"status"`
	Items      []MangaSummary `json:"items"`
	LatencyMs  int64          `json:"latencyMs"`
	Error      string         `json:"error,omitempty"`
	NextCursor string         `json:"nextCursor,omitempty"`
}

func (s *Server) handleBrowseStream(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeJSONError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	q, ok := parseBrowseQuery(r.URL.RawQuery)
	if !ok {
		writeJSONError(w, http.StatusBadRequest, "浏览参数无效")
		return
	}
	ctx, cancel := context.WithCancel(r.Context())
	defer cancel()
	w.Header().Set("Content-Type", "application/x-ndjson")
	w.Header().Set("Cache-Control", "private, no-store")
	enc := json.NewEncoder(w)
	controller := http.NewResponseController(w)
	send := func(kind string, result *browseResult) bool {
		event := struct {
			Type      string `json:"type"`
			RequestID string `json:"requestId"`
			*browseResult
		}{kind, q.requestID, result}
		return ctx.Err() == nil && enc.Encode(event) == nil && controller.Flush() == nil
	}
	if !send("started", nil) {
		return
	}
	// 每源只送一次，断流后迟到的结果也不会阻塞写入。只有当前协程操作 ResponseWriter。
	results := make(chan browseResult, len(q.sourceIDs))
	for _, id := range q.sourceIDs {
		s.svc.startBrowse(ctx, id, q, results)
	}
	for range q.sourceIDs {
		select {
		case <-ctx.Done():
			return
		case result := <-results:
			if s.svc.store.IsSourceDisabled(result.SourceID) {
				result.Status, result.Items, result.Error, result.NextCursor = "error", []MangaSummary{}, "来源已停用", ""
			}
			if !send("sourceResult", &result) {
				return
			}
		}
	}
	send("done", nil)
}

func browseFailure(message string) browseResult {
	return browseResult{Status: "error", Items: []MangaSummary{}, Error: message}
}

func (s *Service) startBrowse(parent context.Context, id string, q browseQuery, results chan<- browseResult) {
	start := time.Now()
	ctx, release := s.sourceContext(parent, id, 10*time.Second)
	publish := func(result browseResult) {
		switch ctx.Err() {
		case context.DeadlineExceeded:
			result = browseFailure("来源请求超时")
		case context.Canceled:
			result = browseFailure("来源已停用")
		}
		result.SourceID = id
		result.LatencyMs = time.Since(start).Milliseconds()
		release()
		results <- result
	}
	// 取消或超时不等适配器退出。只有成功撤销回调的正常返回才能占用该来源的结果名额。
	stop := context.AfterFunc(ctx, func() { publish(browseResult{}) })
	go func() {
		var result browseResult
		defer func() {
			// 来源在独立协程中解析，异常不能使整个内嵌核心退出或泄露原始请求。
			if recover() != nil {
				result = browseFailure("来源请求失败")
			}
			if stop() {
				publish(result)
			}
		}()
		result = s.browseSource(ctx, id, q)
	}()
}

func (s *Service) browseSource(ctx context.Context, id string, q browseQuery) browseResult {
	// 先登记后查开关，防止停用恰好落在检查与登记之间。
	if s.store.IsSourceDisabled(id) || ctx.Err() != nil {
		return browseFailure("来源已停用")
	}
	paged := q.kind == "popular" || q.kind == "latest" ||
		(id == JMSourceID && (q.kind == "search" || q.kind == "tag" || q.kind == "ranking" || q.kind == "category"))
	if !paged && q.page > 1 {
		return browseFailure("此来源不支持该操作翻页")
	}
	var items []MangaSummary
	var err error
	if id == JMSourceID {
		s.jmMu.RLock()
		jm := s.jmClient
		s.jmMu.RUnlock()
		cards, fetchErr := jm.Browse(ctx, jmgo.Query{Kind: q.kind, Text: q.text, Period: q.period, Page: q.page})
		items, err = mapJMCards(cards), fetchErr
	} else {
		src := s.generalMap[id]
		if src == nil {
			return browseFailure("未知来源")
		}
		var cards []sources.MangaCard
		switch q.kind {
		case "search":
			cards, err = src.Search(ctx, q.text)
		case "popular":
			cards, err = src.GetPopular(ctx, q.page)
		case "latest":
			cards, err = src.GetLatest(ctx, q.page)
		default:
			return browseFailure("此来源不支持该操作")
		}
		items = mapGeneralCards(src, cards)
	}

	// 只按来源作品身份去重。同名不同链接不能合并，残缺卡片也不能当作正常空页。
	valid := items[:0]
	seen := make(map[string]bool, len(items))
	for _, item := range items {
		if item.SourceID != id || !validCatalogBook(id, item.BookID) || strings.TrimSpace(item.Title) == "" {
			err = sources.ErrPartialListing
			continue
		}
		if !seen[item.BookKey] {
			valid = append(valid, item)
			seen[item.BookKey] = true
		}
	}
	// 上游错误可能带查询词或完整地址，不透传错误原文。
	result := browseResult{Status: "ok", Items: valid}
	switch {
	case err != nil && len(valid) > 0:
		result.Status, result.Error = "partial", "来源仅返回部分结果"
	case err != nil:
		var netErr net.Error
		if errors.Is(err, context.DeadlineExceeded) || (errors.As(err, &netErr) && netErr.Timeout()) {
			return browseFailure("来源请求超时")
		}
		return browseFailure("来源请求失败")
	case len(valid) == 0:
		result.Status = "empty"
	case paged && q.page < math.MaxInt:
		result.NextCursor = strconv.Itoa(q.page + 1)
	}
	return result
}
