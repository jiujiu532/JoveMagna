package mobilecore

import (
	"crypto/sha256"
	"encoding/hex"
	"strings"
)

const JMSourceID = "JM"

// BookKey 生成跨会话稳定、与显示顺序无关的作品主键。
func BookKey(sourceID, bookID string) string {
	return strings.TrimSpace(sourceID) + "::" + strings.TrimSpace(bookID)
}

// StableHash 生成用于文件名分区的短安全哈希。
func StableHash(raw string) string {
	sum := sha256.Sum256([]byte(raw))
	return hex.EncodeToString(sum[:12])
}

// DefaultReadingModeForSource 按来源默认内容类型推断首开模式（单本仍可独立覆盖）。
func DefaultReadingModeForSource(sourceID string) string {
	switch sourceID {
	case JMSourceID:
		return "paged"
	default:
		return "webtoon"
	}
}

type SourceDescriptor struct {
	ID          string   `json:"id"`
	Name        string   `json:"name"`
	BaseURL     string   `json:"baseUrl"`
	Icon        string   `json:"icon"`
	Enabled     bool     `json:"enabled"`
	Kind        string   `json:"kind"` // "general" | "jm"
	Operations  []string `json:"operations,omitempty"`
	DefaultMode string   `json:"defaultMode"`
}

type SourceProbeResult struct {
	SourceID  string `json:"sourceId"`
	OK        bool   `json:"ok"`
	LatencyMs int64  `json:"latencyMs"`
	Status    int    `json:"status,omitempty"`
	Error     string `json:"error,omitempty"`
}

type MangaSummary struct {
	SourceID    string   `json:"sourceId"`
	BookID      string   `json:"bookId"`
	BookKey     string   `json:"bookKey"`
	Title       string   `json:"title"`
	CoverURL    string   `json:"coverUrl"`
	AltCoverURL string   `json:"altCoverUrl,omitempty"`
	Authors     []string `json:"authors,omitempty"`
	Tags        []string `json:"tags,omitempty"`
	DefaultMode string   `json:"defaultMode"`
}

type SourceSearchStatus struct {
	SourceID  string `json:"sourceId"`
	OK        bool   `json:"ok"`
	Count     int    `json:"count"`
	LatencyMs int64  `json:"latencyMs"`
	Error     string `json:"error,omitempty"`
}

type DiscoverResponse struct {
	SourceID string         `json:"sourceId"`
	Kind     string         `json:"kind"`
	Page     int            `json:"page"`
	Items    []MangaSummary `json:"items"`
	Errors   []string       `json:"errors,omitempty"`
}

type SearchResponse struct {
	Query         string               `json:"query"`
	Page          int                  `json:"page"`
	Items         []MangaSummary       `json:"items"`
	SourceResults []SourceSearchStatus `json:"sourceResults"`
}

type ChapterSummary struct {
	ID           string `json:"id"`
	Index        int    `json:"index"`
	Title        string `json:"title"`
	Date         string `json:"date,omitempty"`
	Downloaded   bool   `json:"downloaded"`
	OfflinePages int    `json:"offlinePages,omitempty"`
	ChapterKey   string `json:"chapterKey,omitempty"`
	EditionKey   string `json:"editionKey,omitempty"`
	ReadState    string `json:"readState,omitempty"`
	Bookmarked   bool   `json:"bookmarked,omitempty"`
	Missing      bool   `json:"missing,omitempty"`
	Damaged      bool   `json:"damaged,omitempty"`
	MarkRevision uint64 `json:"markRevision,omitempty"`
}

