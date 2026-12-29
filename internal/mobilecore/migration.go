package mobilecore

import (
	"bytes"
	"compress/gzip"
	"crypto/rand"
	"crypto/sha256"
	"encoding/json"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"time"
	"unicode/utf8"
)

const (
	migrationMaxBytes      = 32 << 20 // 解压后和待匹配库分别限额，避免压缩包放大内存。
	migrationMaxBooks      = 5000
	migrationMaxChapters   = 100000
	migrationMaxPerBook    = 20000
	migrationMaxCategories = 64
	migrationFile          = "migration-books.json"
)

// 仅保存匹配需要的第三方元数据。URL 是外部身份，绝不交给本机来源、下载器或文件系统。
type migrationChapter struct {
	URL       string `json:"url,omitempty"`
	Title     string `json:"title"`
	Number    string `json:"number,omitempty"`
	Scanlator string `json:"scanlator,omitempty"`
	Volume    string `json:"volume,omitempty"`
	Language  string `json:"language,omitempty"`
	Read      bool   `json:"read,omitempty"`
	Bookmark  bool   `json:"bookmark,omitempty"`
	Untitled  bool   `json:"untitled,omitempty"`
	missing   bool
}

type migrationBook struct {
	ID         string             `json:"id"`
	Source     string             `json:"source"`
	SourceName string             `json:"sourceName"`
	URL        string             `json:"url"`
	Title      string             `json:"title"`
	Categories []string           `json:"categories"`
	Chapters   []migrationChapter `json:"chapters"`
	orders     []int64
}

type migrationLibrary struct {
	SchemaVersion int             `json:"schemaVersion"`
	Books         []migrationBook `json:"books"`
}

type migrationItem struct {
	ID         string   `json:"id"`
	Title      string   `json:"title"`
	SourceName string   `json:"sourceName"`
	Chapters   int      `json:"chapters"`
	Read       int      `json:"read"`
	Bookmarks  int      `json:"bookmarks"`
	Categories []string `json:"categories"`
}

func (b migrationBook) item() migrationItem {
	item := migrationItem{ID: b.ID, Title: b.Title, SourceName: b.SourceName, Categories: b.Categories, Chapters: len(b.Chapters)}
	for _, ch := range b.Chapters {
		if ch.Read {
			item.Read++
		}
		if ch.Bookmark {
			item.Bookmarks++
		}
	}
	return item
}

type migrationImportResult struct {
	Added      int `json:"added"`
	Duplicates int `json:"duplicates"`
}

type migrationPreview struct {
	migrationImportResult
	PreviewID string          `json:"previewId"`
	Total     int             `json:"total"`
	Unknown   int             `json:"unknown"`
	Items     []migrationItem `json:"items"`
}

type migrationImport struct {
	id        string
	expiresAt time.Time
	base      [32]byte
	data      []byte // 已预览的确切候选，不重开可能已被替换或清理的 SAF 文件。
	result    migrationImportResult
	applied   bool
}

type migrationManager struct {
	// 整个解析流程串行，每个服务只保留一份大文件预览。锁序先于 library.batchMu。
	mu      sync.Mutex
	pending *migrationImport
	matches []migrationMatch
}

func (m *migrationManager) prune(now time.Time) {
	if m.pending != nil && !now.Before(m.pending.expiresAt) {
		m.pending = nil
	}
	m.matches = slices.DeleteFunc(m.matches, func(p migrationMatch) bool { return !now.Before(p.expiresAt) })
}

func (s *Server) registerMigrationRoutes(mux *http.ServeMux) {
	type fileRequest struct {
		FileID string `json:"fileId"`
	}
	type confirmation struct {
		PreviewID string `json:"previewId"`
	}
	mux.HandleFunc("POST /v1/migration/preview", migrationHandler(func(req fileRequest) (migrationPreview, error) {
		return s.svc.previewMigration(req.FileID)
	}))
	mux.HandleFunc("POST /v1/migration/apply", migrationHandler(func(req confirmation) (migrationImportResult, error) {
		return s.svc.applyMigration(req.PreviewID)
	}))
	mux.HandleFunc("GET /v1/migration/books", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		items, err := s.svc.migrationBooks()
		if err != nil {
			writeLibraryError(w, err)
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"items": items})
	})
	mux.HandleFunc("POST /v1/migration/match", migrationHandler(s.svc.matchMigration))
	mux.HandleFunc("POST /v1/migration/merge", migrationHandler(func(req confirmation) (migrationMergeResult, error) {
		return s.svc.mergeMigration(req.PreviewID)
	}))
	// ServeMux 默认的 405 是纯文本，保持回环 API 失败形状一致。
	for _, action := range []string{"preview", "apply", "books", "match", "merge"} {
		mux.HandleFunc("/v1/migration/"+action, func(w http.ResponseWriter, r *http.Request) {
			method := http.MethodPost
			if action == "books" {
				method = http.MethodGet
			}
			w.Header().Set("Allow", method)
			writeJSON(w, http.StatusMethodNotAllowed, map[string]string{"code": "METHOD_NOT_ALLOWED", "error": "不支持的请求方法"})
		})
	}
}

