package jmgo

import (
	"context"
	"encoding/json"
	"net/url"
	"strings"
	"unicode/utf8"

	"github.com/PuerkitoBio/goquery"
)

type accountComment struct {
	Comment
	user, parent string
}

const accountTimeline = `.timeline[data-cid]`

func (c *Client) readComments(ctx context.Context, id string) ([]accountComment, error) {
	// 首屏分页是只读表单。既不携带登录身份，也不接受响应返回的会话。
	raw, err := accountRequest(ctx, c.accountHTTP(), "/ajax/album_pagination", url.Values{
		"video_id": {id}, "page": {"1"}, "series": {"1"}, "with_ad_wcm": {"1"},
	})
	if err != nil {
		return nil, err
	}
	var page struct {
		Code    *string `json:"code"`
		Message any     `json:"message"`
		Err     bool    `json:"err"`
	}
	if json.Unmarshal(raw, &page) != nil || page.Err {
		return nil, ErrUnavailable
	}
	if page.Code != nil {
		page.Message = *page.Code
	}
	var markup strings.Builder
	switch data := page.Message.(type) {
	case string:
		markup.WriteString(data)
	case []any:
		for _, part := range data {
			text, ok := part.(string)
			if !ok {
				return nil, ErrUnavailable
			}
			markup.WriteString(text)
		}
	default:
		return nil, ErrUnavailable
	}
	if strings.TrimSpace(markup.String()) == "" {
		return []accountComment{}, nil
	}
	// 评论只接受正文片段，不把读者文本当成整页的静态包装。
	doc, err := goquery.NewDocumentFromReader(strings.NewReader(markup.String()))
	if err != nil || doc.Find("#challenge-form").Length() != 0 || accountChallenge.MatchString(markup.String()) {
		return nil, ErrUnavailable
	}
	doc.Find("script,style,template").Remove()
	roots := doc.Find(accountTimeline)
	if roots.Length() == 0 {
		return nil, ErrUnavailable
	}
	rows := make([]accountComment, roots.Length())
	// 从最内层摘出回复，避免父评论串入子评论的正文、作者或作品链接。
	for i := len(rows) - 1; i >= 0; i-- {
		root := roots.Eq(i)
		row := &rows[i]
		row.ID = strings.Trim(root.AttrOr("data-cid", ""), "{}")
		row.parent = strings.Trim(root.Parent().Closest(accountTimeline).AttrOr("data-cid", ""), "{}")
		if root.Closest(".timeline-content").Length() != 0 {
			return nil, ErrUnavailable
		}
		root.Remove()
		// 正文中的任意链接不能当作作者或作品凭据。
		content := root.Find(".timeline-content").Remove()
		content.Find("br").ReplaceWithHtml("\n")
		row.Text = strings.TrimSpace(content.Text())
		row.user = accountSegment(root.Find(`.timeline-left a[href*="/user/"]`).First(), "/user/")
		row.Author = strings.TrimSpace(root.Find(".timeline-username").First().Text())
		if row.Author == "" {
			row.Author = row.user
		}
		if !token.MatchString(row.ID) || row.ID == "0" || row.Author == "" || row.Text == "" {
			return nil, ErrUnavailable
		}
		row.ReplyDisabled = true
		for _, link := range root.Find(`.timeline-ft a[href*="/album/"]`).EachIter() {
			if number(accountSegment(link, "/album/")) != id {
				return nil, ErrUnavailable
			}
			row.ReplyDisabled = false
		}
	}
	seen := make(map[string]bool)
	for i := range rows {
		row := &rows[i]
		if _, duplicate := seen[row.ID]; duplicate {
			return nil, ErrUnavailable
		}
		// 无作品链接的回复可继承同一棵树中已确认父评论的归属；章节号不等于作品号。
		if seen[row.parent] {
			row.ReplyDisabled = false
		}
		seen[row.ID] = !row.ReplyDisabled
	}
	return rows, nil
}

// Comments 匿名读取作品首屏评论；没有作品归属依据的记录只供展示。
func (c *Client) Comments(ctx context.Context, id string) ([]Comment, error) {
	id = number(id)
	if c == nil || c.web == nil || id == "" {
		return nil, ErrInvalid
	}
	rows, err := c.readComments(ctx, id)
	if err != nil {
		return nil, err
	}
	out := make([]Comment, len(rows))
	for i := range rows {
		out[i] = rows[i].Comment
	}
	return out, nil
}

// PostComment 提交一次评论或回复。replyTo 为空时发表主评论，否则须能在本作品首屏确认回复目标。
func (s *Session) PostComment(ctx context.Context, id, text, replyTo string) error {
	id, text = number(id), strings.TrimSpace(text)
	if id == "" || text == "" || len(text) > 8192 || !utf8.ValidString(text) ||
		(replyTo != "" && (!token.MatchString(replyTo) || replyTo == "0")) {
		return ErrInvalid
	}
	action := "comment"
	if replyTo != "" {
		action = "reply"
	}
	a, err := s.begin(ctx, action)
	if err != nil {
		return err
	}
	defer a.unlock()
	if _, err := a.album(ctx, id); err != nil {
		return err
	}
	before, err := a.client.readComments(ctx, id)
	if err != nil {
		return err
	}
	seen := make(map[string]bool, len(before))
	for _, row := range before {
		seen[row.ID] = !row.ReplyDisabled
	}
	form := url.Values{"video_id": {id}, "comment": {text}, "originator": {""}}
	if replyTo != "" {
		if !seen[replyTo] {
			return ErrRejected
		}
		form.Set("comment_id", replyTo)
		form.Set("is_reply", "1")
		form.Set("forum_subject", "1")
	} else {
		form.Set("status", "true")
	}
	var ack struct {
		Err *bool           `json:"err"`
		CID json.RawMessage `json:"cid"`
		Msg string          `json:"msg"`
	}
	if err := a.submit(ctx, "/ajax/album_comment", form, &ack); err != nil {
		return err
	}
	if strings.Contains(ack.Msg, "請登錄評論此影片") {
		return a.expire()
	}
	if ack.Err == nil {
		return ErrUnknown
	}
	if *ack.Err {
		return ErrRejected
	}
	var cid string
	if decimal.Match(ack.CID) {
		cid = string(ack.CID)
	} else if json.Unmarshal(ack.CID, &cid) != nil {
		return ErrUnknown
	}
	if _, old := seen[cid]; old || !token.MatchString(cid) || cid == "0" {
		return ErrUnknown
	}
	// err=false 和编号都不是归属凭据。必须新出现本人发往该作品、该父评论的同文记录。
	after, err := a.client.readComments(ctx, id)
	matched := false
	for _, row := range after {
		if row.ID == cid {
			matched = !row.ReplyDisabled && row.user == a.user && row.parent == replyTo && row.Text == text
			break
		}
	}
	return a.confirm(ctx, matched, err)
}
