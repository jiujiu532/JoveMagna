package mobilecore

import (
	"cmp"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"math"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"
)

const (
	imageFavoritesSchemaVersion = 1
	maxFavoriteImageBytes       = 24 << 20 // 24 MiB 解码后原图上限
	maxFavoritePayloadBytes     = 36 << 20 // 36 MiB 含 Base64 JSON 请求体上限
)

type imageFavoritesFile struct {
	SchemaVersion int             `json:"schemaVersion"`
	Items         []ImageFavorite `json:"items"`
}

type upsertImageFavoriteRequest struct {
	ID               string  `json:"id"`
	BookKey          string  `json:"bookKey"`
	SourceID         string  `json:"sourceId"`
	BookID           string  `json:"bookId"`
	BookTitle        string  `json:"bookTitle"`
	CoverURL         string  `json:"coverUrl"`
	ChapterID        string  `json:"chapterId"`
	ChapterTitle     string  `json:"chapterTitle"`
	EditionKey       string  `json:"editionKey"`
	ChapterKey       string  `json:"chapterKey"`
	ManifestRevision string  `json:"manifestRevision"`
	ImageID          string  `json:"imageId"`
	ImageIndex       int     `json:"imageIndex"`
	TotalInChapter   int     `json:"totalInChapter"`
	RelativeOffset   float64 `json:"relativeOffset"`
	ReadingMode      string  `json:"readingMode"`
	ByteSize         int64   `json:"byteSize"`
	HasLocalImage    bool    `json:"hasLocalImage"`
	CreatedAtMs      int64   `json:"createdAtMs"`
	ImageBase64      string  `json:"imageBase64"`
	ImageToken       string  `json:"imageToken"`
	Width            int     `json:"width"`
	Height           int     `json:"height"`
	MimeType         string  `json:"mimeType"`
	Note             string  `json:"note"`
}

// makeImageFavoriteID 按百分位桶区分同长图不同名场面，同位置重复收藏幂等命中同一主键。
func makeImageFavoriteID(bookKey, editionKey, chapterKey, imageID string, relativeOffset float64) string {
	return StableHash(bookKey + "\x00" + editionKey + "\x00" + chapterKey + "\x00" + imageID + "\x00" + strconv.Itoa(int(math.Round(relativeOffset*100))))
}

func sortImageFavorites(items []ImageFavorite) {
	slices.SortFunc(items, func(a, b ImageFavorite) int {
		return cmp.Or(
			cmp.Compare(b.CreatedAtMs, a.CreatedAtMs),
			cmp.Compare(a.ID, b.ID),
		)
	})
}

func validImageFavoriteItem(fav ImageFavorite) bool {
	if !validCatalogBook(fav.SourceID, fav.BookID) {
		return false
	}
	bookKey := BookKey(fav.SourceID, fav.BookID)
	if fav.BookKey != "" && fav.BookKey != bookKey {
		return false
	}
	if strings.TrimSpace(fav.ChapterID) == "" || fav.ChapterID != strings.TrimSpace(fav.ChapterID) ||
		strings.ContainsAny(fav.ChapterID, "\x00\r\n") {
		return false
	}
	if strings.TrimSpace(fav.ImageID) == "" || fav.ImageID != strings.TrimSpace(fav.ImageID) ||
		strings.ContainsAny(fav.ImageID, "\x00\r\n") {
		return false
	}
	if strings.ContainsRune(fav.BookTitle, '\x00') || strings.ContainsRune(fav.ChapterTitle, '\x00') ||
		strings.ContainsAny(fav.CoverURL+fav.ManifestRevision, "\x00\r\n") {
		return false
	}
	if (fav.EditionKey != "" || fav.ChapterKey != "") &&
		!validChapterIdentity(bookKey, ChapterSummary{ID: fav.ChapterID, EditionKey: fav.EditionKey, ChapterKey: fav.ChapterKey}) {
		return false
	}
	if fav.ImageIndex < 0 || fav.TotalInChapter < 0 || (fav.TotalInChapter > 0 && fav.ImageIndex >= fav.TotalInChapter) {
		return false
	}
	if math.IsNaN(fav.RelativeOffset) || math.IsInf(fav.RelativeOffset, 0) ||
		fav.RelativeOffset < 0 || fav.RelativeOffset > 1 {
		return false
	}
	if fav.ReadingMode != "paged" && fav.ReadingMode != "webtoon" {
		return false
	}
	if fav.CreatedAtMs < 0 {
		return false
	}
	return true
}

