package httpclient

import (
	"bytes"
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/cookiejar"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"

	"golang.org/x/net/proxy"
)

const (
	UserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/136.0.0.0 Safari/537.36"
)

func extractHost(rawURL string) string {
	u, err := url.Parse(rawURL)
	if err != nil || u.Hostname() == "" {
		return "default"
	}
	return strings.ToLower(u.Hostname())
}

// Engine manages shared HTTP/2-capable transports, per-source cookie jars, and per-host concurrency.
type Engine struct {
	mu          sync.RWMutex
	transport   *http.Transport
	baseClient  *http.Client
	imageClient *http.Client
	localImages *http.Client
	jmAuthorize func(string, http.Header) bool
	jmReader    func(context.Context, string) ([]byte, error)
	jars        map[string]*cookiejar.Jar
	limiter     *HostLimiter
	proxyMode   string
	proxyHost   string
	proxyPort   int
}

func NewEngine(perHost int) *Engine {
	e := &Engine{
		jars:    make(map[string]*cookiejar.Jar),
		limiter: NewHostLimiter(perHost),
		// 本机提供方按引擎隔离，不经过外部代理，也不跟随跳转。
		localImages: &http.Client{
			Transport:     &http.Transport{MaxIdleConnsPerHost: 32, IdleConnTimeout: 90 * time.Second},
			Timeout:       imageTimeout,
			CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
		},
	}
	e.rebuildTransport("none", "", 0)
	return e
}

func (e *Engine) SetPerHostLimit(perHost int) {
	e.limiter.SetLimit(perHost)
}

func (e *Engine) SetProxy(mode, host string, port int) {
	e.rebuildTransport(mode, host, port)
}

func (e *Engine) rebuildTransport(mode, host string, port int) {
	dialer := &net.Dialer{
		Timeout:   6 * time.Second,
		KeepAlive: 45 * time.Second,
	}

	tr := &http.Transport{
		ForceAttemptHTTP2:     true,
		MaxIdleConns:          512,
		MaxIdleConnsPerHost:   64,
		MaxConnsPerHost:       0,
		IdleConnTimeout:       90 * time.Second,
		TLSHandshakeTimeout:   6 * time.Second,
		ExpectContinueTimeout: 1 * time.Second,
		ResponseHeaderTimeout: 15 * time.Second,
		TLSClientConfig: &tls.Config{
			MinVersion: tls.VersionTLS12,
		},
		DialContext: dialer.DialContext,
	}

	switch mode {
	case "http":
		if host != "" && port > 0 {
			proxyURL, err := url.Parse(fmt.Sprintf("http://%s:%d", host, port))
			if err == nil {
				tr.Proxy = http.ProxyURL(proxyURL)
			}
		}
	case "socks5":
		if host != "" && port > 0 {
			socksDialer, err := proxy.SOCKS5("tcp", fmt.Sprintf("%s:%d", host, port), nil, dialer)
			if err == nil {
				if cd, ok := socksDialer.(proxy.ContextDialer); ok {
					tr.DialContext = cd.DialContext
				} else {
					tr.DialContext = func(ctx context.Context, network, addr string) (net.Conn, error) {
						return socksDialer.Dial(network, addr)
					}
				}
			}
		}
	}

	e.mu.Lock()
	oldTr := e.transport
	e.transport = tr
	e.proxyMode = mode
	e.proxyHost = host
	e.proxyPort = port
	e.baseClient = &http.Client{
		Transport: tr,
		Timeout:   20 * time.Second,
	}
	e.imageClient = &http.Client{
		Transport: tr,
		Timeout:   imageTimeout,
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			if isJMImageHost(req.URL) {
				return http.ErrUseLastResponse
			}
			// 自定义跳转检查时仍保留 net/http 的默认上限。
			if len(via) >= 10 {
				return errors.New("stopped after 10 redirects")
			}
			return nil
		},
	}
	e.mu.Unlock()

	if oldTr != nil {
		go oldTr.CloseIdleConnections()
	}
}

