package mobilecore

import (
	"crypto/rand"
	"encoding/hex"
	"errors"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strings"
)

// LocalSourceID 只标记本机原件，不参与来源发现、刷新或下载。
const LocalSourceID = "local"

var (
	errComicArchive = errors.New("漫画归档损坏、格式不支持或没有可读的图片")
	errComicLimit   = errors.New("漫画归档、页数或单页图片超过本机处理上限")
)

type localComicImport struct {
	FileID string `json:"fileId"`
	Title  string `json:"title"`
	Format string `json:"format"`
}

type localComicImported struct {
	BookKey      string `json:"bookKey"`
	BookID       string `json:"bookId"`
	Title        string `json:"title"`
	ChapterCount int    `json:"chapterCount"`
	PageCount    int    `json:"pageCount"`
	Duplicate    bool   `json:"duplicate"`
	Repaired     bool   `json:"repaired,omitempty"`
}

type localComicExport struct {
	BookKey    string   `json:"bookKey"`
	ChapterID  string   `json:"chapterId"`
	ChapterIDs []string `json:"chapterIds,omitempty"`
}

type localComicExported struct {
	FileID       string `json:"fileId"`
	Title        string `json:"title"`
	ChapterCount int    `json:"chapterCount"`
	PageCount    int    `json:"pageCount"`
}

func (s *Server) registerLocalComicRoutes(mux *http.ServeMux) {
	mux.HandleFunc("POST /v1/local/import", func(w http.ResponseWriter, r *http.Request) {
		var req localComicImport
		if !decodeLibraryRequest(w, r, &req) {
			return
		}
		res, err := s.svc.importLocalComic(r.Context(), req)
		writeLocalComicResult(w, res, err)
	})
	mux.HandleFunc("POST /v1/local/export", func(w http.ResponseWriter, r *http.Request) {
		var req localComicExport
		if !decodeLibraryRequest(w, r, &req) {
			return
		}
		res, err := s.svc.exportLocalComic(r.Context(), req)
		writeLocalComicResult(w, res, err)
	})
	mux.HandleFunc("GET /v1/local/books", func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, http.StatusOK, map[string]any{"items": s.svc.exportableComics()})
	})
}

func writeLocalComicResult(w http.ResponseWriter, result any, err error) {
	switch err {
	case nil:
		writeJSON(w, http.StatusOK, result)
	case errComicArchive, errComicLimit:
		writeJSON(w, http.StatusBadRequest, map[string]string{"code": "INVALID_ARCHIVE", "error": err.Error()})
	default:
		writeLibraryError(w, err)
	}
}

// 选择器拥有输入文件和成功交接的输出文件。HTTP 只收随机标识，不能指定路径。
var (
	comicTempDir  = regexp.MustCompile(`^\.local-[0-9]{1,10}\.staging$`)
	comicTempFile = regexp.MustCompile(`^\.jove--?[0-9]{1,20}\.part$`)
)

// 交接句柄只在本次进程内有效。仅回收本模块创建的暂存项，保留下载断点和其他文件。
func cleanupComicExchange(root string) {
	for _, name := range []string{"exchange", "downloads"} {
		dir := filepath.Join(root, name)
		if st, err := os.Lstat(dir); err != nil || !st.IsDir() {
			continue
		}
		entries, _ := os.ReadDir(dir)
		for _, entry := range entries {
			base := entry.Name()
			if name == "downloads" && entry.IsDir() && comicTempDir.MatchString(base) {
				_ = os.RemoveAll(filepath.Join(dir, base))
			}
			if name == "exchange" && entry.Type().IsRegular() && (validComicFileID(base) || comicTempFile.MatchString(base)) {
				_ = os.Remove(filepath.Join(dir, base))
			}
		}
	}
}

func validComicFileID(id string) bool {
	return len(id) == 32 && strings.Trim(id, "0123456789abcdef") == ""
}

func newComicFileID() string {
	var b [16]byte
	rand.Read(b[:])
	return hex.EncodeToString(b[:])
}

func (s *Service) comicExchange() (*os.Root, error) {
	root, err := os.OpenRoot(s.store.Root())
	if err != nil {
		return nil, errLibraryStorage
	}
	defer root.Close()
	if err := root.Mkdir("exchange", 0o700); err != nil && !os.IsExist(err) {
		return nil, errLibraryStorage
	}
	info, err := root.Lstat("exchange")
	if err != nil || !info.IsDir() {
		return nil, errLibraryInvalid
	}
	dir, err := root.OpenRoot("exchange")
	if err != nil {
		return nil, errLibraryStorage
	}
	if actual, err := dir.Stat("."); err != nil || !os.SameFile(info, actual) {
		dir.Close()
		return nil, errLibraryInvalid
	}
	return dir, nil
}

func openComicInput(dir *os.Root, id string) (*os.File, int64, error) {
	if !validComicFileID(id) {
		return nil, 0, errLibraryInvalid
	}
	info, err := dir.Lstat(id)
	if err != nil || !info.Mode().IsRegular() || info.Size() <= 0 {
		return nil, 0, errLibraryInvalid
	}
	if info.Size() > comicMaxArchive {
		return nil, 0, errComicLimit
	}
	file, err := dir.Open(id)
	if err != nil {
		return nil, 0, errLibraryInvalid
	}
	actual, err := file.Stat()
	if err != nil || !os.SameFile(info, actual) || info.Size() != actual.Size() || !singleComicLink(file, actual) {
		file.Close()
		return nil, 0, errLibraryInvalid
	}
	return file, actual.Size(), nil
}
