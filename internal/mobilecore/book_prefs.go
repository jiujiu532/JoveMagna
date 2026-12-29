package mobilecore

import (
	"bytes"
	"cmp"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"
)

const (
	bookPrefsSchemaVersion  = 1
	customCoverSchemePrefix = "jove-custom-cover://"
	maxCustomCoverBytes     = 16 << 20 // 16 MiB
)

type bookPrefsFile struct {
	SchemaVersion int                        `json:"schemaVersion"`
	Items         map[string]BookReaderPrefs `json:"items"`
}

func isValidStableHash(h string) bool {
	if len(h) != 24 {
		return false
	}
	for i := 0; i < len(h); i++ {
		c := h[i]
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) {
			return false
		}
	}
	return true
}

func isCustomCoverURL(raw string) bool {
	return strings.HasPrefix(strings.TrimSpace(raw), customCoverSchemePrefix)
}

func parseCustomCoverHash(raw string) (string, bool) {
	if !strings.HasPrefix(raw, customCoverSchemePrefix) || strings.ContainsAny(raw, "\x00\r\n ") {
		return "", false
	}
	rest := strings.TrimPrefix(raw, customCoverSchemePrefix)
	hash, _, _ := strings.Cut(rest, "?")
	if !isValidStableHash(hash) {
		return "", false
	}
	return hash, true
}

func parseCustomCoverVersionMs(raw string) int64 {
	if !strings.HasPrefix(raw, customCoverSchemePrefix) {
		return 0
	}
	_, query, hasQuery := strings.Cut(strings.TrimPrefix(raw, customCoverSchemePrefix), "?")
	if !hasQuery {
		return 0
	}
	for _, part := range strings.Split(query, "&") {
		if v, ok := strings.CutPrefix(part, "v="); ok {
			if ms, err := strconv.ParseInt(v, 10, 64); err == nil && ms > 0 {
				return ms
			}
		}
	}
	return 0
}

func validCustomCoverURLForBook(bookKey, raw string) bool {
	if raw == "" {
		return true
	}
	hash, ok := parseCustomCoverHash(raw)
	return ok && hash == StableHash(bookKey)
}

func (p BookReaderPrefs) clone() BookReaderPrefs {
	if p.SingleCover != nil {
		v := *p.SingleCover
		p.SingleCover = &v
	}
	if p.WebtoonPadding != nil {
		v := *p.WebtoonPadding
		p.WebtoonPadding = &v
	}
	if p.WebtoonGap != nil {
		v := *p.WebtoonGap
		p.WebtoonGap = &v
	}
	if p.StopAtChapterEnd != nil {
		v := *p.StopAtChapterEnd
		p.StopAtChapterEnd = &v
	}
	return p
}

func (p BookReaderPrefs) isEmpty() bool {
	return p.CropLeft == 0 && p.CropRight == 0 && !p.AlternateCrop && !p.ReverseSplit && !p.DualPage &&
		(p.WidePage == "" || p.WidePage == "whole") && (p.SingleCover == nil || *p.SingleCover) &&
		p.ReadingMode == "" &&
		p.PagedDirection == "" &&
		p.WebtoonPadding == nil &&
		p.WebtoonGap == nil &&
		p.StopAtChapterEnd == nil &&
		p.ReaderBg == "" &&
		p.TapZoneMode == "" &&
		p.DetectedMode == "" &&
		p.CustomCoverURL == ""
}

