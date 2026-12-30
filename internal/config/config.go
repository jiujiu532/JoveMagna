package config

import (
	"encoding/json"
	"os"
	"path/filepath"
	"sync"
)

// AppVersion 由当前程序决定，不沿用旧配置中记录的版本。
const AppVersion = "2.3.0"

type ConfigData struct {
	DownloadDir        string   `json:"download_dir"`
	ChapterConcurrency int      `json:"chapter_concurrency"`
	ImageConcurrency   int      `json:"image_concurrency"`
	PerHostConcurrency int      `json:"per_host_concurrency"`
	ProxyMode          string   `json:"proxy_mode"` // none / http / socks5
	ProxyHost          string   `json:"proxy_host"`
	ProxyPort          int      `json:"proxy_port"`
	Theme              string   `json:"theme"`
	ListingDedupe      bool     `json:"listing_dedupe"`
	SearchHistory      []string `json:"search_history"`
	AppVersion         string   `json:"app_version"`
}

type Manager struct {
	mu      sync.RWMutex
	dir     string
	file    string
	data    ConfigData
	onProxy func(mode, host string, port int)
}

func DefaultDir() string {
	home, err := os.UserHomeDir()
	if err != nil {
		return ".manga_downloader"
	}
	return filepath.Join(home, ".manga_downloader")
}

func defaultDownloadDir() string {
	home, err := os.UserHomeDir()
	if err != nil {
		return "MangaDownloads"
	}
	return filepath.Join(home, "MangaDownloads")
}

func NewManager() *Manager {
	return newManager(DefaultDir(), defaultDownloadDir())
}

// NewManagerAt 从指定目录加载配置，未指定下载目录时也使用该目录下的子目录。
func NewManagerAt(dir string) *Manager {
	return newManager(dir, filepath.Join(dir, "MangaDownloads"))
}

func newManager(dir, downloadDir string) *Manager {
	m := &Manager{
		dir:  dir,
		file: filepath.Join(dir, "config.json"),
		data: ConfigData{
			DownloadDir:        downloadDir,
			ChapterConcurrency: 16,
			ImageConcurrency:   128,
			PerHostConcurrency: 32,
			ProxyMode:          "none",
			ProxyHost:          "127.0.0.1",
			ProxyPort:          7890,
			Theme:              "dark",
			ListingDedupe:      true,
			SearchHistory:      []string{},
			AppVersion:         AppVersion,
		},
	}
	m.Load()
	return m
}

func (m *Manager) Dir() string {
	return m.dir
}

func (m *Manager) SetProxyChangeHook(fn func(mode, host string, port int)) {
	m.mu.Lock()
	m.onProxy = fn
	m.mu.Unlock()
}

func (m *Manager) Load() {
	m.mu.Lock()
	defer m.mu.Unlock()
	raw, err := os.ReadFile(m.file)
	if err != nil {
		return
	}
	var saved ConfigData
	if err := json.Unmarshal(raw, &saved); err != nil {
		return
	}
	if saved.DownloadDir != "" {
		m.data.DownloadDir = saved.DownloadDir
	}
	if saved.ChapterConcurrency >= 1 && saved.ChapterConcurrency <= 128 {
		m.data.ChapterConcurrency = saved.ChapterConcurrency
	}
	if saved.ImageConcurrency >= 8 && saved.ImageConcurrency <= 512 {
		m.data.ImageConcurrency = saved.ImageConcurrency
	}
	if saved.PerHostConcurrency >= 4 && saved.PerHostConcurrency <= 128 {
		m.data.PerHostConcurrency = saved.PerHostConcurrency
	}
	if saved.ProxyMode == "none" || saved.ProxyMode == "http" || saved.ProxyMode == "socks5" {
		m.data.ProxyMode = saved.ProxyMode
	}
	if saved.ProxyHost != "" {
		m.data.ProxyHost = saved.ProxyHost
	}
	if saved.ProxyPort > 0 && saved.ProxyPort <= 65535 {
		m.data.ProxyPort = saved.ProxyPort
	}
	if saved.Theme != "" {
		m.data.Theme = saved.Theme
	}
	m.data.ListingDedupe = saved.ListingDedupe
	if saved.SearchHistory != nil {
		m.data.SearchHistory = saved.SearchHistory
	}
	m.data.AppVersion = AppVersion
}

