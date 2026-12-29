package jm

import (
	"encoding/json"
	"fmt"
	"net/http"
	"sync"
	"testing"
)

func accountRow(cid, user, text, child string) string {
	return fmt.Sprintf(`<div class="timeline" data-cid="{%s}">
	<div class="timeline-left"><a href="/user/%s"></a></div><span class="timeline-username">显示名</span>
	<div class="timeline-content">%s</div><div class="timeline-ft"><a href="/album/12/title"></a></div>%s</div>`, cid, user, text, child)
}

func TestNativeAccountCommentAndReply(t *testing.T) {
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
				rows = append(rows, accountRow("7", "reader", "甲<br>乙", accountRow("8", "reader", "回复", "")))
			}
			json.NewEncoder(w).Encode(map[string]any{"message": rows})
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
	n := accountFixture(t, map[string]bool{"comment": true, "reply": true}, routes)
	e := connectAccount(t, n)
	if _, err := n.action(ctx, Action{Action: "reply", ReplyTo: "99", ID: "12", Text: "回复", Epoch: e, OperationID: "missing"}); err != ErrRejected || writes != 0 {
		t.Fatal("不能回复未核实的目标")
	}
	for _, a := range []Action{
		{Action: "comment", ID: "12", Text: "甲\n乙", Epoch: e, OperationID: "post"},
		{Action: "reply", ReplyTo: "7", ID: "12", Text: "回复", Epoch: e, OperationID: "reply"},
	} {
		if next, err := n.action(ctx, a); err != nil || next != e {
			t.Fatal(a.Action, err)
		}
	}
	comments, err := n.comments(ctx, "12")
	if err != nil || writes != 2 || len(comments) != 2 || comments[0].Text != "甲\n乙" || comments[1].Text != "回复" || comments[1].ID != "8" {
		t.Fatal(comments, err)
	}
}

func TestNativeAccountCommentNeedsReceiptAndOwner(t *testing.T) {
	for _, tc := range []struct{ name, ack, user string }{
		{"缺编号", `{"err":false}`, "reader"},
		{"仅同名", `{"err":false,"cid":"7"}`, "other"},
		{"账号路径不能被截断", `{"err":false,"cid":"7"}`, "reader%2Fother"},
		{"编号不符", `{"err":false,"cid":"8"}`, "reader"},
		{"内容截断", `{"err":false,"cid":`, "reader"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			writes := 0
			n := accountFixture(t, map[string]bool{"comment": true}, map[string]http.HandlerFunc{
				"/album/12/": func(w http.ResponseWriter, _ *http.Request) { fmt.Fprint(w, accountBook) },
				"/ajax/album_pagination": func(w http.ResponseWriter, _ *http.Request) {
					row := ""
					if writes > 0 {
						row = accountRow("7", tc.user, "原文", "")
					}
					json.NewEncoder(w).Encode(map[string]string{"code": row})
				},
				"/ajax/album_comment": func(w http.ResponseWriter, _ *http.Request) {
					writes++
					fmt.Fprint(w, tc.ack)
				},
			})
			e := connectAccount(t, n)
			_, err := n.action(t.Context(), Action{Action: "comment", ID: "12", Text: "原文", Epoch: e, OperationID: "once"})
			if err != ErrUnknown || writes != 1 {
				t.Fatal("不能确认本人新评论时不能成功或重发", err, writes)
			}
		})
	}
}

func TestNativeAccountCommentWithoutAlbumCannotReply(t *testing.T) {
	n := accountFixture(t, nil, map[string]http.HandlerFunc{
		"/ajax/album_pagination": func(w http.ResponseWriter, _ *http.Request) {
			json.NewEncoder(w).Encode(map[string]string{"code": `<div class="timeline" data-cid="{5}"><span class="timeline-username">读者</span><div class="timeline-content">可读</div></div>`})
		},
	})
	comments, err := n.comments(t.Context(), "12")
	if err != nil || len(comments) != 1 || !comments[0].ReplyDisabled {
		t.Fatal("未证明归属时应仅展示", comments, err)
	}
}

func TestNativeAccountUnknownComments(t *testing.T) {
	for _, data := range []string{`{}`, `{"message":null}`, `{"message":[null]}`, `{"err":true,"code":""}`, `{"code":"unexpected"}`} {
		n := accountFixture(t, nil, map[string]http.HandlerFunc{
			"/ajax/album_pagination": func(w http.ResponseWriter, _ *http.Request) { fmt.Fprint(w, data) },
		})
		if rows, err := n.comments(t.Context(), "12"); err != ErrUnavailable || rows != nil {
			t.Fatal("缺证据的响应不应被当作空评论")
		}
	}
}

func TestNativeAccountConcurrentUnlink(t *testing.T) {
	ctx := t.Context()
	n := accountFixture(t, nil, map[string]http.HandlerFunc{
		"/album/12/": func(w http.ResponseWriter, _ *http.Request) {
			fmt.Fprint(w, accountBook+`<a id="album_favorite_12" class="btn-primary"></a>`)
		},
		"/ajax/album_pagination": func(w http.ResponseWriter, _ *http.Request) {
			json.NewEncoder(w).Encode(map[string]string{"code": accountRow("1", "public", "公开", "")})
		},
	})
	e := connectAccount(t, n)
	var wg sync.WaitGroup
	for range 8 {
		wg.Go(func() {
			if rows, err := n.comments(ctx, "12"); err != nil || len(rows) != 1 || rows[0].Text != "公开" {
				t.Error("断开不应影响公开评论", err)
			}
			if value, epoch := n.albumState(ctx, "12"); value != nil && (!*value || epoch != e) {
				t.Error("收藏状态串代")
			}
		})
	}
	next, err := n.action(ctx, Action{Action: "unlink", Epoch: e, OperationID: "disconnect"})
	wg.Wait()
	if err != nil || next == e {
		t.Fatal("断开失败", err)
	}
	if value, _ := n.albumState(ctx, "12"); value != nil {
		t.Fatal("断开后仍能读取收藏状态")
	}
	if s, err := n.status(ctx); err != nil || s.State != "unlinked" || s.Account != "" || len(s.Capabilities) != 0 {
		t.Fatal("断开后仍保留关联", s, err)
	}
}
