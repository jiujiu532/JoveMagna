package mobilecore

import (
	"errors"
	"net/http"
)

// 书架成员、目录和读标各自校验修订；空的目标集合绝不表示全部。
type libraryCommand struct {
	OperationID      string   `json:"operationId"`
	Action           string   `json:"action"`
	BaseRevision     string   `json:"baseRevision"`
	BookKeys         []string `json:"bookKeys"`
	Category         string   `json:"category"`
	AddCategories    []string `json:"addCategories,omitempty"`
	RemoveCategories []string `json:"removeCategories,omitempty"`
	Following        *bool    `json:"following"`
	AutoDownload     *bool    `json:"autoDownload,omitempty"`

	SourceID        string   `json:"sourceId"`
	BookID          string   `json:"bookId"`
	EditionKey      string   `json:"editionKey"`
	CatalogRevision string   `json:"catalogRevision"`
	StateRevision   *uint64  `json:"stateRevision"`
	MarkRevision    *uint64  `json:"markRevision"`
	ReaderID        string   `json:"readerId,omitempty"`
	ChapterKeys     []string `json:"chapterKeys"`
	Mode            string   `json:"mode"`
	BeforeKey       string   `json:"beforeKey"`
	Filters         []string `json:"filters"`
	AllMatching     bool     `json:"allMatching"`
}

var (
	errLibraryConflict = errors.New("记录已变化，请刷新后重新确认")
	errLibraryStorage  = errors.New("本机书库读写失败，已保留原件")
	errLibraryInvalid  = errors.New("无效的书库操作或目标")
)

func writeLibraryError(w http.ResponseWriter, err error) {
	status, code, message := http.StatusBadRequest, "INVALID_TARGET", errLibraryInvalid.Error()
	switch {
	case errors.Is(err, errLibraryConflict):
		status, code, message = http.StatusConflict, "REVISION_CONFLICT", errLibraryConflict.Error()
	case errors.Is(err, errLibraryStorage):
		status, code, message = http.StatusInternalServerError, "STORAGE_ERROR", errLibraryStorage.Error()
	}
	writeJSON(w, status, map[string]any{"code": code, "error": message})
}