type MangaDetail struct {
	SourceID         string           `json:"sourceId"`
	BookID           string           `json:"bookId"`
	BookKey          string           `json:"bookKey"`
	Title            string           `json:"title"`
	CoverURL         string           `json:"coverUrl"`
	AltCoverURL      string           `json:"altCoverUrl,omitempty"`
	Description      string           `json:"description"`
	Authors          []string         `json:"authors,omitempty"`
	Tags             []string         `json:"tags,omitempty"`
	Originals        []string         `json:"originals,omitempty"`
	Characters       []string         `json:"characters,omitempty"`
	Likes            string           `json:"likes,omitempty"`
	Views            string           `json:"views,omitempty"`
	PubDate          string           `json:"pubDate,omitempty"`
	UpdateDate       string           `json:"updateDate,omitempty"`
	PageCount        int              `json:"pageCount,omitempty"`
	CommentCount     int              `json:"commentCount,omitempty"`
	DefaultMode      string           `json:"defaultMode"`
	Chapters         []ChapterSummary `json:"chapters"`
	InShelf          bool             `json:"inShelf"`
	ShelfCategory    string           `json:"shelfCategory,omitempty"`
	CatalogRevision  string           `json:"catalogRevision,omitempty"`
	StateRevision    uint64           `json:"stateRevision,omitempty"`
	MarksUnavailable bool             `json:"marksUnavailable,omitempty"`
	Categories       []string         `json:"categories,omitempty"`
	FromOffline      bool             `json:"fromOffline"`
	Warning          string           `json:"warning,omitempty"`
	Anchor           *ReadingAnchor   `json:"anchor,omitempty"`
	ReaderPrefs      *BookReaderPrefs `json:"readerPrefs,omitempty"`
}

// BookLayoutPrefs 的图序始终引用原图。旧记录没有 SingleCover 时默认单独展示封面。
type BookLayoutPrefs struct {
	CropLeft      int    `json:"cropLeft,omitempty"`
	CropRight     int    `json:"cropRight,omitempty"`
	AlternateCrop bool   `json:"alternateCrop,omitempty"`
	WidePage      string `json:"widePage,omitempty"`
	ReverseSplit  bool   `json:"reverseSplit,omitempty"`
	DualPage      bool   `json:"dualPage,omitempty"`
	SingleCover   *bool  `json:"singleCover,omitempty"`
}

type BookReaderPrefs struct {
	BookLayoutPrefs
	BookKey          string `json:"bookKey"`
	ReadingMode      string `json:"readingMode"`
	PagedDirection   string `json:"pagedDirection"`
	WebtoonPadding   *int   `json:"webtoonPadding"`
	WebtoonGap       *bool  `json:"webtoonGap"`
	StopAtChapterEnd *bool  `json:"stopAtChapterEnd"`
	ReaderBg         string `json:"readerBg"`
	TapZoneMode      string `json:"tapZoneMode"`
	DetectedMode     string `json:"detectedMode"`
	CustomCoverURL   string `json:"customCoverUrl"`
	UpdatedAtMs      int64  `json:"updatedAtMs"`
}

type ImageFavorite struct {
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
}

type PageEntry struct {
	ImageID      string `json:"imageId"`
	Index        int    `json:"index"`
	Width        int    `json:"width"`
	Height       int    `json:"height"`
	ImageToken   string `json:"imageToken"`
	OfflineReady bool   `json:"offlineReady"`
}

type ChapterManifest struct {
	SourceID     string      `json:"sourceId"`
	BookID       string      `json:"bookId"`
	BookKey      string      `json:"bookKey"`
	ChapterID    string      `json:"chapterId"`
	ChapterTitle string      `json:"chapterTitle"`
	EditionKey   string      `json:"editionKey,omitempty"`
	ChapterKey   string      `json:"chapterKey,omitempty"`
	Revision     string      `json:"revision"`
	Offline      bool        `json:"offline"`
	Pages        []PageEntry `json:"pages"`
}