func bookReaderPrefsEqual(a, b BookReaderPrefs) bool {
	if a.CropLeft != b.CropLeft || a.CropRight != b.CropRight || a.AlternateCrop != b.AlternateCrop ||
		a.WidePage != b.WidePage || a.ReverseSplit != b.ReverseSplit || a.DualPage != b.DualPage ||
		(a.SingleCover == nil) != (b.SingleCover == nil) || (a.SingleCover != nil && *a.SingleCover != *b.SingleCover) ||
		a.BookKey != b.BookKey ||
		a.ReadingMode != b.ReadingMode ||
		a.PagedDirection != b.PagedDirection ||
		a.ReaderBg != b.ReaderBg ||
		a.TapZoneMode != b.TapZoneMode ||
		a.DetectedMode != b.DetectedMode ||
		a.CustomCoverURL != b.CustomCoverURL ||
		a.UpdatedAtMs != b.UpdatedAtMs {
		return false
	}
	if (a.WebtoonPadding == nil) != (b.WebtoonPadding == nil) ||
		(a.WebtoonPadding != nil && *a.WebtoonPadding != *b.WebtoonPadding) {
		return false
	}
	if (a.WebtoonGap == nil) != (b.WebtoonGap == nil) ||
		(a.WebtoonGap != nil && *a.WebtoonGap != *b.WebtoonGap) {
		return false
	}
	if (a.StopAtChapterEnd == nil) != (b.StopAtChapterEnd == nil) ||
		(a.StopAtChapterEnd != nil && *a.StopAtChapterEnd != *b.StopAtChapterEnd) {
		return false
	}
	return true
}

func cloneBookPrefsMap(src map[string]BookReaderPrefs) map[string]BookReaderPrefs {
	out := make(map[string]BookReaderPrefs, len(src))
	for k, v := range src {
		out[k] = v.clone()
	}
	return out
}

func validBookReaderPrefs(bookKey string, p BookReaderPrefs) bool {
	if (p.BookKey != "" && p.BookKey != bookKey) || p.UpdatedAtMs < 0 {
		return false
	}
	if p.CropLeft < 0 || p.CropLeft > 45 || p.CropRight < 0 || p.CropRight > 45 ||
		!slices.Contains([]string{"", "whole", "rotate", "split"}, p.WidePage) ||
		!slices.Contains([]string{"", "paged", "webtoon"}, p.ReadingMode) ||
		!slices.Contains([]string{"", "rtl", "ltr"}, p.PagedDirection) ||
		(p.WebtoonPadding != nil && (*p.WebtoonPadding < 0 || *p.WebtoonPadding > 20)) ||
		!slices.Contains([]string{"", "auto", "black", "gray", "paper", "white"}, p.ReaderBg) ||
		!slices.Contains([]string{"", "edge", "l_shaped", "disabled"}, p.TapZoneMode) ||
		!slices.Contains([]string{"", "paged", "webtoon"}, p.DetectedMode) ||
		!validCustomCoverURLForBook(bookKey, p.CustomCoverURL) {
		return false
	}
	return true
}

func (s *LocalStore) bookPrefsPath() string {
	return filepath.Join(s.root, "book-prefs.json")
}

func (s *LocalStore) customCoverPathByHash(bookHash string) string {
	return filepath.Join(s.root, "covers", bookHash+".img")
}

func (s *LocalStore) customCoverPath(bookKey string) string {
	return s.customCoverPathByHash(StableHash(bookKey))
}

func (s *LocalStore) hasCustomCoverFile(bookKey string) bool {
	info, err := os.Stat(s.customCoverPath(bookKey))
	return err == nil && info.Mode().IsRegular() && info.Size() > 0
}

func (s *LocalStore) activeCustomCoverURLLocked(bookKey string) string {
	p, ok := s.bookPrefs[bookKey]
	if !ok || p.CustomCoverURL == "" || !s.hasCustomCoverFile(bookKey) {
		return ""
	}
	return p.CustomCoverURL
}

func decodeBookPrefsFile(raw []byte) (map[string]BookReaderPrefs, error) {
	fields, err := settingsObject(raw)
	if err != nil || fields["schemaVersion"] == nil {
		return nil, errLibraryStorage
	}
	var file bookPrefsFile
	if err := json.Unmarshal(raw, &file); err != nil || file.SchemaVersion != bookPrefsSchemaVersion {
		return nil, errLibraryStorage
	}
	out := make(map[string]BookReaderPrefs, len(file.Items))
	for key, p := range file.Items {
		if _, _, ok := splitValidBookKey(key); !ok || !validBookReaderPrefs(key, p) {
			return nil, errLibraryStorage
		}
		p.BookKey = key
		if !p.isEmpty() {
			out[key] = p.clone()
		}
	}
	return out, nil
}

