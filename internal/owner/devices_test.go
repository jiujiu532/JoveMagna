package owner

import (
	"bytes"
	"crypto/rand"
	"encoding/json"
	"sync"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"
)

func testOwner(t *testing.T) (*Manager, []byte) {
	t.Helper()
	dir := t.TempDir()
	password := []byte(rand.Text())
	if err := Initialize(dir, password, false); err != nil {
		t.Fatal(err)
	}
	return openConfigured(t, dir), password
}

func loginDevice(t *testing.T, m *Manager, password []byte, agent string) (string, Device, <-chan struct{}) {
	t.Helper()
	token, err := m.Login(password, agent)
	if err != nil {
		t.Fatal(err)
	}
	d, done, ok := m.Lookup(token)
	if !ok || done == nil || d.ID == "" || d.Name == "" || d.ExpiresAt.Sub(d.CreatedAt) != sessionTTL {
		t.Fatal("登录未返回有效的设备信息和失效通知")
	}
	t.Cleanup(func() { m.Revoke(d.ID) })
	return token, d, done
}

func checkDone(t *testing.T, done <-chan struct{}, closed bool) {
	t.Helper()
	select {
	case <-done:
		if !closed {
			t.Fatal("有效设备提前收到失效通知")
		}
	default:
		if closed {
			t.Fatal("已失效设备未通知在线请求结束")
		}
	}
}

func TestDeviceIsolation(t *testing.T) {
	m, password := testOwner(t)
	agent := "Windows " + rand.Text()
	one, first, firstDone := loginDevice(t, m, password, agent)
	two, second, secondDone := loginDevice(t, m, password, "Android")
	devices := m.Devices()
	if one == two || first.ID == second.ID || len(devices) != 2 || devices[0] != second || devices[1] != first {
		t.Fatal("登录应分别建立设备，按最新登录在前列出")
	}
	if _, _, ok := m.Lookup(first.ID); ok || m.Revoke(one) {
		t.Fatal("设备 ID 与登录值不能互换")
	}
	raw, err := json.Marshal(first)
	if err != nil || bytes.Contains(raw, []byte(one)) || bytes.Contains(raw, []byte(agent)) {
		t.Fatal("公开设备信息不应包含登录值或原始客户端标识")
	}
	var fields map[string]json.RawMessage
	if err := json.Unmarshal(raw, &fields); err != nil || len(fields) != 4 ||
		fields["id"] == nil || fields["name"] == nil || fields["created_at"] == nil || fields["expires_at"] == nil {
		t.Fatal("设备 JSON 契约不符")
	}
	devices[0].ID = ""
	checkDone(t, firstDone, false)
	if !m.Revoke(first.ID) || m.Revoke(first.ID) {
		t.Fatal("设备只能成功撤销一次")
	}
	checkDone(t, firstDone, true)
	checkDone(t, secondDone, false)
	if _, _, ok := m.Lookup(one); ok {
		t.Fatal("已撤销的设备仍有效")
	}
	if d, _, ok := m.Lookup(two); !ok || d != second || len(m.Devices()) != 1 {
		t.Fatal("单设备撤销或修改快照不应影响另一设备")
	}
}

func TestExpirationNotifiesWithoutPolling(t *testing.T) {
	m, password := testOwner(t)
	synctest.Test(t, func(t *testing.T) {
		one, _, firstDone := loginDevice(t, m, password, "")
		time.Sleep(sessionTTL / 2)
		_, _, secondDone := loginDevice(t, m, password, "")
		checkDone(t, firstDone, false)
		time.Sleep(sessionTTL / 2)
		synctest.Wait()
		checkDone(t, firstDone, true)
		checkDone(t, secondDone, false)
		if _, _, ok := m.Lookup(one); ok || len(m.Devices()) != 1 {
			t.Fatal("到期边界仍保留过期设备")
		}
	})
}

func TestReLoginAtDeviceLimit(t *testing.T) {
	m := &Manager{}
	oldest := m.startSession("", "")
	for range maxDevices - 1 {
		m.startSession("", "")
	}
	previous := m.Devices()[0]
	m.startSession("", previous.ID)
	if _, _, ok := m.Lookup(oldest); !ok || len(m.Devices()) != maxDevices || m.Revoke(previous.ID) {
		t.Fatal("同一浏览器重新登录应只替换自己的记录")
	}
}

func TestDeviceCapacityAndConcurrentRevoke(t *testing.T) {
	m, password := testOwner(t)
	oldest, _, oldDone := loginDevice(t, m, password, "")
	// 直接测试设备容量，避免重复计算与此用例无关的慢散列。
	for range maxDevices - 1 {
		m.startSession("", "")
	}
	defer func() {
		for _, d := range m.Devices() {
			m.Revoke(d.ID)
		}
	}()
	checkDone(t, oldDone, false)
	token, newest, done := loginDevice(t, m, password, "")
	checkDone(t, oldDone, true)
	if _, _, ok := m.Lookup(oldest); ok || len(m.Devices()) != maxDevices {
		t.Fatal("达到容量时应仅淘汰最早登录的设备")
	}
	var wg sync.WaitGroup
	var revoked atomic.Int32
	for range 12 {
		wg.Go(func() {
			m.Lookup(token)
			m.Devices()
			if m.Revoke(newest.ID) {
				revoked.Add(1)
			}
		})
	}
	wg.Wait()
	if revoked.Load() != 1 || len(m.Devices()) != maxDevices-1 {
		t.Fatal("并发撤销不应重复生效或影响其他设备")
	}
	checkDone(t, done, true)
}