func decodeFavoriteImageBase64(raw string) ([]byte, error) {
	trimmed := strings.TrimSpace(raw)
	if strings.HasPrefix(trimmed, "data:image/") {
		if idx := strings.Index(trimmed, ";base64,"); idx > 0 {
			trimmed = trimmed[idx+len(";base64,"):]
		}
	}
	if len(trimmed) == 0 || len(trimmed) > base64.StdEncoding.EncodedLen(maxFavoriteImageBytes)+64 {
		return nil, errLibraryInvalid
	}
	data, err := base64.StdEncoding.DecodeString(trimmed)
	if err != nil {
		data, err = base64.RawStdEncoding.DecodeString(strings.TrimRight(trimmed, "="))
	}
	if err != nil || len(data) == 0 || len(data) > maxFavoriteImageBytes {
		return nil, errLibraryInvalid
	}
	if _, _, _, imgErr := inspectImage(data); imgErr != nil {
		return nil, errLibraryInvalid
	}
	return data, nil
}

func (s *LocalStore) imageFavoritesPath() string {
	return filepath.Join(s.root, "image-favorites.json")
}

func (s *LocalStore) favoriteImagePath(id string) string {
	return filepath.Join(s.root, "image_favorites", id+".img")
}

func (s *LocalStore) inspectFavoriteImageFile(id string) (bool, int64) {
	if !isValidStableHash(id) {
		return false, 0
	}
	info, err := os.Stat(s.favoriteImagePath(id))
	if err != nil || !info.Mode().IsRegular() || info.Size() <= 0 {
		return false, 0
	}
	return true, info.Size()
}

func decodeImageFavoritesFile(raw []byte) ([]ImageFavorite, error) {
	fields, err := settingsObject(raw)
	if err != nil || fields["schemaVersion"] == nil {
		return nil, errLibraryStorage
	}
	var file imageFavoritesFile
	if err := json.Unmarshal(raw, &file); err != nil || file.SchemaVersion != imageFavoritesSchemaVersion {
		return nil, errLibraryStorage
	}
	seen := make(map[string]bool, len(file.Items))
	out := make([]ImageFavorite, 0, len(file.Items))
	for _, item := range file.Items {
		if item.BookKey == "" {
			item.BookKey = BookKey(item.SourceID, item.BookID)
		}
		if !validImageFavoriteItem(item) {
			return nil, errLibraryStorage
		}
		expectedID := makeImageFavoriteID(item.BookKey, item.EditionKey, item.ChapterKey, item.ImageID, item.RelativeOffset)
		if item.ID != expectedID || seen[item.ID] {
			return nil, errLibraryStorage
		}
		seen[item.ID] = true
		out = append(out, item)
	}
	sortImageFavorites(out)
	return out, nil
}

func (s *LocalStore) loadImageFavoritesLocked() {
	raw, err := os.ReadFile(s.imageFavoritesPath())
	if errors.Is(err, os.ErrNotExist) {
		s.imageFavorites = []ImageFavorite{}
		return
	}
	if err != nil {
		s.imageFavoritesReadOnly = true
		s.imageFavorites = []ImageFavorite{}
		return
	}
	items, decErr := decodeImageFavoritesFile(raw)
	if decErr != nil {
		s.imageFavoritesReadOnly = true
		s.imageFavorites = []ImageFavorite{}
		return
	}
	for i := range items {
		hasImg, size := s.inspectFavoriteImageFile(items[i].ID)
		items[i].HasLocalImage = hasImg
		items[i].ByteSize = size
	}
	s.imageFavorites = items
}

