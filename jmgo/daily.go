package jmgo

import (
	"context"
	"encoding/json"
	"net/url"
	"strconv"
	"time"
)

// 与来源的 Asia/Taipei 业务日一致，不依赖本地时区。
var businessZone = time.FixedZone("UTC+8", 8*60*60)

type dailyEvent struct {
	Signed   []int  `json:"dateArray"`
	Missed   []int  `json:"dateMiss"`
	Step     *int   `json:"oldStep"`
	Error    string `json:"error"`
	id, date string
	checked  bool
}

// Python 2.7.16 的 HTML 日历只列本月日期。不能用不完整日历或试签推断「未签」。
func (e dailyEvent) today(day int) (bool, error) {
	if e.Error != "" && e.Error != "finished" {
		return false, ErrCheckin
	}
	if e.Signed == nil || e.Step == nil || *e.Step < 0 {
		return false, ErrCheckin
	}
	var days [32]bool
	for _, d := range e.Signed {
		if d < 1 || d > day || days[d] {
			return false, ErrCheckin
		}
		days[d] = true
	}
	for _, d := range e.Missed {
		if d < 1 || d >= day || days[d] {
			return false, ErrCheckin
		}
		days[d] = true
	}
	if days[day] {
		return true, nil
	}
	if e.Error == "finished" || e.Missed == nil {
		return false, ErrCheckin
	}
	for d := 1; d < day; d++ {
		if !days[d] {
			return false, ErrCheckin
		}
	}
	return false, nil
}

// 主页只用于取得本期活动编号，不缓存跨日状态。
func (a *sessionState) daily(ctx context.Context) (dailyEvent, error) {
	var e dailyEvent
	now := time.Now().In(businessZone)
	e.date = now.Format(time.DateOnly)
	doc, err := a.page(ctx, "/")
	if err != nil {
		return e, err
	}
	for _, item := range doc.Find("[data-dailyid]").EachIter() {
		id := number(item.AttrOr("data-dailyid", ""))
		if id == "" || (e.id != "" && id != e.id) {
			return e, ErrCheckin
		}
		e.id = id
	}
	if e.id == "" {
		return e, ErrCheckin
	}
	raw, err := a.request(ctx, "/ajax/user_daily_event?daily_id="+e.id, nil)
	if err != nil {
		return e, err
	}
	if json.Unmarshal(raw, &e) != nil || time.Now().In(businessZone).Format(time.DateOnly) != e.date {
		return e, ErrCheckin
	}
	e.checked, err = e.today(now.Day())
	return e, err
}

// CheckedIn 只读取今日签到状态；活动或日历不明时返回 nil 和 ErrCheckin。
func (s *Session) CheckedIn(ctx context.Context) (*bool, error) {
	a, err := s.begin(ctx, "")
	if err != nil {
		return nil, err
	}
	defer a.unlock()
	e, err := a.daily(ctx)
	if err != nil {
		return nil, err
	}
	return &e.checked, nil
}

// Checkin 只在今日明确未签时提交一次，并复核身份、活动和业务日期。
func (s *Session) Checkin(ctx context.Context) error {
	a, err := s.begin(ctx, "checkin")
	if err != nil {
		return err
	}
	defer a.unlock()
	before, err := a.daily(ctx)
	if err == ErrIdentity || err == context.Canceled || err == context.DeadlineExceeded {
		return err
	}
	if err != nil || before.checked {
		return ErrCheckin
	}
	form := url.Values{"daily_id": {before.id}, "oldStep": {strconv.Itoa(*before.Step)}}
	var ack struct {
		Status *int   `json:"status"`
		Error  string `json:"error"`
	}
	if err := a.submit(ctx, "/ajax/user_daily_sign", form, &ack); err != nil {
		return err
	}
	if ack.Error == "finished" {
		return ErrCheckin
	}
	if ack.Status == nil || *ack.Status != 1 || ack.Error != "" {
		return ErrUnknown
	}
	after, err := a.daily(ctx)
	return a.confirm(ctx, before.id == after.id && before.date == after.date && after.checked, err)
}