func (m *Manager) Save() error {
	m.mu.RLock()
	data := m.data
	m.mu.RUnlock()

	if err := os.MkdirAll(m.dir, 0o755); err != nil {
		return err
	}
	raw, err := json.MarshalIndent(data, "", "  ")
	if err != nil {
		return err
	}
	tmp := m.file + ".tmp"
	if err := os.WriteFile(tmp, raw, 0o644); err != nil {
		return err
	}
	return os.Rename(tmp, m.file)
}

func (m *Manager) Get() ConfigData {
	m.mu.RLock()
	defer m.mu.RUnlock()
	cp := m.data
	cp.SearchHistory = append([]string(nil), m.data.SearchHistory...)
	return cp
}

type UpdatePatch struct {
	DownloadDir        *string `json:"download_dir"`
	ChapterConcurrency *int    `json:"chapter_concurrency"`
	ImageConcurrency   *int    `json:"image_concurrency"`
	PerHostConcurrency *int    `json:"per_host_concurrency"`
	ProxyMode          *string `json:"proxy_mode"`
	ProxyHost          *string `json:"proxy_host"`
	ProxyPort          *int    `json:"proxy_port"`
	Theme              *string `json:"theme"`
	ListingDedupe      *bool   `json:"listing_dedupe"`
}

func (m *Manager) Update(p UpdatePatch) error {
	m.mu.Lock()
	proxyChanged := false
	if p.DownloadDir != nil && *p.DownloadDir != "" {
		m.data.DownloadDir = *p.DownloadDir
	}
	if p.ChapterConcurrency != nil {
		v := clamp(*p.ChapterConcurrency, 1, 64)
		m.data.ChapterConcurrency = v
	}
	if p.ImageConcurrency != nil {
		v := clamp(*p.ImageConcurrency, 8, 512)
		m.data.ImageConcurrency = v
	}
	if p.PerHostConcurrency != nil {
		v := clamp(*p.PerHostConcurrency, 4, 128)
		m.data.PerHostConcurrency = v
	}
	if p.ProxyMode != nil && (*p.ProxyMode == "none" || *p.ProxyMode == "http" || *p.ProxyMode == "socks5") {
		if m.data.ProxyMode != *p.ProxyMode {
			proxyChanged = true
		}
		m.data.ProxyMode = *p.ProxyMode
	}
	if p.ProxyHost != nil && *p.ProxyHost != "" {
		if m.data.ProxyHost != *p.ProxyHost {
			proxyChanged = true
		}
		m.data.ProxyHost = *p.ProxyHost
	}
	if p.ProxyPort != nil && *p.ProxyPort > 0 && *p.ProxyPort <= 65535 {
		if m.data.ProxyPort != *p.ProxyPort {
			proxyChanged = true
		}
		m.data.ProxyPort = *p.ProxyPort
	}
	if p.Theme != nil && *p.Theme != "" {
		m.data.Theme = *p.Theme
	}
	if p.ListingDedupe != nil {
		m.data.ListingDedupe = *p.ListingDedupe
	}
	hook := m.onProxy
	mode, host, port := m.data.ProxyMode, m.data.ProxyHost, m.data.ProxyPort
	m.mu.Unlock()

	if proxyChanged && hook != nil {
		hook(mode, host, port)
	}
	return m.Save()
}

func (m *Manager) AddSearchHistory(keyword string) {
	if keyword == "" {
		return
	}
	m.mu.Lock()
	next := make([]string, 0, len(m.data.SearchHistory)+1)
	next = append(next, keyword)
	for _, item := range m.data.SearchHistory {
		if item != keyword {
			next = append(next, item)
		}
		if len(next) >= 20 {
			break
		}
	}
	m.data.SearchHistory = next
	m.mu.Unlock()
	_ = m.Save()
}

func (m *Manager) ClearSearchHistory() {
	m.mu.Lock()
	m.data.SearchHistory = []string{}
	m.mu.Unlock()
	_ = m.Save()
}

func clamp(v, lo, hi int) int {
	if v < lo {
		return lo
	}
	if v > hi {
		return hi
	}
	return v
}
