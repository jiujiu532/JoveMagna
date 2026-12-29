package main

import (
	"testing"

	"jovecomic/internal/owner"
)

func TestOwnerSetup(t *testing.T) {
	dir := t.TempDir()
	prompt := func(a, b string) func(string) ([]byte, error) {
		return func(string) ([]byte, error) {
			v := a
			a = b
			return []byte(v), nil
		}
	}
	const first = "本地合成测试用例一号密码"
	const second = "本地合成测试用例二号密码"
	if promptOwner(dir, false, prompt(first, second)) == nil {
		t.Fatal("两次输入不一致时不应初始化")
	}
	if err := promptOwner(dir, false, prompt(first, first)); err != nil {
		t.Fatal(err)
	}
	if err := promptOwner(dir, true, prompt(second, second)); err != nil {
		t.Fatal(err)
	}
	account, err := owner.Open(dir)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := account.Login([]byte(second), "test"); err != nil {
		t.Fatal(err)
	}
}

func TestTransportConfig(t *testing.T) {
	for _, tc := range []struct {
		host, cert, key string
		proxy, ok       bool
	}{
		{"127.0.0.1", "", "", false, true}, {"::1", "", "", true, true}, {"localhost", "", "", false, true},
		{"0.0.0.0", "", "", false, false}, {"0.0.0.0", "", "", true, false}, {"::", "cert", "key", false, true},
		{"127.0.0.1", "cert", "key", true, false}, {"localhost", "cert", "", false, false},
	} {
		if got := validateTransport(tc.host, tc.cert, tc.key, tc.proxy) == nil; got != tc.ok {
			t.Errorf("配置结果错误：%+v", tc)
		}
	}
}