func (s *LocalStore) persistImageFavoritesLocked(next []ImageFavorite) error {
	if s.imageFavoritesReadOnly {
		return errLibraryStorage
	}
	if next == nil {
		next = []ImageFavorite{}
	}
	return writeJSONAtomic(s.imageFavoritesPath(), imageFavoritesFile{
		SchemaVersion: imageFavoritesSchemaVersion,
		Items:         next,
	})
}

func (s *LocalStore) ListImageFavorites(bookKeyFilter string) ([]ImageFavorite, int64) {
	bookKeyFilter = strings.TrimSpace(bookKeyFilter)

	s.mu.RLock()
	defer s.mu.RUnlock()

	out := make([]ImageFavorite, 0, len(s.imageFavorites))
	var totalBytes int64
	for _, item := range s.imageFavorites {
		if bookKeyFilter != "" && item.BookKey != bookKeyFilter {
			continue
		}
		hasImg, size := s.inspectFavoriteImageFile(item.ID)
		item.HasLocalImage = hasImg
		item.ByteSize = size
		totalBytes += size
		out = append(out, item)
	}
	sortImageFavorites(out)
	return out, totalBytes
}

func (s *LocalStore) ReadImageFavoriteRaw(id string) ([]byte, string, bool) {
	id = strings.TrimSpace(id)
	if !isValidStableHash(id) {
		return nil, "", false
	}
	data, err := os.ReadFile(s.favoriteImagePath(id))
	if err != nil || len(data) == 0 {
		return nil, "", false
	}
	return data, http.DetectContentType(data), true
}

