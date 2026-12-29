package store

import (
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

type sessionEntry struct {
	Algo      string `json:"algo"`
	Cipher    string `json:"cipher"`
	UpdatedAt string `json:"updated_at"`
}

type SessionStore struct {
	mu      sync.RWMutex
	dir     string
	file    string
	keyFile string
	entries map[string]sessionEntry
}

func NewSessionStore(dir string) *SessionStore {
	s := &SessionStore{
		dir:     dir,
		file:    filepath.Join(dir, "source_sessions.json"),
		keyFile: filepath.Join(dir, ".source_session_key"),
		entries: make(map[string]sessionEntry),
	}
	s.Load()
	return s
}

func (s *SessionStore) Load() {
	s.mu.Lock()
	defer s.mu.Unlock()
	raw, err := os.ReadFile(s.file)
	if err != nil {
		return
	}
	var m map[string]sessionEntry
	if err := json.Unmarshal(raw, &m); err == nil && m != nil {
		s.entries = m
	}
}

func (s *SessionStore) saveLocked() error {
	if err := os.MkdirAll(s.dir, 0o755); err != nil {
		return err
	}
	raw, err := json.MarshalIndent(s.entries, "", "  ")
	if err != nil {
		return err
	}
	tmp := s.file + ".tmp"
	if err := os.WriteFile(tmp, raw, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, s.file)
}

func (s *SessionStore) keyBytes() ([]byte, error) {
	if raw, err := os.ReadFile(s.keyFile); err == nil && len(raw) >= 32 {
		return raw[:32], nil
	}
	key := make([]byte, 32)
	if _, err := rand.Read(key); err != nil {
		return nil, err
	}
	_ = os.MkdirAll(s.dir, 0o755)
	_ = os.WriteFile(s.keyFile, key, 0o600)
	return key, nil
}

func xorStream(data, key []byte) []byte {
	out := make([]byte, len(data))
	var block [32]byte
	var counter uint64
	buf := make([]byte, len(key)+8)
	copy(buf, key)
	for i := range data {
		if i%32 == 0 {
			binary.BigEndian.PutUint64(buf[len(key):], counter)
			block = sha256.Sum256(buf)
			counter++
		}
		out[i] = data[i] ^ block[i%32]
	}
	return out
}

func (s *SessionStore) encrypt(plain []byte) (string, string, error) {
	algo := defaultAlgo()
	var blob []byte
	var err error
	if algo == "dpapi" {
		blob, err = dpapiProtect(plain)
		if err != nil {
			algo = "keyfile"
		}
	}
	if algo == "keyfile" {
		key, kerr := s.keyBytes()
		if kerr != nil {
			return "", "", kerr
		}
		mac := hmac.New(sha256.New, key)
		mac.Write(plain)
		sig := mac.Sum(nil)
		blob = append(sig, xorStream(plain, key)...)
	}
	return algo, base64.StdEncoding.EncodeToString(blob), nil
}

func (s *SessionStore) decrypt(algo, cipherB64 string) ([]byte, error) {
	blob, err := base64.StdEncoding.DecodeString(cipherB64)
	if err != nil {
		return nil, err
	}
	if algo == "dpapi" {
		return dpapiUnprotect(blob)
	}
	if len(blob) < 32 {
		return nil, errors.New("invalid keyfile blob")
	}
	key, err := s.keyBytes()
	if err != nil {
		return nil, err
	}
	sig, enc := blob[:32], blob[32:]
	plain := xorStream(enc, key)
	mac := hmac.New(sha256.New, key)
	mac.Write(plain)
	if !hmac.Equal(sig, mac.Sum(nil)) {
		return nil, errors.New("bad mac")
	}
	return plain, nil
}

func (s *SessionStore) SetCookie(sourceName, rawCookie string) error {
	algo, cipher, err := s.encrypt([]byte(rawCookie))
	if err != nil {
		return err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	s.entries[sourceName] = sessionEntry{
		Algo:      algo,
		Cipher:    cipher,
		UpdatedAt: time.Now().Format("2006-01-02 15:04"),
	}
	return s.saveLocked()
}

func (s *SessionStore) GetCookie(sourceName string) (string, bool) {
	s.mu.RLock()
	entry, ok := s.entries[sourceName]
	s.mu.RUnlock()
	if !ok || entry.Cipher == "" {
		return "", false
	}
	plain, err := s.decrypt(entry.Algo, entry.Cipher)
	if err != nil {
		return "", false
	}
	return string(plain), true
}

func (s *SessionStore) HasCookie(sourceName string) bool {
	s.mu.RLock()
	defer s.mu.RUnlock()
	e, ok := s.entries[sourceName]
	return ok && e.Cipher != ""
}

func (s *SessionStore) UpdatedAt(sourceName string) string {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.entries[sourceName].UpdatedAt
}

func (s *SessionStore) Clear(sourceName string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	delete(s.entries, sourceName)
	return s.saveLocked()
}

var skipCookieAttr = map[string]bool{
	"path": true, "domain": true, "expires": true, "max-age": true,
	"secure": true, "httponly": true, "samesite": true,
}

// ParseCookieInput supports Header format ("a=1; b=2"), JSON array, and Netscape cookie txt.
func ParseCookieInput(raw, baseURL string) ([]*http.Cookie, error) {
	text := strings.TrimSpace(raw)
	if text == "" {
		return nil, errors.New("empty cookie")
	}
	u, _ := url.Parse(baseURL)
	defaultHost := ""
	if u != nil {
		defaultHost = u.Hostname()
	}

	var out []*http.Cookie

	// JSON array
	if strings.HasPrefix(text, "[") {
		var arr []struct {
			Name   string `json:"name"`
			Value  string `json:"value"`
			Domain string `json:"domain"`
			Path   string `json:"path"`
		}
		if err := json.Unmarshal([]byte(text), &arr); err != nil {
			return nil, err
		}
		for _, item := range arr {
			if strings.TrimSpace(item.Name) == "" {
				continue
			}
			p := item.Path
			if p == "" {
				p = "/"
			}
			out = append(out, &http.Cookie{
				Name:   strings.TrimSpace(item.Name),
				Value:  item.Value,
				Domain: strings.TrimPrefix(item.Domain, "."),
				Path:   p,
			})
		}
		if len(out) == 0 {
			return nil, errors.New("no cookies in json")
		}
		return out, nil
	}

	// Netscape format
	if strings.HasPrefix(text, "# Netscape") || strings.Contains(text, "\t") {
		lines := strings.Split(text, "\n")
		for _, line := range lines {
			line = strings.TrimSpace(line)
			if line == "" || (strings.HasPrefix(line, "#") && !strings.HasPrefix(line, "#HttpOnly_")) {
				continue
			}
			line = strings.TrimPrefix(line, "#HttpOnly_")
			parts := strings.Split(line, "\t")
			if len(parts) < 7 {
				continue
			}
			name := strings.TrimSpace(parts[5])
			if name == "" {
				continue
			}
			out = append(out, &http.Cookie{
				Name:   name,
				Value:  parts[6],
				Domain: strings.TrimPrefix(parts[0], "."),
				Path:   parts[2],
			})
		}
		if len(out) > 0 {
			return out, nil
		}
	}

	// Header string: "Cookie: a=1; b=2"
	text = strings.TrimPrefix(text, "Cookie:")
	text = strings.TrimPrefix(text, "cookie:")
	for _, part := range strings.Split(text, ";") {
		part = strings.TrimSpace(part)
		idx := strings.IndexByte(part, '=')
		if idx <= 0 {
			continue
		}
		name := strings.TrimSpace(part[:idx])
		val := strings.TrimSpace(part[idx+1:])
		if name == "" || skipCookieAttr[strings.ToLower(name)] {
			continue
		}
		out = append(out, &http.Cookie{
			Name:   name,
			Value:  val,
			Domain: defaultHost,
			Path:   "/",
		})
	}
	if len(out) == 0 {
		return nil, errors.New("could not parse cookies")
	}
	return out, nil
}
