package mobilecore

// 打开顺序在发出请求前分配。localOnly 是入口的额外约束，不是联网授权。
type readerOpen struct {
	SourceID        string `json:"sourceId"`
	BookID          string `json:"bookId"`
	EditionKey      string `json:"editionKey"`
	ChapterKey      string `json:"chapterKey"`
	CatalogRevision string `json:"catalogRevision"`
	OpenSeq         uint64 `json:"openSeq"`
	Resume          bool   `json:"resume"`
	LocalOnly       bool   `json:"localOnly"`
}

// 当前基准章必须已在会话中登记。方向为正序的 -1/+1，目录跳转用目标双键。
type readerWindow struct {
	ReaderID         string `json:"readerId"`
	WindowSeq        uint64 `json:"windowSeq"`
	ChapterKey       string `json:"chapterKey"`
	ManifestRevision string `json:"manifestRevision"`
	First            int    `json:"first"`
	Last             int    `json:"last"`
	Direction        int    `json:"direction"`
	NearEdge         bool   `json:"nearEdge"`
	TargetEditionKey string `json:"targetEditionKey"`
	TargetChapterKey string `json:"targetChapterKey"`
	AllowOnline      bool   `json:"allowOnline"`
}

type readerResult struct {
	ReaderID     string           `json:"readerId"`
	WindowSeq    uint64           `json:"windowSeq"`
	LocalOnly    bool             `json:"localOnly"`
	Status       string           `json:"status"`                 // ok / end / offlineRequired / disabled / damaged / unavailable
	AnchorStatus string           `json:"anchorStatus,omitempty"` // none / exact / confirm / protected
	Anchor       *ReadingAnchor   `json:"anchor,omitempty"`
	Manifest     *ChapterManifest `json:"manifest,omitempty"`
	PreviousKey  string           `json:"previousKey,omitempty"`
	NextKey      string           `json:"nextKey,omitempty"`
}

type readerCommit struct {
	ReaderID         string        `json:"readerId"`
	Seq              uint64        `json:"seq"`
	ManifestRevision string        `json:"manifestRevision"`
	Anchor           ReadingAnchor `json:"anchor"`
	Confirm          bool          `json:"confirm"`
}