func (s *LocalStore) loadBookPrefsLocked() {
	raw, err := os.ReadFile(s.bookPrefsPath())
	if errors.Is(err, os.ErrNotExist) {
		s.bookPrefs = map[string]BookReaderPrefs{}
		return
	}
	if err != nil {
		s.bookPrefsReadOnly = true
		s.bookPrefs = map[string]BookReaderPrefs{}
		return
	}
	items, decErr := decodeBookPrefsFile(raw)
	if decErr != nil {
		s.bookPrefsReadOnly = true
		s.bookPrefs = map[string]BookReaderPrefs{}
		return
	}
	s.bookPrefs = items
}

func (s *LocalStore) persistBookPrefsLocked(next map[string]BookReaderPrefs) error {
	if s.bookPrefsReadOnly {
		return errLibraryStorage
	}
	if next == nil {
		next = map[string]BookReaderPrefs{}
	}
	return writeJSONAtomic(s.bookPrefsPath(), bookPrefsFile{
		SchemaVersion: bookPrefsSchemaVersion,
		Items:         next,
	})
}

// ResolveBookPrefsAndCover 返回本书当前的阅读偏好副本与有效自定义封面 URL；
// 若自定义封面文件在磁盘不存在，自动屏蔽悬空 URL 以回退原站封面。
func (s *LocalStore) ResolveBookPrefsAndCover(bookKey string) (*BookReaderPrefs, string) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	p, ok := s.bookPrefs[bookKey]
	if !ok {
		return nil, ""
	}
	cp := p.clone()
	coverURL := ""
	if cp.CustomCoverURL != "" {
		if s.hasCustomCoverFile(bookKey) {
			coverURL = cp.CustomCoverURL
		} else {
			cp.CustomCoverURL = ""
		}
	}
	if cp.isEmpty() {
		return nil, ""
	}
	return &cp, coverURL
}

func (s *LocalStore) GetBookPrefs(sourceID, bookID string) (*BookReaderPrefs, error) {
	if !validCatalogBook(sourceID, bookID) {
		return nil, errLibraryInvalid
	}
	prefs, _ := s.ResolveBookPrefsAndCover(BookKey(sourceID, bookID))
	return prefs, nil
}