func migrationHandler[Req, Res any](run func(Req) (Res, error)) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		var req Req
		if !decodeLibraryRequest(w, r, &req) {
			return
		}
		res, err := run(req)
		if err != nil {
			writeLibraryError(w, err)
			return
		}
		writeJSON(w, http.StatusOK, res)
	}
}

func readMigrationFile(root, fileID string) ([]byte, error) {
	if !validComicFileID(fileID) {
		return nil, errLibraryInvalid
	}
	private, err := os.OpenRoot(root)
	if err != nil {
		return nil, errLibraryStorage
	}
	defer private.Close()
	dir, err := private.Lstat("exchange")
	if err != nil || !dir.IsDir() {
		return nil, errLibraryInvalid
	}
	exchange, err := private.OpenRoot("exchange")
	if err != nil {
		return nil, errLibraryInvalid
	}
	defer exchange.Close()
	if actual, err := exchange.Stat("."); err != nil || !os.SameFile(dir, actual) {
		return nil, errLibraryInvalid
	}
	f, size, err := openComicInput(exchange, fileID)
	if err != nil {
		return nil, errLibraryInvalid
	}
	defer f.Close()
	if size > maxBackupPayloadBytes {
		return nil, errLibraryInvalid
	}
	raw, err := io.ReadAll(io.LimitReader(f, size+1))
	if err != nil || int64(len(raw)) != size {
		return nil, errLibraryInvalid
	}
	return raw, nil
}

// 解码时来源表和分类表可能位于作品之后，先保留数值引用，全部读取后统一解析。
type migrationDecoder struct {
	books      []migrationBook
	sources    map[string]string
	categories map[int64]string
	chapters   int
}

func parseMigrationBackup(raw []byte) ([]migrationBook, error) {
	if len(raw) == 0 || len(raw) > maxBackupPayloadBytes {
		return nil, errLibraryInvalid
	}
	if bytes.HasPrefix(raw, []byte{0x1f, 0x8b}) {
		input := bytes.NewReader(raw)
		gz, err := gzip.NewReader(input)
		if err != nil {
			return nil, errLibraryInvalid
		}
		gz.Multistream(false)
		raw, err = io.ReadAll(io.LimitReader(gz, migrationMaxBytes+1))
		if closeErr := gz.Close(); err != nil || closeErr != nil || input.Len() != 0 || len(raw) > migrationMaxBytes {
			return nil, errLibraryInvalid
		}
	}
	dec := migrationDecoder{sources: make(map[string]string), categories: make(map[int64]string)}
	// protobuf 的作品标签 0x0a 恰好是换行符，绝不能对其正文 TrimSpace。
	text := bytes.TrimSpace(bytes.TrimPrefix(raw, []byte{0xef, 0xbb, 0xbf}))
	var err error
	if len(text) > 0 && text[0] == '{' && json.Valid(text) {
		err = dec.decodeJSON(text)
	} else {
		err = dec.decodeProto(raw)
	}
	if err != nil || len(dec.books) == 0 {
		return nil, errLibraryInvalid
	}
	// 紧凑的分类编号可在多本书间重复引用，按展开后的显示文本再限一次总量。
	remaining := maxBackupPayloadBytes
	for i := range dec.books {
		b := &dec.books[i]
		if name := dec.sources[b.Source]; name != "" {
			b.SourceName = name
		} else if b.SourceName == "" {
			b.SourceName = "未知来源 · " + b.Source
		}
		for _, order := range b.orders {
			if name := dec.categories[order]; name != "" {
				b.Categories = append(b.Categories, name)
			}
		}
		b.orders = nil
		if len(b.Categories) == 0 {
			b.Categories = []string{}
		} else {
			b.Categories = normalizeShelfCategories(b.Categories, "")
		}
		b.ID = StableHash(b.Source + "\x00" + b.URL)
		remaining -= len(b.Title) + len(b.SourceName)
		for _, name := range b.Categories {
			remaining -= len(name)
		}
		if remaining < 0 || !b.valid() {
			return nil, errLibraryInvalid
		}
	}
	return dec.books, nil
}

func migrationText(s string, limit int) bool {
	return len(s) <= limit && strings.TrimSpace(s) != "" && !strings.ContainsRune(s, 0) && utf8.ValidString(s)
}

