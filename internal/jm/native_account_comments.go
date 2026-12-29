package jm

import "context"

// 公开评论不传递账号。即使本人会话过期，仍可读取允许展示的评论。
func (n *nativeAccount) comments(ctx context.Context, id string) ([]Comment, error) {
	rows, err := n.sdk.Comments(ctx, id)
	if err != nil {
		return nil, nativeError(err)
	}
	out := make([]Comment, len(rows))
	for i, row := range rows {
		out[i] = Comment{ID: row.ID, Author: row.Author, Text: row.Text, ReplyDisabled: row.ReplyDisabled}
	}
	return out, nil
}