func (s *LocalStore) UpsertImageFavorite(req upsertImageFavoriteRequest) (ImageFavorite, error) {
	mode := cmp.Or(strings.TrimSpace(req.ReadingMode), DefaultReadingModeForSource(req.SourceID))
	bookKey := BookKey(req.SourceID, req.BookID)
	if req.BookKey != "" && req.BookKey != bookKey {
		return ImageFavorite{}, errLibraryInvalid
	}
	item := ImageFavorite{
		BookKey:          bookKey,
		SourceID:         req.SourceID,
		BookID:           req.BookID,
		BookTitle:        strings.TrimSpace(req.BookTitle),
		CoverURL:         strings.TrimSpace(req.CoverURL),
		ChapterID:        strings.TrimSpace(req.ChapterID),
		ChapterTitle:     strings.TrimSpace(req.ChapterTitle),
		EditionKey:       strings.TrimSpace(req.EditionKey),
		ChapterKey:       strings.TrimSpace(req.ChapterKey),
		ManifestRevision: strings.TrimSpace(req.ManifestRevision),
		ImageID:          strings.TrimSpace(req.ImageID),
		ImageIndex:       req.ImageIndex,
		TotalInChapter:   req.TotalInChapter,
		RelativeOffset:   req.RelativeOffset,
		ReadingMode:      mode,
		CreatedAtMs:      req.CreatedAtMs,
	}
	if !validImageFavoriteItem(item) {
		return ImageFavorite{}, errLibraryInvalid
	}
	item.ID = makeImageFavoriteID(item.BookKey, item.EditionKey, item.ChapterKey, item.ImageID, item.RelativeOffset)

	var imgData []byte
	if strings.TrimSpace(req.ImageBase64) != "" {
		var err error
		imgData, err = decodeFavoriteImageBase64(req.ImageBase64)
		if err != nil {
			return ImageFavorite{}, err
		}
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	if s.imageFavoritesReadOnly {
		return ImageFavorite{}, errLibraryStorage
	}

	if len(imgData) > 0 {
		if err := writeBytesAtomic(s.favoriteImagePath(item.ID), imgData); err != nil {
			return ImageFavorite{}, errLibraryStorage
		}
	}

	next := slices.Clone(s.imageFavorites)
	matchIdx := slices.IndexFunc(next, func(cur ImageFavorite) bool {
		return cur.ID == item.ID
	})
	if matchIdx >= 0 {
		prev := next[matchIdx]
		item.BookTitle = cmp.Or(item.BookTitle, prev.BookTitle)
		item.CoverURL = cmp.Or(item.CoverURL, prev.CoverURL)
		item.ChapterTitle = cmp.Or(item.ChapterTitle, prev.ChapterTitle)
		item.ManifestRevision = cmp.Or(item.ManifestRevision, prev.ManifestRevision)
		if item.CreatedAtMs == 0 {
			item.CreatedAtMs = cmp.Or(prev.CreatedAtMs, time.Now().UnixMilli())
		}
	} else if item.CreatedAtMs == 0 {
		item.CreatedAtMs = time.Now().UnixMilli()
	}

	hasImg, byteSize := s.inspectFavoriteImageFile(item.ID)
	item.HasLocalImage = hasImg
	item.ByteSize = byteSize

	if matchIdx >= 0 {
		next[matchIdx] = item
	} else {
		next = append(next, item)
	}
	sortImageFavorites(next)

	if err := s.persistImageFavoritesLocked(next); err != nil {
		return ImageFavorite{}, errLibraryStorage
	}
	s.imageFavorites = next
	return item, nil
}

func (s *LocalStore) DeleteImageFavorite(id string) error {
	id = strings.TrimSpace(id)
	if id == "" || strings.ContainsAny(id, "\x00\r\n") {
		return errLibraryInvalid
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	if s.imageFavoritesReadOnly {
		return errLibraryStorage
	}

	next := make([]ImageFavorite, 0, len(s.imageFavorites))
	removed := false
	for _, item := range s.imageFavorites {
		if item.ID == id {
			removed = true
			continue
		}
		next = append(next, item)
	}
	if removed {
		if err := s.persistImageFavoritesLocked(next); err != nil {
			return errLibraryStorage
		}
		s.imageFavorites = next
	}
	if isValidStableHash(id) {
		if rmErr := os.Remove(s.favoriteImagePath(id)); rmErr != nil && !errors.Is(rmErr, os.ErrNotExist) {
			return errLibraryStorage
		}
	}
	return nil
}

func (s *Server) registerImageFavoritesRoutes(mux *http.ServeMux) {
	mux.HandleFunc("GET /v1/image-favorites", func(w http.ResponseWriter, r *http.Request) {
		items, totalBytes := s.svc.Store().ListImageFavorites(r.URL.Query().Get("bookKey"))
		writeJSON(w, http.StatusOK, map[string]any{
			"items":      items,
			"totalBytes": totalBytes,
		})
	})

	mux.HandleFunc("GET /v1/image-favorites/raw", func(w http.ResponseWriter, r *http.Request) {
		id := strings.TrimSpace(r.URL.Query().Get("id"))
		if id == "" {
			writeLibraryError(w, errLibraryInvalid)
			return
		}
		data, ct, ok := s.svc.Store().ReadImageFavoriteRaw(id)
		if !ok {
			writeJSONError(w, http.StatusNotFound, "favorite image not found")
			return
		}
		w.Header().Set("Content-Type", ct)
		w.Header().Set("Cache-Control", "private, max-age=86400")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(data)
	})

	mux.HandleFunc("POST /v1/image-favorites", func(w http.ResponseWriter, r *http.Request) {
		dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, maxFavoritePayloadBytes))
		dec.DisallowUnknownFields()
		var req upsertImageFavoriteRequest
		if err := dec.Decode(&req); err != nil || dec.Decode(new(any)) != io.EOF {
			writeLibraryError(w, errLibraryInvalid)
			return
		}
		item, err := s.svc.Store().UpsertImageFavorite(req)
		if err != nil {
			writeLibraryError(w, err)
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"item": item})
	})

	mux.HandleFunc("DELETE /v1/image-favorites", func(w http.ResponseWriter, r *http.Request) {
		if err := s.svc.Store().DeleteImageFavorite(r.URL.Query().Get("id")); err != nil {
			writeLibraryError(w, err)
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"ok": true})
	})
}
