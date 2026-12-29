// Package owner 管理本站唯一站主的密码记录和在线设备，与外部来源账号无关。
package owner

import (
	"bytes"
	"crypto/pbkdf2"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"unicode/utf8"
)

const (
	ownerFile     = "owner.json"
	algorithm     = "pbkdf2-sha256"
	iterations    = 600_000
	saltSize      = 16
	maxRecordSize = 4096
)

var (
	errRead  = errors.New("无法读取站主配置，请检查数据目录和文件权限")
	errWrite = errors.New("无法保存站主配置，请检查数据目录权限和磁盘空间")
)

type passwordRecord struct {
	Algorithm  string `json:"algorithm"`
	Iterations int    `json:"iterations"`
	Salt       []byte `json:"salt"`
	Hash       []byte `json:"hash"`
}

func derive(password, salt []byte) ([]byte, error) {
	return pbkdf2.Key(sha256.New, string(password), salt, iterations, sha256.Size)
}

// Initialize 仅供本机部署者使用。重设密码须先停服，重启后重新读取记录。
func Initialize(dir string, password []byte, reset bool) error {
	if !utf8.Valid(password) || bytes.IndexByte(password, 0) >= 0 {
		return errors.New("站主密码须为有效的 UTF-8 文本，不能含空字符")
	}
	if len(password) > 1024 {
		return errors.New("站主密码不能超过 1024 字节")
	}
	if utf8.RuneCount(password) < 12 || len(bytes.TrimSpace(password)) == 0 {
		return errors.New("站主密码至少需要 12 个字符，不能全为空白")
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return errors.New("无法创建站主配置目录，请检查路径和权限")
	}
	salt := make([]byte, saltSize)
	rand.Read(salt)
	hash, err := derive(password, salt)
	if err != nil {
		return errors.New("无法生成站主密码摘要")
	}
	raw, err := json.Marshal(passwordRecord{Algorithm: algorithm, Iterations: iterations, Salt: salt, Hash: hash})
	if err != nil {
		return errWrite
	}

	// 在同一目录完整写入私有文件，避免重设失败时破坏原记录。
	f, err := createPrivateTemp(dir)
	if err != nil {
		return errWrite
	}
	defer os.Remove(f.Name())
	if _, err = f.Write(raw); err == nil {
		err = f.Sync()
	}
	if closeErr := f.Close(); err != nil || closeErr != nil {
		return errWrite
	}
	path := filepath.Join(dir, ownerFile)
	if reset {
		err = os.Rename(f.Name(), path)
	} else {
		// Link 仅在目标不存在时成功，并发初始化也不能覆盖已有记录。
		err = os.Link(f.Name(), path)
		if errors.Is(err, os.ErrExist) {
			return errors.New("站主账号已存在，如需重设密码请先停服，再执行重设命令")
		}
	}
	if err != nil {
		return errWrite
	}
	return nil
}

// Open 在启动时读取一次密码记录。只有文件不存在才表示尚未初始化。
func Open(dir string) (*Manager, error) {
	if dir == "" {
		return nil, errRead
	}
	path := filepath.Join(dir, ownerFile)
	info, err := os.Lstat(path)
	if errors.Is(err, os.ErrNotExist) {
		return &Manager{}, nil
	}
	if err != nil || !info.Mode().IsRegular() {
		return nil, errRead
	}
	if runtime.GOOS != "windows" && info.Mode().Perm()&0o077 != 0 {
		return nil, errors.New("站主配置文件权限过宽，请将 owner.json 权限收紧为 0600")
	}
	f, err := os.Open(path)
	if err != nil {
		return nil, errRead
	}
	defer f.Close()
	raw, err := io.ReadAll(io.LimitReader(f, maxRecordSize+1))
	if err != nil {
		return nil, errRead
	}
	// 仅接受已支持的固定参数，不按文件中的任意迭代次数计算。
	var record passwordRecord
	if len(raw) > maxRecordSize || json.Unmarshal(raw, &record) != nil ||
		record.Algorithm != algorithm || record.Iterations != iterations ||
		len(record.Salt) != saltSize || len(record.Hash) != sha256.Size {
		return nil, errors.New("站主配置损坏或版本不支持，请停服后恢复备份或重设站主密码")
	}
	return &Manager{record: &record}, nil
}

// Configured 表示启动时已成功载入站主记录。
func (m *Manager) Configured() bool {
	return m != nil && m.record != nil
}

// Login 校验密码后返回仅交给当前设备的不透明登录值。限速由 HTTP 层负责。
func (m *Manager) Login(password []byte, agent string) (string, error) {
	return m.LoginReplacing(password, agent, "")
}

// LoginReplacing 仅在校验成功后替换同一浏览器的旧设备，避免误挤掉其他设备。
func (m *Manager) LoginReplacing(password []byte, agent, previousID string) (string, error) {
	if !m.Configured() {
		return "", errors.New("站主账号尚未初始化，请先在本机完成初始化")
	}
	// 记录在启动后只读，慢散列不占用设备锁。
	hash, err := derive(password, m.record.Salt)
	if err != nil || bytes.IndexByte(password, 0) >= 0 || subtle.ConstantTimeCompare(hash, m.record.Hash) != 1 {
		return "", errors.New("站主密码不正确")
	}
	return m.startSession(agent, previousID), nil
}
