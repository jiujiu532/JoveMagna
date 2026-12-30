package tags

import (
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"testing"
	"time"
)

func apply(t *testing.T, s *Store, w Work, c Change) Panel {
	t.Helper()
	p, err := s.Apply(t.Context(), w, c)
	if err != nil {
		t.Fatalf("%s: %v", c.Action, err)
	}
	if !slices.Equal(p.Labels, s.Labels(w.ID, w.Genres)) {
		t.Fatal("筛选与详情不一致")
	}
	return p
}

func TestConfirmCorrectionAndUnlink(t *testing.T) {
	dir := t.TempDir()
	calls := 0
	s := openTest(t, dir, roundTrip(func(req *http.Request) *http.Response {
		calls++
		if req.Method != http.MethodGet || req.URL.String() != echoURL || req.URL.User != nil || len(req.Header) != 1 || req.Header.Get("Accept") != "text/html" {
			t.Fatal("只应构造独立的公开作品页请求")
		}
		return fixture(echoURL, "Echo", "Romance, Completed")
	}))
	w := Work{ID: "original", Source: "示例来源", Genres: "恋爱，Action, Ongoing, Action", UpdatedAt: time.Now().UTC()}
	confirm := Change{Action: "confirm", OfficialURL: echoURL}
	preview := Change{Action: "preview", OfficialURL: echoURL}
	if _, err := s.Apply(t.Context(), w, confirm); err != ErrChanged || calls != 0 {
		t.Fatal("不可跳过预览")
	}
	p := apply(t, s, w, preview)
	if calls != 1 || p.Status != "preview" || p.OfficialTitle != "Echo" || !slices.Equal(p.Labels, []string{"恋爱", "动作", "连载中"}) {
		t.Fatalf("候选不生效: %+v", p)
	}
	for _, e := range p.Evidence {
		if e.Kind == "official" && (e.Active || e.Reason != "preview") {
			t.Fatalf("候选不能当作已核实证据: %+v", e)
		}
	}
	for _, change := range []Change{{Action: "confirm"}, {Action: "confirm", OfficialURL: nextURL}, {Action: "correct", Raw: "Completed", Label: "已完结"}} {
		if _, err := s.Apply(t.Context(), w, change); err != ErrChanged {
			t.Fatalf("越过候选核对: %+v", change)
		}
	}
	if _, err := s.Apply(t.Context(), Work{ID: "other"}, confirm); err != ErrChanged {
		t.Fatal("另一部作品不应继承候选")
	}
	apply(t, s, w, preview)
	p = apply(t, s, w, confirm)
	if p.Status != "confirmed" || calls != 1 || !slices.Equal(p.Labels, []string{"恋爱", "已完结", "动作"}) || len(p.Evidence) != 5 {
		t.Fatalf("确认必须沿用预览快照: %+v", p)
	}
	for i, reason := range []string{"", "", "duplicate", "supplement", "conflict"} {
		e := p.Evidence[i]
		if e.Reason != reason || e.Active != (reason == "" || reason == "supplement") || e.UpdatedAt.IsZero() {
			t.Fatalf("证据决策错误: %+v", e)
		}
		if i < 2 && e.Origin != echoURL || i >= 2 && (e.Origin != w.Source || e.UpdatedAt != w.UpdatedAt) {
			t.Fatalf("证据来源错误: %+v", e)
		}
	}
	if p.Evidence[0].Raw != "Romance" || p.Evidence[2].Raw != "恋爱" {
		t.Fatal("归一化不得覆盖原词")
	}
	apply(t, s, w, Change{Action: "correct", Raw: "Romance", Label: "治愈"})
	apply(t, s, w, Change{Action: "correct", Raw: "Action", Label: "冒险"})
	apply(t, s, w, Change{Action: "correct", Raw: "Completed", Label: "休刊中"})
	s = openTest(t, dir, nil)
	w.Genres = "恋爱, 动作, Ongoing"
	p = s.Panel(w)
	if !slices.Equal(p.Labels, []string{"休刊中", "冒险", "治愈"}) || p.Evidence[0].Kind != "manual" {
		t.Fatalf("重启或词形刷新冲掉纠正: %+v", p)
	}
	if _, err := s.Apply(t.Context(), w, preview); err != ErrDisabled {
		t.Fatal("停用外访后不应取页")
	}
	p = apply(t, s, w, Change{Action: "unlink"})
	if p.OfficialURL != "" || p.Status != "unmatched" || !slices.Equal(p.Labels, []string{"冒险", "恋爱", "连载中"}) {
		t.Fatalf("撤销时仅解除该官网及其专属纠正: %+v", p)
	}
	if !slices.ContainsFunc(p.Evidence, func(e Evidence) bool {
		return e.Kind == "official" && e.Raw == "Romance" && !e.Active && e.Reason == "history"
	}) {
		t.Fatal("撤销后原始证据丢失")
	}
	p = apply(t, s, w, Change{Action: "reset", Raw: "Action"})
	if !slices.Equal(p.Labels, []string{"恋爱", "动作", "连载中"}) {
		t.Fatalf("恢复原分类失败: %+v", p)
	}
}