func (b migrationBook) valid() bool {
	if !migrationText(b.Source, 128) || !migrationText(b.URL, 4096) || !migrationText(b.Title, 1024) ||
		!migrationText(b.SourceName, 256) || b.ID != StableHash(b.Source+"\x00"+b.URL) ||
		len(b.Chapters) > migrationMaxPerBook || b.Categories == nil || len(b.Categories) > migrationMaxCategories {
		return false
	}
	for _, name := range b.Categories {
		if clean, ok := validShelfCategoryName(name); !ok || clean != name {
			return false
		}
	}
	for _, ch := range b.Chapters {
		if !migrationText(ch.Title, 1024) || len(ch.URL) > 4096 || len(ch.Scanlator) > 512 ||
			len(ch.Number) > 64 || len(ch.Language) > 64 || len(ch.Volume) > 64 {
			return false
		}
	}
	return true
}

func (s *Service) readMigrationLibrary() (migrationLibrary, [32]byte, error) {
	var lib migrationLibrary
	var digest [32]byte
	path := filepath.Join(s.store.Root(), migrationFile)
	info, err := os.Lstat(path)
	if os.IsNotExist(err) {
		return migrationLibrary{SchemaVersion: 1, Books: []migrationBook{}}, digest, nil
	}
	if err != nil || !info.Mode().IsRegular() || info.Size() > migrationMaxBytes {
		return lib, digest, errLibraryStorage
	}
	raw, err := os.ReadFile(path)
	if err != nil || !utf8.Valid(raw) {
		return lib, digest, errLibraryStorage
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.DisallowUnknownFields()
	if dec.Decode(&lib) != nil || dec.Decode(new(any)) != io.EOF || lib.SchemaVersion != 1 || lib.Books == nil || len(lib.Books) > migrationMaxBooks {
		return lib, digest, errLibraryStorage
	}
	seen := make(map[string]bool, len(lib.Books))
	total := 0
	for _, b := range lib.Books {
		total += len(b.Chapters)
		if total > migrationMaxChapters || !b.valid() || seen[b.ID] {
			return lib, digest, errLibraryStorage
		}
		seen[b.ID] = true
	}
	return lib, sha256.Sum256(raw), nil
}

func (s *Service) migrationBooks() ([]migrationItem, error) {
	m := &s.migrations
	m.mu.Lock()
	defer m.mu.Unlock()
	m.prune(time.Now())
	lib, _, err := s.readMigrationLibrary()
	if err != nil {
		return nil, err
	}
	items := make([]migrationItem, 0, len(lib.Books))
	for _, b := range lib.Books {
		items = append(items, b.item())
	}
	return items, nil
}

func (s *Service) previewMigration(fileID string) (migrationPreview, error) {
	m := &s.migrations
	m.mu.Lock()
	defer m.mu.Unlock()
	m.prune(time.Now())
	var out migrationPreview
	raw, err := readMigrationFile(s.store.Root(), fileID)
	if err != nil {
		return out, err
	}
	books, err := parseMigrationBackup(raw)
	if err != nil {
		return out, err
	}
	lib, base, err := s.readMigrationLibrary()
	if err != nil {
		return out, err
	}
	seen := make(map[string]bool, len(lib.Books))
	totalChapters := 0
	for _, b := range lib.Books {
		seen[b.ID] = true
		totalChapters += len(b.Chapters)
	}
	// 扩展 ID 并非本机来源 ID。即使显示名相同，用户仍须为每本作品选择目标。
	out.Total, out.Unknown = len(books), len(books)
	for _, b := range books {
		out.Items = append(out.Items, b.item())
		if seen[b.ID] {
			out.Duplicates++
			continue
		}
		seen[b.ID] = true
		out.Added++
		totalChapters += len(b.Chapters)
		lib.Books = append(lib.Books, b)
	}
	if len(lib.Books) > migrationMaxBooks || totalChapters > migrationMaxChapters {
		return migrationPreview{}, errLibraryInvalid
	}
	var data []byte
	if out.Added > 0 {
		data, err = json.Marshal(lib)
		if err != nil || len(data) > migrationMaxBytes {
			return migrationPreview{}, errLibraryInvalid
		}
	}
	out.PreviewID = rand.Text()
	m.pending = &migrationImport{id: out.PreviewID, expiresAt: time.Now().Add(backupPreviewTTL), base: base, data: data, result: out.migrationImportResult}
	return out, nil
}

func (s *Service) applyMigration(id string) (migrationImportResult, error) {
	m := &s.migrations
	m.mu.Lock()
	defer m.mu.Unlock()
	m.prune(time.Now())
	p := m.pending
	if id == "" {
		return migrationImportResult{}, errLibraryInvalid
	}
	if p == nil || p.id != id {
		return migrationImportResult{}, errLibraryConflict
	}
	if p.applied {
		return p.result, nil
	}
	_, base, err := s.readMigrationLibrary()
	if err != nil {
		return migrationImportResult{}, err
	}
	if base != p.base {
		return migrationImportResult{}, errLibraryConflict
	}
	if len(p.data) > 0 && writeBytesAtomic(filepath.Join(s.store.Root(), migrationFile), p.data) != nil {
		return migrationImportResult{}, errLibraryStorage
	}
	p.applied, p.data = true, nil
	return p.result, nil
}
