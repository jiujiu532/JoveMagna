package jmgo

// Query 是公开目录查询。Kind 支持 search、id、popular、latest、category、tag、ranking、weekly。
// Page 从 1 开始，零值取 1。排行榜 Period 可选 day、week、month、all，默认 week。
type Query struct {
	Kind, Text, Period string
	Page               int
}

// Card 只包含来源元数据。作者、作品名称、分类与标签不混用。
type Card struct {
	ID, Name, Author string
	Tags             []string
	Restricted       bool
}

// Episode 表示一话。PhotoID 与所属作品编号不同，Index 是来源话序。
type Episode struct {
	PhotoID        string
	Index          int
	Title, PubDate string
}

// Album 是一次作品详情快照。缺少可信目录时 Episodes 为空，不代表单话。
// 取图时请传入原客户端返回的快照，修改公开字段不能更改实际请求目标。
type Album struct {
	ID, Name, Description                            string
	Authors, Originals, Characters, Tags, Categories []string
	PageCount, CommentCount                          int
	PubDate, UpdateDate, Likes, Views                string
	Episodes                                         []Episode
	Restricted                                       bool
	source                                           *albumRef
}

// 保留独立于调用者可编辑字段的归属信息，站点缓存不必暴露私有地址。
type albumRef struct {
	client     *Client
	id         string
	episodes   []Episode
	count      int
	restricted bool
}

// Comment 为公开纯文本评论，ReplyDisabled 表示不能证明目标归属，仅供展示。
type Comment struct {
	ID, Author, Text string
	ReplyDisabled    bool
}

// Folder 是来源收藏夹，空字符串作为查询参数时代表全部。
type Folder struct{ ID, Name string }

// Favorite 是来源收藏条目。State 可为 available、review、unavailable。
type Favorite struct{ ID, Title, State string }

// FavoritePage 只读，导入或本地去重策略由调用方负责。
type FavoritePage struct {
	Folders []Folder
	Items   []Favorite
}
