package main

import (
	"bytes"
	"errors"
	"fmt"
	"os"

	"golang.org/x/term"
	"jovecomic/internal/owner"
)

// 密码只从部署者的交互终端读取，不接受参数、管道或环境变量。
func setupOwner(dir string, reset bool) error {
	fd := int(os.Stdin.Fd())
	if !term.IsTerminal(fd) {
		return errors.New("请在服务器交互终端中运行站主配置命令")
	}
	if reset {
		fmt.Fprintln(os.Stderr, "重设前请先停止服务，重启后所有设备须重新登录。")
	}
	return promptOwner(dir, reset, func(prompt string) ([]byte, error) {
		fmt.Fprint(os.Stderr, prompt)
		password, err := term.ReadPassword(fd)
		fmt.Fprintln(os.Stderr)
		return password, err
	})
}

func promptOwner(dir string, reset bool, read func(string) ([]byte, error)) error {
	first, err := read("设置站主密码（至少 12 个字符）：")
	defer clear(first)
	if err != nil {
		return errors.New("无法从终端读取密码")
	}
	second, err := read("再次输入站主密码：")
	defer clear(second)
	if err != nil {
		return errors.New("无法从终端确认密码")
	}
	if !bytes.Equal(first, second) {
		return errors.New("两次输入的密码不一致，未保存")
	}
	return owner.Initialize(dir, first, reset)
}