func (s *LocalStore) UpdateBookPrefs(sourceID, bookID string, reset, clearCustomCover bool, incoming *BookReaderPrefs) (*BookReaderPrefs, error) {
	if !validCatalogBook(sourceID, bookID) {
		return nil, errLibraryInvalid
	}
	if !reset && !clearCustomCover && incoming == nil {
		return nil, errLibraryInvalid
	}
	bookKey := BookKey(sourceID, bookID)
	if incoming != nil && !validBookReaderPrefs(bookKey, *incoming) {
		return nil, errLibraryInvalid
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	if s.bookPrefsReadOnly {
		return nil, errLibraryStorage
	}

	existing := s.bookPrefs[bookKey]
	var candidate BookReaderPrefs
	if !reset {
		if incoming != nil {
			candidate = incoming.clone()
		} else {
			candidate = existing.clone()
		}
	}
	candidate.BookKey = bookKey
	if clearCustomCover {
		candidate.CustomCoverURL = ""
	} else if existing.CustomCoverURL != "" && s.hasCustomCoverFile(bookKey) {
		candidate.CustomCoverURL = existing.CustomCoverURL
	} else {
		candidate.CustomCoverURL = ""
	}

	next := cloneBookPrefsMap(s.bookPrefs)
	coverChanged := existing.CustomCoverURL != candidate.CustomCoverURL
	var result *BookReaderPrefs
	if candidate.isEmpty() {
		delete(next, bookKey)
	} else {
		candidate.UpdatedAtMs = time.Now().UnixMilli()
		next[bookKey] = candidate
		cp := candidate.clone()
		result = &cp
	}

	if err := s.persistBookPrefsLocked(next); err != nil {
		return nil, errLibraryStorage
	}
	if clearCustomCover {
		if rmErr := os.Remove(s.customCoverPath(bookKey)); rmErr != nil && !errors.Is(rmErr, os.ErrNotExist) {
			return nil, errLibraryStorage
		}
	}
	s.bookPrefs = next
	if coverChanged || clearCustomCover {
		s.shelfView = nil
	}
	return result, nil
}

func (s *LocalStore) SaveCustomCover(sourceID, bookID string, raw []byte) (*BookReaderPrefs, error) {
	if !validCatalogBook(sourceID, bookID) || len(raw) == 0 || len(raw) > maxCustomCoverBytes {
		return nil, errLibraryInvalid
	}
	if _, _, _, err := inspectImage(raw); err != nil {
		return nil, errLibraryInvalid
	}
	bookKey := BookKey(sourceID, bookID)
	bookHash := StableHash(bookKey)

	s.mu.Lock()
	defer s.mu.Unlock()
	if s.bookPrefsReadOnly {
		return nil, errLibraryStorage
	}
	coverPath := s.customCoverPathByHash(bookHash)
	if err := writeBytesAtomic(coverPath, raw); err != nil {
		return nil, errLibraryStorage
	}

	existing := s.bookPrefs[bookKey].clone()
	nowMs := time.Now().UnixMilli()
	verMs := max(nowMs, parseCustomCoverVersionMs(existing.CustomCoverURL)+1)
	existing.BookKey = bookKey
	existing.CustomCoverURL = fmt.Sprintf("%s%s?v=%d", customCoverSchemePrefix, bookHash, verMs)
	existing.UpdatedAtMs = verMs

	next := cloneBookPrefsMap(s.bookPrefs)
	next[bookKey] = existing
	if err := s.persistBookPrefsLocked(next); err != nil {
		return nil, errLibraryStorage
	}
	s.bookPrefs = next
	s.shelfView = nil
	ret := existing.clone()
	return &ret, nil
}

func (s *LocalStore) DeleteCustomCover(sourceID, bookID string) (*BookReaderPrefs, error) {
	if !validCatalogBook(sourceID, bookID) {
		return nil, errLibraryInvalid
	}
	bookKey := BookKey(sourceID, bookID)

	s.mu.Lock()
	defer s.mu.Unlock()
	if s.bookPrefsReadOnly {
		return nil, errLibraryStorage
	}

	next := cloneBookPrefsMap(s.bookPrefs)
	var result *BookReaderPrefs
	if existing, ok := s.bookPrefs[bookKey]; ok {
		updated := existing.clone()
		updated.CustomCoverURL = ""
		if updated.isEmpty() {
			delete(next, bookKey)
		} else {
			updated.UpdatedAtMs = time.Now().UnixMilli()
			next[bookKey] = updated
			cp := updated.clone()
			result = &cp
		}
		if err := s.persistBookPrefsLocked(next); err != nil {
			return nil, errLibraryStorage
		}
	}
	if rmErr := os.Remove(s.customCoverPath(bookKey)); rmErr != nil && !errors.Is(rmErr, os.ErrNotExist) {
		return nil, errLibraryStorage
	}
	s.bookPrefs = next
	s.shelfView = nil
	return result, nil
}

// ReadCustomCoverBytes 检查请求是否为自定义封面（jove-custom-cover:// 或命中该书当前自定义封面 URL），
// 命中时直接从本机 covers/<bookHash>.img 读取字节，全程零上游网络调用。
// isCustom 为 true 表示请求明确指向自定义封面协议，未命中时调用方应返回 404 而非回退联网。
func (s *LocalStore) ReadCustomCoverBytes(sourceID, bookID, coverURL string) (data []byte, contentType string, ok bool, isCustom bool) {
	if isCustomCoverURL(coverURL) {
		hash, validHash := parseCustomCoverHash(coverURL)
		if !validHash {
			return nil, "", false, true
		}
		if sourceID != "" || bookID != "" {
			if !validCatalogBook(sourceID, bookID) || StableHash(BookKey(sourceID, bookID)) != hash {
				return nil, "", false, true
			}
		}
		raw, err := os.ReadFile(s.customCoverPathByHash(hash))
		if err != nil || len(raw) == 0 {
			return nil, "", false, true
		}
		return raw, http.DetectContentType(raw), true, true
	}

	if validCatalogBook(sourceID, bookID) {
		bookKey := BookKey(sourceID, bookID)
		s.mu.RLock()
		p, exists := s.bookPrefs[bookKey]
		s.mu.RUnlock()
		if exists && p.CustomCoverURL != "" && (coverURL == "" || coverURL == p.CustomCoverURL) {
			raw, err := os.ReadFile(s.customCoverPath(bookKey))
			if err == nil && len(raw) > 0 {
				return raw, http.DetectContentType(raw), true, true
			}
		}
	}
	return nil, "", false, false
}

func (s *Server) registerBookPrefsRoutes(mux *http.ServeMux) {
	mux.HandleFunc("GET /v1/books/prefs", func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		prefs, err := s.svc.Store().GetBookPrefs(q.Get("source"), q.Get("id"))
		if err != nil {
			writeLibraryError(w, err)
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"prefs": prefs})
	})

	mux.HandleFunc("PUT /v1/books/prefs", func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			SourceID         string           `json:"sourceId"`
			BookID           string           `json:"bookId"`
			Reset            bool             `json:"reset"`
			ClearCustomCover bool             `json:"clearCustomCover"`
			Prefs            *BookReaderPrefs `json:"prefs"`

			BookReaderPrefs
		}
		var rawFields map[string]json.RawMessage
		body, readErr := io.ReadAll(http.MaxBytesReader(w, r.Body, 1<<20))
		if readErr != nil || json.Unmarshal(body, &rawFields) != nil {
			writeLibraryError(w, errLibraryInvalid)
			return
		}
		dec := json.NewDecoder(bytes.NewReader(body))
		dec.DisallowUnknownFields()
		if dec.Decode(&req) != nil || dec.Decode(new(any)) != io.EOF {
			writeLibraryError(w, errLibraryInvalid)
			return
		}
		q := r.URL.Query()
		sourceID := cmp.Or(req.SourceID, q.Get("source"))
		bookID := cmp.Or(req.BookID, q.Get("id"))
		incoming := req.Prefs
		if incoming == nil {
			for _, k := range []string{
				"bookKey", "readingMode", "pagedDirection", "webtoonPadding",
				"webtoonGap", "stopAtChapterEnd", "readerBg", "tapZoneMode",
				"detectedMode", "customCoverUrl", "updatedAtMs",
				"cropLeft", "cropRight", "alternateCrop", "widePage", "reverseSplit", "dualPage", "singleCover",
			} {
				if _, ok := rawFields[k]; ok {
					topPrefs := req.BookReaderPrefs
					incoming = &topPrefs
					break
				}
			}
		}
		prefs, err := s.svc.Store().UpdateBookPrefs(sourceID, bookID, req.Reset, req.ClearCustomCover, incoming)
		if err != nil {
			writeLibraryError(w, err)
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"prefs": prefs})
	})

	mux.HandleFunc("POST /v1/books/custom-cover", func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		sourceID, bookID := q.Get("source"), q.Get("id")
		if !validCatalogBook(sourceID, bookID) {
			writeLibraryError(w, errLibraryInvalid)
			return
		}
		raw, err := io.ReadAll(io.LimitReader(r.Body, maxCustomCoverBytes+1))
		if err != nil || len(raw) == 0 || len(raw) > maxCustomCoverBytes {
			writeLibraryError(w, errLibraryInvalid)
			return
		}
		prefs, saveErr := s.svc.Store().SaveCustomCover(sourceID, bookID, raw)
		if saveErr != nil {
			writeLibraryError(w, saveErr)
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{
			"coverUrl": prefs.CustomCoverURL,
			"prefs":    prefs,
		})
	})

	mux.HandleFunc("DELETE /v1/books/custom-cover", func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		prefs, err := s.svc.Store().DeleteCustomCover(q.Get("source"), q.Get("id"))
		if err != nil {
			writeLibraryError(w, err)
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{
			"ok":    true,
			"prefs": prefs,
		})
	})
}