func TestReplaceCandidateAndFailedRefresh(t *testing.T) {
	s := openTest(t, t.TempDir(), roundTrip(func(req *http.Request) *http.Response {
		if req.URL.String() == nextURL {
			return fixture(nextURL, "Second", "Fantasy")
		}
		return fixture(echoURL, "Echo", "Romance")
	}))
	w := Work{ID: "one"}
	apply(t, s, w, Change{Action: "preview", OfficialURL: echoURL})
	apply(t, s, w, Change{Action: "confirm", OfficialURL: echoURL})
	p := apply(t, s, w, Change{Action: "preview", OfficialURL: nextURL})
	if !slices.Equal(p.Labels, []string{"恋爱"}) || p.OfficialURL != nextURL || p.Status != "preview" {
		t.Fatal("预览替代候选不得先行拆除已确认关系")
	}
	p = apply(t, s, w, Change{Action: "unlink"})
	if p.OfficialURL != echoURL || p.Status != "confirmed" {
		t.Fatal("取消替代候选误删了原关系")
	}
	apply(t, s, w, Change{Action: "preview", OfficialURL: nextURL})
	p = apply(t, s, w, Change{Action: "confirm", OfficialURL: nextURL})
	if !slices.Equal(p.Labels, []string{"奇幻"}) || p.OfficialTitle != "Second" {
		t.Fatal("重新确认未更新分类")
	}
	s.client.Transport = roundTrip(func(*http.Request) *http.Response { return html(503, "") })
	if _, err := s.Apply(t.Context(), w, Change{Action: "preview", OfficialURL: echoURL}); err != ErrUnavailable || s.Panel(w).OfficialURL != nextURL {
		t.Fatal("官网不可用不得覆盖已确认信息")
	}
}

func TestInvalidInputAndWriteFailureDoNotPublish(t *testing.T) {
	dir := t.TempDir()
	s, err := Open(dir)
	if err != nil {
		t.Fatal(err)
	}
	w := Work{ID: "sample"}
	for _, c := range []Change{{}, {Action: "correct", Raw: " ", Label: "X"}, {Action: "reset"}, {Action: "correct", Raw: "X", Label: "Y,Z"}} {
		if _, err := s.Apply(t.Context(), w, c); err != ErrInvalid {
			t.Errorf("应拒绝: %+v", c)
		}
	}
	// 临时文件的父路径不是目录，可靠触发保存失败，不依赖系统权限。
	broken := filepath.Join(dir, "tags.json")
	if err := os.WriteFile(broken, []byte(`{"version":1,"works":{"sample":null}}`), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := Open(dir); err == nil {
		t.Fatal("损坏的记录不可当作空库覆盖")
	}
	s.path = filepath.Join(broken, "tags.json")
	if _, err := s.Apply(t.Context(), w, Change{Action: "correct", Raw: "New", Label: "新词"}); err == nil || len(s.Panel(w).Labels) != 0 {
		t.Fatal("写入失败不能发布内存快照")
	}
}
