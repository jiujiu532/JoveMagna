package mobilecore

import (
	"context"
	"crypto/tls"
	"net"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"

	"golang.org/x/net/proxy"
)

var _ http.RoundTripper = (*dynamicJMTransport)(nil)

// dynamicJMTransport 为默认 jmgo.Client 提供支持热切换代理的线程安全传输层，
// 保证切换代理时 *jmgo.Client 实例指针恒定不变，不破坏 Album 与 Page 的归属校验。
type dynamicJMTransport struct {
	mu sync.RWMutex
	tr *http.Transport
}

func newDynamicJMTransport() *dynamicJMTransport {
	t := &dynamicJMTransport{}
	t.SetProxy("none", "", 0)
	return t
}

func (t *dynamicJMTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	t.mu.RLock()
	tr := t.tr
	t.mu.RUnlock()
	return tr.RoundTrip(req)
}

func (t *dynamicJMTransport) CloseIdleConnections() {
	t.mu.RLock()
	tr := t.tr
	t.mu.RUnlock()
	if tr != nil {
		tr.CloseIdleConnections()
	}
}

func (t *dynamicJMTransport) SetProxy(mode, host string, port int) {
	dialer := &net.Dialer{
		Timeout:   6 * time.Second,
		KeepAlive: 45 * time.Second,
	}
	tr := &http.Transport{
		ForceAttemptHTTP2:   true,
		MaxIdleConnsPerHost: 16,
		MaxConnsPerHost:     24,
		IdleConnTimeout:     90 * time.Second,
		TLSHandshakeTimeout: 6 * time.Second,
		TLSClientConfig: &tls.Config{
			MinVersion: tls.VersionTLS12,
		},
		DialContext: dialer.DialContext,
	}

	host = strings.TrimSpace(host)
	switch mode {
	case "http":
		if host != "" && port > 0 {
			proxyURL, err := url.Parse("http://" + joinProxyHostPort(host, port))
			if err == nil {
				tr.Proxy = http.ProxyURL(proxyURL)
			}
		}
	case "socks5":
		if host != "" && port > 0 {
			socksDialer, err := proxy.SOCKS5("tcp", joinProxyHostPort(host, port), nil, dialer)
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

	t.mu.Lock()
	oldTr := t.tr
	t.tr = tr
	t.mu.Unlock()

	if oldTr != nil {
		go oldTr.CloseIdleConnections()
	}
}

func joinProxyHostPort(host string, port int) string {
	if strings.HasPrefix(host, "[") && strings.HasSuffix(host, "]") {
		host = host[1 : len(host)-1]
	}
	return net.JoinHostPort(host, strconv.Itoa(port))
}