// ReadingAnchor 与 R1 保持一致的图内精确续读锚点契约。
type ReadingAnchor struct {
	ManifestRevision string  `json:"manifestRevision,omitempty"`
	SchemaVersion    int     `json:"schemaVersion"`
	BookKey          string  `json:"bookKey"`
	SourceID         string  `json:"sourceId"`
	BookID           string  `json:"bookId"`
	ChapterID        string  `json:"chapterId"`
	ChapterTitle     string  `json:"chapterTitle"`
	EditionKey       string  `json:"editionKey,omitempty"`
	ChapterKey       string  `json:"chapterKey,omitempty"`
	ImageID          string  `json:"imageId"`
	ImageIndex       int     `json:"imageIndex"`
	TotalInChapter   int     `json:"totalInChapter"`
	RelativeOffset   float64 `json:"relativeOffset"`
	ViewportAnchor   float64 `json:"viewportAnchor"`
	ReadingMode      string  `json:"readingMode"` // "webtoon" | "paged"
	Direction        string  `json:"direction"`   // "vertical" | "rtl" | "ltr"
	UpdatedAtMs      int64   `json:"updatedAtMs"`
}

type ShelfEntry struct {
	BookKey            string         `json:"bookKey"`
	SourceID           string         `json:"sourceId"`
	BookID             string         `json:"bookId"`
	Title              string         `json:"title"`
	CoverURL           string         `json:"coverUrl"`
	AltCoverURL        string         `json:"altCoverUrl,omitempty"`
	Authors            []string       `json:"authors,omitempty"`
	Tags               []string       `json:"tags,omitempty"`
	DefaultMode        string         `json:"defaultMode"`
	Category           string         `json:"category"`
	Categories         []string       `json:"categories,omitempty"`
	AddedAtMs          int64          `json:"addedAtMs"`
	DownloadedChapters int            `json:"downloadedChapters"`
	Following          bool           `json:"following"`
	AutoDownload       bool           `json:"autoDownload,omitempty"`
	UnreadCount        *int           `json:"unreadCount,omitempty"`
	NewlyAddedCount    int            `json:"newlyAddedCount,omitempty"`
	UnviewedAddedCount int            `json:"unviewedAddedCount,omitempty"`
	Anchor             *ReadingAnchor `json:"anchor,omitempty"`
}

type HistoryEntry struct {
	EventID     string        `json:"eventId,omitempty"`
	ReadAtMs    int64         `json:"readAtMs,omitempty"`
	BookKey     string        `json:"bookKey"`
	SourceID    string        `json:"sourceId"`
	BookID      string        `json:"bookId"`
	Title       string        `json:"title"`
	CoverURL    string        `json:"coverUrl"`
	AltCoverURL string        `json:"altCoverUrl,omitempty"`
	DefaultMode string        `json:"defaultMode"`
	Anchor      ReadingAnchor `json:"anchor"`
}

type DownloadTask struct {
	TaskID         string `json:"taskId"`
	BookKey        string `json:"bookKey"`
	SourceID       string `json:"sourceId"`
	BookID         string `json:"bookId"`
	BookTitle      string `json:"bookTitle"`
	CoverURL       string `json:"coverUrl"`
	ChapterID      string `json:"chapterId"`
	ChapterTitle   string `json:"chapterTitle"`
	EditionKey     string `json:"editionKey,omitempty"`
	ChapterKey     string `json:"chapterKey,omitempty"`
	Status         string `json:"status"` // queued | downloading | paused | completed | failed | cancelled
	CompletedPages int    `json:"completedPages"`
	TotalPages     int    `json:"totalPages"`
	BytesWritten   int64  `json:"bytesWritten"`
	PendingResume  bool   `json:"pendingResume,omitempty"`
	RepairOnly     bool   `json:"repairOnly,omitempty"`
	Error          string `json:"error,omitempty"`
	UpdatedAtMs    int64  `json:"updatedAtMs"`
}

type SearchHistoryItem struct {
	Query       string `json:"query"`
	Kind        string `json:"kind"`
	SourceID    string `json:"sourceId,omitempty"`
	UpdatedAtMs int64  `json:"updatedAtMs"`
}

