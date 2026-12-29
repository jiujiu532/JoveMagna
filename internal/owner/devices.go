package owner

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"slices"
	"strings"
	"sync"
	"time"
)

const (
	sessionTTL = 7 * 24 * time.Hour
	maxDevices = 16
	tokenSize  = 32
)

// Device 是允许返回给站主的设备信息，ID 仅用于管理，不是登录凭据。
type Device struct {
	ID        string    `json:"id"`
	Name      string    `json:"name"`
	CreatedAt time.Time `json:"created_at"`
	ExpiresAt time.Time `json:"expires_at"`
}

type session struct {
	device Device
	digest [sha256.Size]byte
	done   <-chan struct{}
	cancel context.CancelFunc
}

// Manager 只持有本次进程的在线设备，按登录先后排列，不写入密码文件。
type Manager struct {
	record *passwordRecord

	mu       sync.Mutex
	sessions []session
}

func (m *Manager) startSession(agent, previousID string) string {
	var secret [tokenSize]byte
	rand.Read(secret[:])
	token := base64.RawURLEncoding.EncodeToString(secret[:])
	device := Device{ID: rand.Text(), Name: deviceName(agent)}

	m.mu.Lock()
	defer m.mu.Unlock()
	device.CreatedAt = time.Now()
	device.ExpiresAt = device.CreatedAt.Add(sessionTTL)
	m.pruneLocked(device.CreatedAt)
	if previousID != "" {
		m.revokeLocked(previousID)
	}
	if len(m.sessions) >= maxDevices {
		m.removeLocked(0)
	}
	// 即使没有新的请求，长连接也能在截止时收到关闭通知。
	ctx, cancel := context.WithDeadline(context.Background(), device.ExpiresAt)
	m.sessions = append(m.sessions, session{
		device: device, digest: sha256.Sum256([]byte(token)), done: ctx.Done(), cancel: cancel,
	})
	return token
}

// Lookup 返回设备快照和失效通知；注销、撤销、到期或容量淘汰时通道关闭。
func (m *Manager) Lookup(token string) (Device, <-chan struct{}, bool) {
	if len(token) != base64.RawURLEncoding.EncodedLen(tokenSize) {
		return Device{}, nil, false
	}
	digest := sha256.Sum256([]byte(token))
	m.mu.Lock()
	defer m.mu.Unlock()
	m.pruneLocked(time.Now())
	for _, s := range m.sessions {
		if subtle.ConstantTimeCompare(s.digest[:], digest[:]) == 1 {
			return s.device, s.done, true
		}
	}
	return Device{}, nil, false
}

// Devices 返回最新登录在前的有效设备快照。
func (m *Manager) Devices() []Device {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.pruneLocked(time.Now())
	devices := make([]Device, 0, len(m.sessions))
	for i := len(m.sessions) - 1; i >= 0; i-- {
		devices = append(devices, m.sessions[i].device)
	}
	return devices
}

// Revoke 用公开 ID 注销当前设备或撤销其他设备。
func (m *Manager) Revoke(id string) bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.pruneLocked(time.Now())
	return m.revokeLocked(id)
}

func (m *Manager) revokeLocked(id string) bool {
	for i, s := range m.sessions {
		if s.device.ID == id {
			m.removeLocked(i)
			return true
		}
	}
	return false
}

func (m *Manager) removeLocked(i int) {
	m.sessions[i].cancel()
	m.sessions = slices.Delete(m.sessions, i, i+1)
}

func (m *Manager) pruneLocked(now time.Time) {
	// 所有设备有效期相同，已过期的设备只会出现在队首。
	for len(m.sessions) > 0 && !now.Before(m.sessions[0].device.ExpiresAt) {
		m.removeLocked(0)
	}
}

// 只展示粗粒度的设备类型，不保存或回显客户端提供的原始标识。
func deviceName(agent string) string {
	switch {
	case strings.Contains(agent, "Android"):
		return "Android 设备"
	case strings.Contains(agent, "iPhone"):
		return "iPhone"
	case strings.Contains(agent, "iPad"):
		return "iPad"
	case strings.Contains(agent, "Windows"):
		return "Windows 设备"
	case strings.Contains(agent, "Macintosh"):
		return "Mac 设备"
	case strings.Contains(agent, "Linux"):
		return "Linux 设备"
	default:
		return "其他设备"
	}
}