func (e *Engine) ClientForSource(sourceName string) *http.Client {
	e.mu.Lock()
	defer e.mu.Unlock()
	jar, ok := e.jars[sourceName]
	if !ok {
		jar, _ = cookiejar.New(nil)
		e.jars[sourceName] = jar
	}
	return &http.Client{
		Transport: e.transport,
		Jar:       jar,
		Timeout:   20 * time.Second,
	}
}

func (e *Engine) SetSourceCookies(sourceName, baseURL string, cookies []*http.Cookie) error {
	u, err := url.Parse(baseURL)
	if err != nil {
		return err
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	jar, _ := cookiejar.New(nil)
	jar.SetCookies(u, cookies)
	e.jars[sourceName] = jar
	return nil
}

func (e *Engine) ClearSourceCookies(sourceName string) {
	e.mu.Lock()
	defer e.mu.Unlock()
	jar, _ := cookiejar.New(nil)
	e.jars[sourceName] = jar
}

func (e *Engine) DoHTML(ctx context.Context, sourceName, method, rawURL, referer string, body io.Reader, extraHeaders map[string]string) (*http.Response, error) {
	req, err := http.NewRequestWithContext(ctx, method, rawURL, body)
	if err != nil {
		return nil, err
	}
	req.Header.Set("User-Agent", UserAgent)
	req.Header.Set("Accept", "text/html,application/xhtml+xml,application/xml;q=0.9,application/json;q=0.8,*/*;q=0.7")
	req.Header.Set("Accept-Language", "en-US,en;q=0.9")
	if referer != "" {
		req.Header.Set("Referer", referer)
	}
	for k, v := range extraHeaders {
		req.Header.Set(k, v)
	}
	client := e.ClientForSource(sourceName)
	return client.Do(req)
}

const (
	maxImageBytes  = 32 << 20
	imageTimeout   = 25 * time.Second
	jmImageHost    = "jmcomic.invalid"
	jmImageReferer = "https://" + jmImageHost + "/"
)

var jmMediaKey = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._-]{0,255}$`)

// 虚拟主机只作标识，即使来源缺失、读取器未启用或其他来源跳转到它也不发起网络请求。
func isJMImageHost(u *url.URL) bool {
	return strings.EqualFold(strings.TrimSuffix(u.Hostname(), "."), jmImageHost)
}

// SetJMImageReader 绑定本引擎的进程内读取器，由它按原始完整地址回查清单并响应取消。
// 非空时只使用该读取器；设为 nil 恢复旧回环模式。
func (e *Engine) SetJMImageReader(reader func(context.Context, string) ([]byte, error)) {
	e.mu.Lock()
	defer e.mu.Unlock()
	e.jmReader = reader
}

// SetJMImageAuthorizer 只为当前引擎绑定提供方校验，阅读、落盘和 ZIP 共用。
func (e *Engine) SetJMImageAuthorizer(authorize func(string, http.Header) bool) {
	e.mu.Lock()
	defer e.mu.Unlock()
	e.jmAuthorize = authorize
}

type temporaryImageError struct{ error }

func (e temporaryImageError) Unwrap() error { return e.error }

// RetryableImageError 让落盘队列与字节下载使用相同的重试条件，不重复拉取超限图片。
func RetryableImageError(err error) bool {
	var temporary temporaryImageError
	return errors.As(err, &temporary) || errors.Is(err, context.DeadlineExceeded)
}

// DownloadBytes 返回已核验的阅读和预取原图。
func (e *Engine) DownloadBytes(ctx context.Context, rawURL, referer string) ([]byte, string, error) {
	b, kind, err := e.downloadVerified(ctx, rawURL, referer, false)
	if err != nil {
		return nil, "", err
	}
	return b.memory.Bytes(), kind, nil
}

// 每次尝试单独占用主机额度，退避前释放额度和本次尝试的临时文件。
func (e *Engine) downloadVerified(ctx context.Context, rawURL, referer string, archive bool) (*imageBuffer, string, error) {
	var err error
	for _, wait := range [...]time.Duration{0, 250 * time.Millisecond, 650 * time.Millisecond} {
		if wait > 0 {
			select {
			case <-time.After(wait):
			case <-ctx.Done():
				return nil, "", ctx.Err()
			}
		}
		b := new(imageBuffer)
		var dst io.Writer = &b.memory
		var transferTimeout time.Duration
		if archive {
			dst = b
			transferTimeout = 15 * time.Second
		}
		var n int64
		var kind string
		n, err = e.copyImage(ctx, ctx, rawURL, referer, dst, transferTimeout)
		if err == nil {
			kind, err = validateImage(b.source(), n)
		}
		if err == nil {
			err = ctx.Err()
		}
		if err == nil {
			return b, kind, nil
		}
		if closeErr := b.Close(); closeErr != nil {
			return nil, "", closeErr
		}
		if !RetryableImageError(err) {
			break
		}
	}
	return nil, "", err
}

func (e *Engine) copyImage(ctx, queue context.Context, rawURL, referer string, dst io.Writer, transferTimeout time.Duration) (n int64, err error) {
	release, err := e.limiter.Acquire(queue, rawURL)
	if err != nil {
		return 0, err
	}
	defer release()
	if err := queue.Err(); err != nil {
		return 0, err
	}
	e.mu.RLock()
	client, authorize, reader := e.imageClient, e.jmAuthorize, e.jmReader
	e.mu.RUnlock()
	native := referer == jmImageReferer && reader != nil
	// 排队不消耗单次传输时限。进程内阅读不经过 HTTP 客户端，需显式沿用它的超时。
	if native && transferTimeout == 0 {
		transferTimeout = imageTimeout
	}
	if transferTimeout > 0 {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, transferTimeout)
		defer cancel()
	}
	if native {
		key, ok := strings.CutPrefix(rawURL, jmImageReferer+"v1/media/")
		if !ok || !jmMediaKey.MatchString(key) {
			return 0, errors.New("JM 虚拟图片地址无效")
		}
		if err := ctx.Err(); err != nil {
			return 0, err
		}
		data, err := reader(ctx, rawURL)
		if ctx.Err() != nil {
			return 0, ctx.Err()
		}
		if err != nil {
			return 0, err
		}
		return copyImageContent(ctx, dst, bytes.NewReader(data), int64(len(data)))
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodGet, rawURL, nil)
	if err != nil {
		return 0, err
	}
	if isJMImageHost(req.URL) {
		return 0, errors.New("JM 虚拟图片地址不允许网络访问")
	}
	req.Header.Set("User-Agent", UserAgent)
	req.Header.Set("Accept", "image/avif,image/webp,image/apng,image/*,*/*;q=0.8")
	req.Header.Set("Accept-Language", "en-US,en;q=0.9")
	if referer != "" {
		req.Header.Set("Referer", referer)
	}

	if referer == jmImageReferer {
		if !net.ParseIP(req.URL.Hostname()).IsLoopback() || req.URL.User != nil ||
			(authorize != nil && !authorize(rawURL, req.Header)) {
			return 0, errors.New("JM 原图只允许本机提供方")
		}
		client = e.localImages
		req.Header.Del("Referer")
	}

	resp, err := client.Do(req)
	if err != nil {
		if ctx.Err() != nil {
			return 0, ctx.Err()
		}
		return 0, temporaryImageError{err}
	}
	defer func() {
		if closeErr := resp.Body.Close(); err == nil && closeErr != nil {
			n, err = 0, temporaryImageError{closeErr}
		}
	}()

	if resp.StatusCode != http.StatusOK {
		err := fmt.Errorf("HTTP %d", resp.StatusCode)
		if resp.StatusCode == http.StatusTooManyRequests || resp.StatusCode >= 500 {
			return 0, temporaryImageError{err}
		}
		return 0, err
	}
	if resp.Header.Get("Content-Range") != "" {
		return 0, errors.New("图片响应仅包含部分内容")
	}
	ct, _, _ := strings.Cut(resp.Header.Get("Content-Type"), ";")
	switch strings.ToLower(strings.TrimSpace(ct)) {
	case "text/html", "application/xhtml+xml":
		return 0, errors.New("图片响应为 HTML")
	}
	return copyImageContent(ctx, dst, resp.Body, resp.ContentLength)
}

func copyImageContent(ctx context.Context, dst io.Writer, src io.Reader, size int64) (int64, error) {
	if size > maxImageBytes {
		return 0, errImageTooLarge
	}
	// 不信任声明长度。分块传输和自动解压后的响应也要读到 EOF 或上限外的第一个字节。
	if size > 0 {
		switch buf := dst.(type) {
		case *bytes.Buffer:
			buf.Grow(int(size) + bytes.MinRead)
		case *imageBuffer:
			if size <= archiveMemoryLimit {
				buf.memory.Grow(int(size))
			}
		}
	}
	n, err := io.Copy(dst, io.LimitReader(src, maxImageBytes+1))
	if ctx.Err() != nil {
		return 0, ctx.Err()
	}
	if n > maxImageBytes {
		return 0, errImageTooLarge
	}
	if err != nil {
		var pathErr *os.PathError
		if errors.As(err, &pathErr) {
			return 0, err
		}
		return 0, temporaryImageError{err}
	}
	if n == 0 || (size >= 0 && n != size) {
		return 0, temporaryImageError{io.ErrUnexpectedEOF}
	}
	return n, nil
}

// DownloadToFile 只尝试一次，退避和暂停由队列负责。临时文件与目标同目录且独占创建。
func (e *Engine) DownloadToFile(ctx context.Context, rawURL, referer, destPath string) (int64, error) {
	return e.DownloadQueued(ctx, ctx, rawURL, referer, destPath)
}

// DownloadQueued 允许暂停撤回尚在等待主机配额的请求，不打断正在写入的图片。
func (e *Engine) DownloadQueued(ctx, queue context.Context, rawURL, referer, destPath string) (int64, error) {
	return savePage(ctx, destPath, func(f *os.File) (int64, error) {
		n, err := e.copyImage(ctx, queue, rawURL, referer, f, 18*time.Second)
		if err == nil {
			_, err = validateImage(f, n)
		}
		return n, err
	})
}

// SaveCachedPage 仅接受已由 DownloadBytes 验证的只读缓存内容。不把复用字节计为网络下载。
func SaveCachedPage(ctx context.Context, destPath string, data []byte) error {
	_, err := savePage(ctx, destPath, func(f *os.File) (int64, error) {
		n, err := f.Write(data)
		return int64(n), err
	})
	return err
}

func savePage(ctx context.Context, destPath string, write func(*os.File) (int64, error)) (int64, error) {
	f, err := os.CreateTemp(filepath.Dir(destPath), ".image-*.tmp")
	if err != nil {
		return 0, err
	}
	n, err := write(f)
	if closeErr := f.Close(); err == nil {
		err = closeErr
	}
	if err == nil {
		err = ctx.Err()
	}
	if err == nil {
		err = os.Rename(f.Name(), destPath)
	}
	if err != nil {
		_ = os.Remove(f.Name())
		return 0, err
	}
	return n, nil
}

// Probe performs a fast HEAD (fallback GET) reachability check.
func (e *Engine) Probe(ctx context.Context, sourceName, rawURL string) (bool, int, int64) {
	started := time.Now()
	client := e.ClientForSource(sourceName)

	req, err := http.NewRequestWithContext(ctx, http.MethodHead, rawURL, nil)
	if err == nil {
		req.Header.Set("User-Agent", UserAgent)
		resp, err := client.Do(req)
		if err == nil {
			code := resp.StatusCode
			_ = resp.Body.Close()
			if code != http.StatusMethodNotAllowed && code != http.StatusNotImplemented {
				return code < 400, code, time.Since(started).Milliseconds()
			}
		}
	}

	req2, err := http.NewRequestWithContext(ctx, http.MethodGet, rawURL, nil)
	if err != nil {
		return false, 0, time.Since(started).Milliseconds()
	}
	req2.Header.Set("User-Agent", UserAgent)
	resp2, err := client.Do(req2)
	if err != nil {
		return false, 0, time.Since(started).Milliseconds()
	}
	code := resp2.StatusCode
	_ = resp2.Body.Close()
	return code < 400, code, time.Since(started).Milliseconds()
}