type ReadLaterEntry struct {
	BookKey     string   `json:"bookKey"`
	SourceID    string   `json:"sourceId"`
	BookID      string   `json:"bookId"`
	Title       string   `json:"title"`
	CoverURL    string   `json:"coverUrl"`
	AltCoverURL string   `json:"altCoverUrl,omitempty"`
	Authors     []string `json:"authors,omitempty"`
	Tags        []string `json:"tags,omitempty"`
	DefaultMode string   `json:"defaultMode"`
	AddedAtMs   int64    `json:"addedAtMs"`
}

type SearchShortcut struct {
	ID          string `json:"id"`
	Label       string `json:"label"`
	Kind        string `json:"kind"`
	Query       string `json:"query"`
	Period      string `json:"period,omitempty"`
	SourceID    string `json:"sourceId"`
	CreatedAtMs int64  `json:"createdAtMs"`
}

type KeywordBlockRule struct {
	ID          string `json:"id"`
	Pattern     string `json:"pattern"`
	MatchType   string `json:"matchType"`
	Scope       string `json:"scope"`
	Enabled     bool   `json:"enabled"`
	CreatedAtMs int64  `json:"createdAtMs"`
}

type BackupPreview struct {
	PreviewID          string   `json:"previewId"`
	Digest             string   `json:"digest"`
	SchemaVersion      int      `json:"schemaVersion"`
	ExportedAtMs       int64    `json:"exportedAtMs"`
	CoreVersion        string   `json:"coreVersion"`
	ShelfTotal         int      `json:"shelfTotal"`
	ShelfNew           int      `json:"shelfNew"`
	ShelfConflicts     int      `json:"shelfConflicts"`
	AnchorsTotal       int      `json:"anchorsTotal"`
	AnchorsNewer       int      `json:"anchorsNewer"`
	AnchorsConflicts   int      `json:"anchorsConflicts"`
	MarksBooks         int      `json:"marksBooks"`
	BookmarksTotal     int      `json:"bookmarksTotal"`
	HistoryCount       int      `json:"historyCount"`
	SearchHistoryCount int      `json:"searchHistoryCount"`
	HasSettings        bool     `json:"hasSettings"`
	UnknownSources     []string `json:"unknownSources,omitempty"`
	Warnings           []string `json:"warnings,omitempty"`
}

type BackupApplyRequest struct {
	PreviewID       string `json:"previewId"`
	Digest          string `json:"digest"`
	Mode            string `json:"mode"` // "merge" | "prefer_backup"
	IncludeSettings bool   `json:"includeSettings"`
}

type BackupApplyResult struct {
	AppliedShelf     int  `json:"appliedShelf"`
	AppliedAnchors   int  `json:"appliedAnchors"`
	AppliedMarkBooks int  `json:"appliedMarkBooks"`
	AppliedHistory   int  `json:"appliedHistory"`
	AppliedSettings  bool `json:"appliedSettings"`
}

type OfflineBookSummary struct {
	BookKey      string           `json:"bookKey"`
	SourceID     string           `json:"sourceId"`
	BookID       string           `json:"bookId"`
	Title        string           `json:"title"`
	CoverURL     string           `json:"coverUrl"`
	DefaultMode  string           `json:"defaultMode"`
	Chapters     []ChapterSummary `json:"chapters"`
	TotalBytes   int64            `json:"totalBytes"`
	ChapterCount int              `json:"chapterCount"`
}

type StorageStats struct {
	OfflineBytes int64 `json:"offlineBytes"`
	CacheBytes   int64 `json:"cacheBytes"`
	OfflineBooks int   `json:"offlineBooks"`
}

type DownloadsOverview struct {
	Tasks             []DownloadTask       `json:"tasks"`
	OfflineBooks      []OfflineBookSummary `json:"offlineBooks"`
	Storage           StorageStats         `json:"storage"`
	WaitingForWifi    bool                 `json:"waitingForWifi"`
	UnmeteredWifi     bool                 `json:"unmeteredWifi"`
	AllowCellularOnce bool                 `json:"allowCellularOnce"`
}

