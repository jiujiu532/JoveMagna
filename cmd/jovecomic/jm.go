package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"os"
	"time"

	"golang.org/x/term"
	"jovecomic/internal/jm"
)

type jmFlags struct {
	enabled, media, login bool
	writes                string
}

func (f *jmFlags) register(fs *flag.FlagSet) {
	fs.BoolVar(&f.enabled, "jm", false, "启用内置 Go JM 来源（无需 Java 或单独端口）")
	fs.BoolVar(&f.media, "jm-media", false, "同时启用已获准的公开封面、阅读和下载（需 --jm）")
	fs.BoolVar(&f.login, "jm-login", false, "在本机终端登录本人 JM，仍需在本站确认关联（需 --jm）")
	fs.StringVar(&f.writes, "jm-allow-write", "", "本人明确授权的操作，逗号分隔：checkin,comment,reply,favorite,unfavorite（需 --jm-login）")
}

func (f jmFlags) build(provider string, hasKey bool) (*jm.Client, error) {
	if !f.enabled {
		if f.media || f.login || f.writes != "" {
			return nil, errors.New("原生 JM 选项需要 --jm")
		}
		return nil, nil
	}
	if provider != "" || hasKey {
		return nil, errors.New("--jm 不能与 --jm-provider 或 --jm-provider-key-file 同用")
	}
	if !f.login && f.writes != "" {
		return nil, errors.New("--jm-allow-write 需要 --jm-login")
	}
	return jm.NewNative(jm.NativeOptions{Media: f.media, AllowWrite: f.writes})
}

func loginJM(c *jm.Client) error {
	fd := int(os.Stdin.Fd())
	if !term.IsTerminal(fd) {
		return errors.New("请在服务器交互终端使用 --jm-login")
	}
	read := func(prompt string) ([]byte, error) {
		fmt.Fprint(os.Stderr, prompt)
		value, err := term.ReadPassword(fd)
		fmt.Fprintln(os.Stderr)
		return value, err
	}
	user, err := read("本人 JM 用户名（不回显）：")
	defer clear(user)
	if err != nil {
		return errors.New("无法读取 JM 用户名")
	}
	password, err := read("本人 JM 口令（不回显，仅本次使用）：")
	defer clear(password)
	if err != nil {
		return errors.New("无法读取 JM 口令")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 16*time.Second)
	defer cancel()
	if err := c.Login(ctx, string(user), password); err != nil {
		return err
	}
	fmt.Fprintln(os.Stderr, "请在本站 JM 专区核对账号并确认关联。")
	return nil
}
