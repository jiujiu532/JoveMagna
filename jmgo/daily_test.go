package jmgo

import (
	"encoding/json"
	"fmt"
	"net/http"
	"testing"
	"testing/synctest"
	"time"
)

func TestDailyCalendar(t *testing.T) {
	for _, tc := range []struct {
		raw         string
		want, known bool
	}{
		{`{"dateArray":[1,3],"dateMiss":[2],"oldStep":1}`, false, true},
		{`{"dateArray":[4],"error":"finished","oldStep":2}`, true, true},
		{`{"dateArray":[1],"oldStep":1}`, false, false},
		{`{"dateArray":[1],"dateMiss":[3],"oldStep":1}`, false, false},
		{`{"dateArray":[1,2],"dateMiss":[2,3],"oldStep":1}`, false, false},
		{`{"dateArray":[1,2,3],"dateMiss":[],"oldStep":1,"error":"finished"}`, false, false},
		{`{"dateArray":[1,2,3,4,5],"oldStep":1}`, false, false},
	} {
		var e dailyEvent
		if err := json.Unmarshal([]byte(tc.raw), &e); err != nil {
			t.Fatal(err)
		}
		if got, err := e.today(4); got != tc.want || (err == nil) != tc.known {
			t.Errorf("%s => %v, %v", tc.raw, got, err)
		}
	}
}

func TestSessionDailyMidnight(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		// 虚拟时钟从 UTC 零点开始，提交时恰好跨越 UTC+8 的业务日边界。
		time.Sleep(16*time.Hour - time.Second)
		writes := 0
		c := accountFixture(t, []string{"checkin"}, map[string]http.HandlerFunc{
			"/": func(w http.ResponseWriter, _ *http.Request) { fmt.Fprint(w, `<div data-dailyid="72"></div>`) },
			"/ajax/user_daily_event": func(w http.ResponseWriter, _ *http.Request) {
				if writes == 0 {
					fmt.Fprint(w, `{"dateArray":[],"dateMiss":[],"oldStep":0}`)
				} else {
					fmt.Fprint(w, `{"dateArray":[2],"dateMiss":[1],"oldStep":1}`)
				}
			},
			"/ajax/user_daily_sign": func(w http.ResponseWriter, _ *http.Request) {
				writes++
				time.Sleep(time.Second)
				fmt.Fprint(w, `{"status":1}`)
			},
		})
		s := loginFixture(t, c)
		if err := s.Checkin(t.Context()); err != ErrUnknown || writes != 1 {
			t.Fatal("次日签到不能证明前一天成功", err, writes)
		}
	})
}

func TestSessionDailyConfirmation(t *testing.T) {
	for _, mode := range []string{"readonly", "success", "lost", "unchanged", "unknown", "changed", "conflict", "finished"} {
		t.Run(mode, func(t *testing.T) {
			ctx := t.Context()
			writes := 0
			id := "72"
			checked := false
			allow := []string{"checkin"}
			if mode == "readonly" {
				allow = nil
			}
			c := accountFixture(t, allow, map[string]http.HandlerFunc{
				"/": func(w http.ResponseWriter, _ *http.Request) {
					fmt.Fprintf(w, `<div data-dailyid="%s"></div>`, id)
					if mode == "conflict" {
						fmt.Fprint(w, `<div data-dailyid="73"></div>`)
					}
				},
				"/ajax/user_daily_event": func(w http.ResponseWriter, r *http.Request) {
					if r.URL.Query().Get("daily_id") != id {
						t.Error("活动不符")
					}
					if mode == "unknown" {
						fmt.Fprint(w, `{"error":"unknown"}`)
						return
					}
					day := time.Now().In(time.FixedZone("UTC+8", 8*60*60)).Day()
					missed, signed := []int{}, []int{}
					for i := 1; i < day; i++ {
						missed = append(missed, i)
					}
					if checked {
						signed = append(signed, day)
					}
					_ = json.NewEncoder(w).Encode(map[string]any{"dateArray": signed, "dateMiss": missed, "oldStep": 2})
				},
				"/ajax/user_daily_sign": func(w http.ResponseWriter, r *http.Request) {
					writes++
					if r.PostForm.Get("daily_id") != "72" || r.PostForm.Get("oldStep") != "2" {
						t.Error("未复用已核对的活动和进度")
					}
					switch mode {
					case "lost":
						w.WriteHeader(502)
						return
					case "finished":
						fmt.Fprint(w, `{"error":"finished"}`)
						return
					case "changed":
						id = "73"
					}
					checked = mode == "success" || mode == "changed"
					fmt.Fprint(w, `{"status":1}`)
				},
			})
			s := loginFixture(t, c)
			value, err := s.CheckedIn(ctx)
			unknown := mode == "unknown" || mode == "conflict"
			if unknown && (value != nil || err != ErrCheckin) || !unknown && (value == nil || *value || err != nil) || writes != 0 {
				t.Fatal("读取状态不应写入或猜测", value, err)
			}
			want, count := ErrUnknown, 1
			switch mode {
			case "success":
				want = nil
			case "readonly":
				want, count = ErrUnsupported, 0
			case "unknown", "conflict":
				want, count = ErrCheckin, 0
			case "finished":
				want = ErrCheckin
			}
			if err := s.Checkin(ctx); err != want {
				t.Fatalf("%v != %v", err, want)
			}
			if mode == "success" {
				if value, err := s.CheckedIn(ctx); err != nil || value == nil || !*value || s.Checkin(ctx) != ErrCheckin {
					t.Fatal("已签到仍可提交", err)
				}
			}
			if writes != count {
				t.Fatalf("实际提交次数 %d != %d", writes, count)
			}
		})
	}
}
