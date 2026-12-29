package jmgo

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"strings"
	"testing"
)

func accountRow(cid, user, text, child string) string {
	return fmt.Sprintf(`<div class="timeline" data-cid="{%s}">
	<div class="timeline-left"><a href="/user/%s"></a></div><span class="timeline-username">显示名</span>
	<div class="timeline-content">%s</div><div class="timeline-ft"><a href="/album/12/title"></a></div>%s</div>`, cid, user, text, child)
}

func TestSessionCommentAndReply(t *testing.T) {
	ctx := t.Context()
	writes := 0
	routes := map[string]http.HandlerFunc{
		"/album/12/": func(w http.ResponseWriter, _ *http.Request) { fmt.Fprint(w, accountBook) },
		"/ajax/album_pagination": func(w http.ResponseWriter, r *http.Request) {
			if r.PostForm.Get("video_id") != "12" || r.PostForm.Get("page") != "1" || r.PostForm.Get("series") != "1" || r.PostForm.Get("with_ad_wcm") != "1" {
				t.Error("不是指定作品的首屏")
			}
			http.SetCookie(w, &http.Cookie{Name: "AVS", Value: "different-session", Path: "/"})
			rows := []string{}
			switch writes {
			case 1:
				rows = append(rows, accountRow("7", "reader", "甲<br>乙", ""))
			case 2:
				child := strings.Replace(accountRow("8", "reader", "回复", ""), "/album/12/", "/photo/25/", 1)
				rows = append(rows, accountRow("7", "reader", "甲<br>乙", child))
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"message": rows})
		},
		"/ajax/album_comment": func(w http.ResponseWriter, r *http.Request) {
			writes++
			f := r.PostForm
			if f.Get("video_id") != "12" || !f.Has("originator") || f.Get("originator") != "" {
				t.Error("目标作品错误")
			}
			if writes == 1 {
				if f.Get("status") != "true" || f.Get("comment") != "甲\n乙" || f.Has("comment_id") {
					t.Error("评论表单错误")
				}
				fmt.Fprint(w, `{"err":false,"cid":"7"}`)
			} else {
				if f.Get("comment_id") != "7" || f.Has("status") || f.Get("is_reply") != "1" || f.Get("forum_subject") != "1" || f.Get("comment") != "回复" {
					t.Error("回复表单错误")
				}
				fmt.Fprint(w, `{"err":false,"cid":8}`)
			}
		},
	}
	c := accountFixture(t, []string{"comment", "reply"}, routes)
	if rows, err := c.Comments(ctx, "12"); err != nil || rows == nil || len(rows) != 0 {
		t.Fatal("未登录时未正确识别空评论", err)
	}
	s := loginFixture(t, c)
	if err := s.PostComment(ctx, "12", "回复", "99"); err != ErrRejected || writes != 0 {
		t.Fatal("不能回复未核实的目标", err)
	}
	if err := s.PostComment(ctx, "0012", " 甲\n乙 ", ""); err != nil {
		t.Fatal(err)
	}
	if err := s.PostComment(ctx, "12", "回复", "7"); err != nil {
		t.Fatal(err)
	}
	comments, err := c.Comments(ctx, "12")
	if err != nil || writes != 2 || len(comments) != 2 || comments[0].Text != "甲\n乙" || comments[1].Text != "回复" || comments[1].ID != "8" || comments[1].ReplyDisabled {
		t.Fatal(comments, err)
	}
}

func TestSessionCommentNeedsReceiptAndOwner(t *testing.T) {
	for _, tc := range []struct{ name, ack, user string }{
		{"缺编号", `{"err":false}`, "reader"},
		{"仅同名", `{"err":false,"cid":"7"}`, "other"},
		{"账号路径不能被截断", `{"err":false,"cid":"7"}`, "reader%2Fother"},
		{"编号不符", `{"err":false,"cid":"8"}`, "reader"},
		{"内容截断", `{"err":false,"cid":`, "reader"},
		{"已有编号", `{"err":false,"cid":"7"}`, "reader"},
		{"中断", "", "reader"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			writes := 0
			c := accountFixture(t, []string{"comment"}, map[string]http.HandlerFunc{
				"/album/12/": func(w http.ResponseWriter, _ *http.Request) { fmt.Fprint(w, accountBook) },
				"/ajax/album_pagination": func(w http.ResponseWriter, _ *http.Request) {
					row := ""
					if writes > 0 || tc.name == "已有编号" {
						row = accountRow("7", tc.user, "原文", "")
					}
					_ = json.NewEncoder(w).Encode(map[string]string{"code": row})
				},
				"/ajax/album_comment": func(w http.ResponseWriter, _ *http.Request) {
					writes++
					fmt.Fprint(w, tc.ack)
				},
			})
			if tc.name == "中断" {
				base := c.web.Transport
				c.web.Transport = accountTransport(func(r *http.Request) (*http.Response, error) {
					if r.URL.Path == "/ajax/album_comment" {
						writes++
						r.Body.Close()
						return nil, errors.New("synthetic-private")
					}
					return base.RoundTrip(r)
				})
			}
			s := loginFixture(t, c)
			if err := s.PostComment(t.Context(), "12", "原文", "7"); err != ErrUnsupported {
				t.Fatal("评论权限不能用于回复", err)
			}
			if err := s.PostComment(t.Context(), "12", "原文", ""); err != ErrUnknown || writes != 1 {
				t.Fatal("不能确认本人新评论时不能成功或重发", err, writes)
			}
		})
	}
}

func TestSessionCommentWithoutAlbumCannotReply(t *testing.T) {
	c := accountFixture(t, []string{"reply"}, map[string]http.HandlerFunc{
		"/album/12/": func(w http.ResponseWriter, _ *http.Request) { fmt.Fprint(w, accountBook) },
		"/ajax/album_pagination": func(w http.ResponseWriter, _ *http.Request) {
			_ = json.NewEncoder(w).Encode(map[string]string{"code": `<div class="timeline" data-cid="{5}"><span class="timeline-username">读者</span>
			<div class="timeline-content">可读<div class="timeline-ft"><a href="/album/12/title"></a></div></div></div>`})
		},
	})
	comments, err := c.Comments(t.Context(), "12")
	if err != nil || len(comments) != 1 || !comments[0].ReplyDisabled {
		t.Fatal("正文里的作品链接不能证明归属", comments, err)
	}
	s := loginFixture(t, c)
	if err := s.PostComment(t.Context(), "12", "回复", "5"); err != ErrRejected {
		t.Fatal("未确认归属的评论仍可回复", err)
	}
}

func TestCommentsUnknown(t *testing.T) {
	row := accountRow("1", "reader", "正文", "")
	for _, data := range []string{`{}`, `{"message":null}`, `{"message":[null]}`, `{"err":true,"code":""}`, `{"code":"unexpected"}`,
		row + row, strings.Replace(row, "/album/12/", "/album/13/", 1), strings.Replace(row, "/album/12/", "https://else.invalid/album/12/", 1)} {
		c := accountFixture(t, nil, map[string]http.HandlerFunc{
			"/ajax/album_pagination": func(w http.ResponseWriter, _ *http.Request) {
				if strings.HasPrefix(data, "<") {
					_ = json.NewEncoder(w).Encode(map[string]string{"code": data})
				} else {
					fmt.Fprint(w, data)
				}
			},
		})
		if rows, err := c.Comments(t.Context(), "12"); err != ErrUnavailable || rows != nil {
			t.Fatal("缺证据或归属冲突的响应不应被当作空评论", err)
		}
	}
}
