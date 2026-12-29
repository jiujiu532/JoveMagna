package mobilecore

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"slices"
	"strings"
	"unicode/utf8"
)

var (
	errInvalidSettings  = errors.New("设置参数无效")
	errSettingsConflict = errors.New("设置已更新，请重试")
	settingsThemeModes  = []string{"system", "light", "dark", "amoled"}
	settingsProxyModes  = []string{"none", "http", "socks5"}
)

// 按原始键名读取，拒绝重复键、null 和尾随内容，避免零值被误当成“没提供”。
func settingsObject(data []byte) (map[string]json.RawMessage, error) {
	if !utf8.Valid(data) || !json.Valid(data) {
		return nil, errInvalidSettings
	}
	d := json.NewDecoder(bytes.NewReader(data))
	if t, err := d.Token(); err != nil || t != json.Delim('{') {
		return nil, errInvalidSettings
	}
	fields := make(map[string]json.RawMessage)
	for d.More() {
		t, err := d.Token()
		key, ok := t.(string)
		var raw json.RawMessage
		if err != nil || !ok || fields[key] != nil || d.Decode(&raw) != nil || bytes.Equal(raw, []byte("null")) {
			return nil, errInvalidSettings
		}
		fields[key] = raw
	}
	return fields, nil
}

// 只将明确提供的字段解码到独立候选快照；新增的核心字段不会自动成为可写偏好。
func (cfg *AppSettings) decodeSettings(data []byte, patch bool) error {
	fields, err := settingsObject(data)
	if err != nil || len(fields) == 0 {
		return errInvalidSettings
	}
	targets := map[string]any{
		"themeMode": &cfg.ThemeMode, "proxyMode": &cfg.ProxyMode,
		"proxyHost": &cfg.ProxyHost, "proxyPort": &cfg.ProxyPort,
		"readerBg": &cfg.ReaderBg, "showPageIndicator": &cfg.ShowPageIndicator,
		"webtoonPadding": &cfg.WebtoonPadding, "webtoonGap": &cfg.WebtoonGap,
		"tapZoneMode": &cfg.TapZoneMode, "orientationLock": &cfg.OrientationLock,
		"dimOverlay": &cfg.DimOverlay, "colorFilter": &cfg.ColorFilter,
		"keepScreenOn": &cfg.KeepScreenOn, "volumeKeyPaging": &cfg.VolumeKeyPaging,
		"autoDetectLayout": &cfg.AutoDetectLayout, "autoReadSkipBadSec": &cfg.AutoReadSkipBadSec,
		"translateTags": &cfg.TranslateTags, "showShelfQuickBar": &cfg.ShowShelfQuickBar,
		"downloadWifiOnly": &cfg.DownloadWifiOnly, "autoDownloadFollowing": &cfg.AutoDownloadFollowing,
		"smartUpdateSkipUnread": &cfg.SmartUpdateSkipUnread, "smartUpdateCooldownHours": &cfg.SmartUpdateCooldownHours,
		"shelfColumns": &cfg.ShelfColumns, "shelfViewMode": &cfg.ShelfViewMode,
		"shelfSortBy": &cfg.ShelfSortBy, "shelfCategories": &cfg.ShelfCategories,
	}
	// JSON 的 null 不会覆盖复用切片里的字符串，须先清空，交由分类校验拒绝空元素。
	if fields["shelfCategories"] != nil {
		cfg.ShelfCategories = nil
	}
	if !patch {
		targets["schemaVersion"] = &cfg.SchemaVersion
		targets["revision"] = &cfg.Revision
		targets["disabledSources"] = &cfg.DisabledSources
		if raw := fields["disabledSources"]; raw != nil {
			if _, err := settingsObject(raw); err != nil {
				return errInvalidSettings
			}
		}
	}
	for key, raw := range fields {
		target, ok := targets[key]
		if !ok || json.Unmarshal(raw, target) != nil {
			return errInvalidSettings
		}
	}
	return nil
}

func (cfg AppSettings) valid() bool {
	if cfg.SchemaVersion != 1 || cfg.Revision < 0 ||
		!slices.Contains(settingsThemeModes, cfg.ThemeMode) || !slices.Contains(settingsProxyModes, cfg.ProxyMode) ||
		cfg.ProxyPort < 0 || cfg.ProxyPort > 65535 ||
		(cfg.ProxyMode != "none" && (strings.TrimSpace(cfg.ProxyHost) == "" || cfg.ProxyPort == 0)) ||
		!slices.Contains([]string{"auto", "black", "gray", "paper", "white"}, cfg.ReaderBg) ||
		cfg.WebtoonPadding < 0 || cfg.WebtoonPadding > 20 ||
		!slices.Contains([]string{"edge", "l_shaped", "disabled"}, cfg.TapZoneMode) ||
		!slices.Contains([]string{"auto", "portrait", "landscape"}, cfg.OrientationLock) ||
		cfg.DimOverlay < 0 || cfg.DimOverlay > 0.75 ||
		!slices.Contains([]string{"none", "warm", "grayscale", "invert"}, cfg.ColorFilter) ||
		cfg.ShowPageIndicator == nil || cfg.KeepScreenOn == nil || cfg.AutoDetectLayout == nil ||
		cfg.TranslateTags == nil || cfg.ShowShelfQuickBar == nil ||
		cfg.AutoReadSkipBadSec < 0 || cfg.AutoReadSkipBadSec > 30 ||
		cfg.SmartUpdateCooldownHours < 0 || cfg.SmartUpdateCooldownHours > 168 ||
		cfg.ShelfColumns < 2 || cfg.ShelfColumns > 4 ||
		!slices.Contains([]string{"compact", "comfortable", "list"}, cfg.ShelfViewMode) ||
		!slices.Contains([]string{"recent", "added", "title", "offline"}, cfg.ShelfSortBy) {
		return false
	}
	seen := make(map[string]bool, len(cfg.ShelfCategories))
	for _, category := range cfg.ShelfCategories {
		if strings.TrimSpace(category) == "" || seen[category] {
			return false
		}
		seen[category] = true
	}
	return true
}

func (s *Server) handleSettingsPatch(w http.ResponseWriter, r *http.Request) {
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 1<<20))
	var base int
	req, parseErr := settingsObject(body)
	if err != nil || parseErr != nil || len(req) != 2 || req["changes"] == nil ||
		json.Unmarshal(req["baseRevision"], &base) != nil || base < 0 {
		writeJSONError(w, http.StatusBadRequest, errInvalidSettings.Error())
		return
	}
	saved, err := s.svc.Store().updateSettings(func(next *AppSettings) error {
		if next.Revision != base {
			return errSettingsConflict
		}
		return next.decodeSettings(req["changes"], true)
	})
	switch err {
	case nil:
		writeJSON(w, http.StatusOK, saved)
	case errSettingsConflict:
		writeJSON(w, http.StatusConflict, map[string]any{
			"code": "REVISION_CONFLICT", "error": err.Error(), "settings": saved,
		})
	case errInvalidSettings:
		writeJSONError(w, http.StatusBadRequest, err.Error())
	default:
		writeJSONError(w, http.StatusInternalServerError, err.Error())
	}
}
