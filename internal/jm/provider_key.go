package jm

import (
	"errors"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strings"
)

var (
	providerKey    = regexp.MustCompile(`^[0-9a-f]{64}$`)
	errProviderKey = errors.New("JM 提供方密钥必须是 64 位小写十六进制字符")
)

// LoadProviderKey 仅在显式指定密钥文件时调用，缺少回环地址或读取失败都不能退回无鉴权模式。
func LoadProviderKey(endpoint, filename string) (string, error) {
	if _, err := parseProvider(endpoint); err != nil {
		return "", err
	}
	badFile := errors.New("无法读取 --jm-provider-key-file 指定的本机普通文件")
	if strings.HasPrefix(filepath.ToSlash(filename), "//") {
		return "", badFile
	}
	info, err := os.Stat(filename)
	if err != nil || !info.Mode().IsRegular() {
		return "", badFile
	}
	f, err := os.Open(filename)
	if err != nil {
		return "", badFile
	}
	defer f.Close()
	// 最多允许一组 LF 或 CRLF，多读一字节以拒绝超长文件。
	data, err := io.ReadAll(io.LimitReader(f, 64+2+1))
	if err != nil {
		return "", badFile
	}
	key := string(data)
	if line, ok := strings.CutSuffix(key, "\n"); ok {
		key = strings.TrimSuffix(line, "\r")
	}
	if !providerKey.MatchString(key) {
		return "", errProviderKey
	}
	return key, nil
}
