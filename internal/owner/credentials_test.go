package owner

import (
	"bytes"
	"crypto/rand"
	"crypto/sha256"
	"encoding/json"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"testing"
)

func openConfigured(t *testing.T, dir string) *Manager {
	t.Helper()
	m, err := Open(dir)
	if err != nil || !m.Configured() {
		t.Fatalf("读取已初始化记录失败：%v", err)
	}
	return m
}

func TestInitializeAndRestart(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "data")
	m, err := Open(dir)
	if err != nil || m == nil || m.Configured() || len(m.Devices()) != 0 {
		t.Fatalf("缺少记录时应返回未初始化状态：%v", err)
	}
	password := []byte(strings.Repeat("测", 11) + "试")
	if token, err := m.Login(password, ""); err == nil || token != "" {
		t.Fatal("未初始化时不应建立登录状态")
	}
	for _, invalid := range []string{"", strings.Repeat("测", 11), strings.Repeat("a", 1025), strings.Repeat(" ", 12), string(password) + "\x00", string(password) + "\xff"} {
		if err := Initialize(dir, []byte(invalid), false); err == nil {
			t.Fatal("接受了无效密码")
		}
	}
	if err := Initialize(dir, password, false); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(dir, ownerFile)
	info, err := os.Stat(path)
	if err != nil || (runtime.GOOS != "windows" && info.Mode().Perm() != 0o600) {
		t.Fatalf("站主配置文件权限不正确：%v", err)
	}
	raw, err := os.ReadFile(path)
	if err != nil || bytes.Contains(raw, password) {
		t.Fatal("站主配置无法读取或包含明文密码")
	}
	m = openConfigured(t, dir)
	other := []byte(rand.Text())
	if token, err := m.Login(other, ""); err == nil || token != "" || strings.Contains(err.Error(), string(other)) {
		t.Fatal("密码不匹配时应拒绝登录且不回显输入")
	}
	token, _, _ := loginDevice(t, m, password, "")
	restarted := openConfigured(t, dir)
	if _, _, ok := restarted.Lookup(token); ok || len(restarted.Devices()) != 0 {
		t.Fatal("重新打开后不应保留在线设备")
	}
	loginDevice(t, restarted, password, "")
	if err := Initialize(dir, other, true); err != nil {
		t.Fatal(err)
	}
	reset := openConfigured(t, dir)
	if bytes.Equal(reset.record.Salt, m.record.Salt) {
		t.Fatal("重设后应更换随机盐")
	}
	if _, err := reset.Login(password, ""); err == nil {
		t.Fatal("重设后不应再接受旧密码")
	}
	loginDevice(t, reset, other, "")
}

func TestInitializeNeverOverwrites(t *testing.T) {
	dir := t.TempDir()
	passwords := [2][]byte{[]byte(rand.Text()), []byte(rand.Text())}
	var results [2]error
	var wg sync.WaitGroup
	for i := range passwords {
		wg.Go(func() { results[i] = Initialize(dir, passwords[i], false) })
	}
	wg.Wait()
	if (results[0] == nil) == (results[1] == nil) {
		t.Fatal("并发初始化应且仅应有一次成功")
	}
	entries, err := os.ReadDir(dir)
	if err != nil || len(entries) != 1 || entries[0].Name() != ownerFile {
		t.Fatal("应只留下一个独立的站主文件")
	}
	for i, err := range results {
		if err == nil {
			loginDevice(t, openConfigured(t, dir), passwords[i], "")
		}
	}
}

func TestDamagedRecordRequiresReset(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, ownerFile)
	valid := passwordRecord{Algorithm: algorithm, Iterations: iterations, Salt: make([]byte, saltSize), Hash: make([]byte, sha256.Size)}
	bad := [][]byte{nil, []byte("{"), []byte("null"), []byte("{}")}
	for _, mutate := range []func(*passwordRecord){
		func(r *passwordRecord) { r.Algorithm = "unknown" },
		func(r *passwordRecord) { r.Iterations = 1 },
		func(r *passwordRecord) { r.Salt = r.Salt[:1] },
		func(r *passwordRecord) { r.Hash = r.Hash[:1] },
	} {
		r := valid
		mutate(&r)
		raw, err := json.Marshal(r)
		if err != nil {
			t.Fatal(err)
		}
		bad = append(bad, raw)
	}
	raw, err := json.Marshal(valid)
	if err != nil {
		t.Fatal(err)
	}
	bad = append(bad, append(raw, bytes.Repeat([]byte(" "), maxRecordSize)...))
	for i, data := range bad {
		if err := os.WriteFile(path, data, 0o600); err != nil {
			t.Fatal(err)
		}
		if m, err := Open(dir); err == nil || m.Configured() {
			t.Fatalf("损坏记录 %d 未被拒绝", i)
		}
	}
	password := []byte(rand.Text())
	if err := Initialize(dir, password, false); err == nil {
		t.Fatal("初始化不能覆盖损坏记录")
	}
	if err := Initialize(dir, password, true); err != nil {
		t.Fatal(err)
	}
	loginDevice(t, openConfigured(t, dir), password, "")
}
