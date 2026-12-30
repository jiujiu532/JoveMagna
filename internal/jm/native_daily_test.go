package jm

import (
	"encoding/json"
	"fmt"
	"net/http"
	"slices"
	"testing"
	"time"
)

// 日历样本在 SDK 的 TestDailyCalendar；站点只检查代次和状态传播。
func TestNativeDailyStaleEpoch(t *testing.T) {
	a := accountFixture(t, nil, nil)
	if checked, err := a.checkedIn(t.Context(), a.epoch); checked != nil || err != ErrIdentity {
		t.Fatal("关联前不得读取签到状态", checked, err)
	}
	old := connectAccount(t, a)
	if _, err := a.action(t.Context(), Action{Action: "unlink", Epoch: old, OperationID: "clear"}); err != nil {
		t.Fatal(err)
	}
	connectAccount(t, a)
	if checked, err := a.checkedIn(t.Context(), old); checked != nil || err != ErrIdentity {
		t.Fatal("旧代次不得读取新身份的签到状态", checked, err)
	}
}

func TestNativeDailyConfirmation(t *testing.T) {
	for _, mode := range []string{"readonly", "success", "lost", "unchanged", "unknown"} {
		t.Run(mode, func(t *testing.T) {
			writes := 0
			day := time.Now().In(time.FixedZone("UTC+8", 8*60*60)).Day()
			var checked bool
			client := accountClient(t, map[string]bool{"checkin": mode != "readonly"}, map[string]http.HandlerFunc{
				"/": func(w http.ResponseWriter, r *http.Request) { fmt.Fprint(w, `<div data-dailyid="72"></div>`) },
				"/ajax/user_daily_event": func(w http.ResponseWriter, r *http.Request) {
					if r.URL.Query().Get("daily_id") != "72" {
						t.Error("活动不符")
					}
					if mode == "unknown" {
						fmt.Fprint(w, `{"error":"unknown"}`)
						return
					}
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
					if mode == "lost" {
						w.WriteHeader(502)
						return
					}
					checked = mode == "success"
					fmt.Fprint(w, `{"status":1}`)
				},
			})
			connectAccount(t, client.native.account)
			s := client.Status(t.Context())
			if (s.CheckedIn == nil) != (mode == "unknown") || writes != 0 {
				t.Fatal("读取状态不应写入或猜测", s)
			}
			if slices.Contains(s.Capabilities, "checkin") == (mode == "readonly") {
				t.Fatal("签到白名单不符")
			}
			action := Action{Action: "checkin", Epoch: s.Epoch, OperationID: "same"}
			want, count := ErrUnknown, 1
			switch mode {
			case "success":
				want = nil
			case "readonly":
				want, count = ErrUnsupported, 0
			case "unknown":
				want, count = ErrCheckin, 0
			}
			for range 2 {
				if err := client.Action(t.Context(), action); err != want {
					t.Fatalf("%v != %v", err, want)
				}
			}
			if mode == "success" {
				action.OperationID = "other"
				if err := client.Action(t.Context(), action); err != ErrCheckin {
					t.Fatal("已签到仍可提交", err)
				}
			}
			if writes != count {
				t.Fatalf("实际提交次数 %d != %d", writes, count)
			}
		})
	}
}