type SmartEnqueueResult struct {
	EnqueuedChapters         int `json:"enqueuedChapters"`
	AffectedBooks            int `json:"affectedBooks"`
	SkippedAlreadyDownloaded int `json:"skippedAlreadyDownloaded"`
	SkippedQueued            int `json:"skippedQueued"`
	SkippedNoCatalog         int `json:"skippedNoCatalog"`
	SkippedDisabledSource    int `json:"skippedDisabledSource"`
}

type ReadCleanupBookItem struct {
	BookKey      string `json:"bookKey"`
	BookTitle    string `json:"bookTitle"`
	ChapterCount int    `json:"chapterCount"`
	Bytes        int64  `json:"bytes"`
}

type ReadCleanupResult struct {
	DryRun                 bool                  `json:"dryRun"`
	CandidateChapters      int                   `json:"candidateChapters"`
	AffectedBooks          int                   `json:"affectedBooks"`
	FreedBytes             int64                 `json:"freedBytes"`
	ProtectedUnread        int                   `json:"protectedUnread"`
	ProtectedBookmarked    int                   `json:"protectedBookmarked"`
	ProtectedRecent        int                   `json:"protectedRecent"`
	ProtectedActiveSession int                   `json:"protectedActiveSession"`
	Items                  []ReadCleanupBookItem `json:"items"`
}

type AppSettings struct {
	SchemaVersion            int             `json:"schemaVersion"`
	Revision                 int             `json:"revision"`  // 旧档从 0 起，仅由核心在提交时递增
	ThemeMode                string          `json:"themeMode"` // system | light | dark | amoled
	DisabledSources          map[string]bool `json:"disabledSources"`
	ProxyMode                string          `json:"proxyMode"` // none | http | socks5
	ProxyHost                string          `json:"proxyHost"`
	ProxyPort                int             `json:"proxyPort"`
	ReaderBg                 string          `json:"readerBg"`          // auto | black | gray | paper | white
	ShowPageIndicator        *bool           `json:"showPageIndicator"` // 默认 false
	WebtoonPadding           int             `json:"webtoonPadding"`    // 0..20
	WebtoonGap               bool            `json:"webtoonGap"`
	TapZoneMode              string          `json:"tapZoneMode"`        // edge | l_shaped | disabled
	OrientationLock          string          `json:"orientationLock"`    // auto | portrait | landscape
	DimOverlay               float64         `json:"dimOverlay"`         // 0..0.75
	ColorFilter              string          `json:"colorFilter"`        // none | warm | grayscale | invert
	KeepScreenOn             *bool           `json:"keepScreenOn"`       // 默认 true
	VolumeKeyPaging          bool            `json:"volumeKeyPaging"`    // 默认 false
	AutoDetectLayout         *bool           `json:"autoDetectLayout"`   // 默认 true
	AutoReadSkipBadSec       int             `json:"autoReadSkipBadSec"` // 0..30，默认 0
	TranslateTags            *bool           `json:"translateTags"`      // 默认 true
	ShowShelfQuickBar        *bool           `json:"showShelfQuickBar"`  // 默认 true
	DownloadWifiOnly         bool            `json:"downloadWifiOnly"`
	AutoDownloadFollowing    bool            `json:"autoDownloadFollowing"`
	SmartUpdateSkipUnread    bool            `json:"smartUpdateSkipUnread"`
	SmartUpdateCooldownHours int             `json:"smartUpdateCooldownHours"` // 0..168，默认 0
	ShelfColumns             int             `json:"shelfColumns"`             // 2 | 3 | 4
	ShelfViewMode            string          `json:"shelfViewMode"`            // compact | comfortable | list
	ShelfSortBy              string          `json:"shelfSortBy"`              // recent | added | title | offline
	ShelfCategories          []string        `json:"shelfCategories"`
}
