package tags

import (
	"fmt"
	"net/http"
	"slices"
	"testing"
)

// 人工标注的合成样本，只检验关联门槛与词表；分母为零不报告成 100%。
func TestOfflineLabeledSamples(t *testing.T) {
	samples := []struct {
		name, genres, official string
		status                 int
		confirmable, confirm   bool
		want                   []string
	}{
		{"跨语种别名：回声 → Echo", "戀愛", "Romance", 200, true, true, []string{"恋爱"}},
		{"同名异作：另一部 Echo", "Comedy", "Romance", 200, false, false, []string{"喜剧"}},
		{"普通版：Echo", "", "Romance", 200, true, true, []string{"恋爱"}},
		{"Raw 版：Echo Raw 待核", "Drama", "Romance", 200, true, false, []string{"剧情"}},
		{"续作：Echo II", "Action", "Romance", 200, false, false, []string{"动作"}},
		{"官方作品缺失", "", "", 404, false, false, nil},
		{"官网暂时不可用", "Sci-Fi", "", 503, false, false, []string{"科幻"}},
		{"冲突和补充", "Ongoing,FANTASY", "Completed, Romance", 200, true, true, []string{"已完结", "恋爱", "奇幻"}},
		{"官网无标签", "未知原词", "", 200, true, true, []string{"未知原词"}},
		{"来源改名：旧名 → 回声", "愛情", "Romance", 200, true, true, []string{"恋爱"}},
	}
	var autoOK, autoTotal, eligible, confirmed, pending, unmatched, empty int
	var correct, assigned, expected int
	var response *http.Response
	s := openTest(t, t.TempDir(), roundTrip(func(*http.Request) *http.Response { return response }))
	for i, sample := range samples {
		w := Work{ID: fmt.Sprintf("work-%d", i), Source: "样本来源", Genres: sample.genres}
		response = fixture(echoURL, "Echo", sample.official)
		response.StatusCode = sample.status
		_, err := s.Apply(t.Context(), w, Change{Action: "preview", OfficialURL: echoURL})
		if (err == nil) != (sample.status == 200) {
			t.Fatalf("%s: %v", sample.name, err)
		}
		p := s.Panel(w)
		if p.Status == "confirmed" {
			autoTotal++
			if sample.confirmable {
				autoOK++
			}
		}
		if sample.confirmable {
			eligible++
		}
		if sample.confirm {
			p = apply(t, s, w, Change{Action: "confirm", OfficialURL: echoURL})
		}
		switch p.Status {
		case "confirmed":
			if !sample.confirmable || p.OfficialTitle != "Echo" || p.OfficialURL != echoURL {
				t.Fatalf("误关联：%s", sample.name)
			}
			confirmed++
		case "preview":
			pending++
		case "missing", "unavailable":
			if (p.Status == "missing") != (sample.status == 404) {
				t.Fatalf("官网缺失与暂时失败不可混淆：%s", sample.name)
			}
			unmatched++
		default:
			t.Fatalf("意外状态：%s: %s", sample.name, p.Status)
		}
		if len(p.Labels) == 0 {
			empty++
		}
		assigned += len(p.Labels)
		expected += len(sample.want)
		for _, label := range p.Labels {
			if slices.Contains(sample.want, label) {
				correct++
			}
		}
		if !slices.Equal(p.Labels, sample.want) {
			t.Errorf("%s: 想要 %v，得到 %v", sample.name, sample.want, p.Labels)
		}
	}
	t.Logf("离线合成样本 n=%d；自动关联准确率 %d/%d（无自动关联数据）；确认覆盖 %d/%d；待核 %d，未匹配 %d；标签准确率 %d/%d，漏标 %d/%d，无标签作品 %d/%d",
		len(samples), autoOK, autoTotal, confirmed, eligible, pending, unmatched, correct, assigned, expected-correct, expected, empty, len(samples))
	if autoTotal != 0 || confirmed != 5 || eligible != 6 || pending != 3 || unmatched != 2 || empty != 1 || correct != assigned || correct != expected {
		t.Fatal("合成样本统计偏离预期")
	}
}
