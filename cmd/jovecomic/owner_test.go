package main

import (
	"os"
	"path/filepath"
	"strings"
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

func TestOwnerInitPreflight(t *testing.T) {
	dir := t.TempDir()
	noRead := func(string) ([]byte, error) {
		t.Fatal("已有站主配置时，初始化不应读取密码")
		return nil, nil
	}
	if err := os.WriteFile(filepath.Join(dir, "owner.json"), []byte("{}"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := promptOwner(dir, false, noRead); err == nil || !strings.Contains(err.Error(), "损坏") {
		t.Fatalf("应直接报告站主配置损坏：%v", err)
	}
	if err := promptOwner(dir, true, func(string) ([]byte, error) {
		return []byte("本地合成测试重设站主密码"), nil
	}); err != nil {
		t.Fatalf("显式重设应能修复损坏的配置：%v", err)
	}
	for _, read := range []func(string) ([]byte, error){noRead, nil} {
		err := promptOwner(dir, false, read)
		if err == nil || !strings.Contains(err.Error(), "无需再初始化") || !strings.Contains(err.Error(), "可直接启动服务") {
			t.Fatalf("重复初始化应提示可直接启动：%v", err)
		}
	}
}

func TestOwnerPromptGuidance(t *testing.T) {
	dir := t.TempDir()
	for _, reset := range []bool{false, true} {
		if err := promptOwner(dir, reset, nil); err == nil || !strings.Contains(err.Error(), "交互终端") {
			t.Fatalf("无终端时不应接受密码（重设=%t）：%v", reset, err)
		}
	}
	var prompts []string
	err := promptOwner(dir, false, func(prompt string) ([]byte, error) {
		prompts = append(prompts, prompt)
		return []byte("过短"), nil
	})
	if err == nil || len(prompts) != 2 || !strings.Contains(prompts[0], "至少 12 个字符") || !strings.Contains(prompts[0], "最多 1024 字节") {
		t.Fatalf("应提示长度限制并拒绝过短密码：%v，%v", prompts, err)
	}
	for _, prompt := range prompts {
		if !strings.Contains(prompt, "本站站主密码") || !strings.Contains(prompt, "输入时不显示") {
			t.Errorf("密码用途或输入提示不完整：%s", prompt)
		}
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
