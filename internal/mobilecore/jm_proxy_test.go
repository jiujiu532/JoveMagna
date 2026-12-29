package mobilecore

import (
	"bufio"
	"context"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"jmgo.invalid/jmgo"
	"jovecomic/internal/sources"
)

type stubProxy struct {
	ln              net.Listener
	port            int
	forwardLoopback bool

	mu      sync.Mutex
	targets []string
	conns   map[net.Conn]struct{}
	wg      sync.WaitGroup
}

func (p *stubProxy) trackConn(c net.Conn, active bool) {
	p.mu.Lock()
	if p.conns == nil {
		p.conns = make(map[net.Conn]struct{})
	}
	if active {
		p.conns[c] = struct{}{}
	} else {
		delete(p.conns, c)
	}
	p.mu.Unlock()
}

func (p *stubProxy) closeAll() {
	_ = p.ln.Close()
	p.mu.Lock()
	for c := range p.conns {
		_ = c.Close()
	}
	p.mu.Unlock()
	p.wg.Wait()
}

func (p *stubProxy) record(target string) {
	p.mu.Lock()
	p.targets = append(p.targets, target)
	p.mu.Unlock()
}

func (p *stubProxy) Targets() []string {
	p.mu.Lock()
	defer p.mu.Unlock()
	return slices.Clone(p.targets)
}

func (p *stubProxy) Count() int {
	p.mu.Lock()
	defer p.mu.Unlock()
	return len(p.targets)
}

func startStubHTTPProxy(t *testing.T, forwardLoopback bool) *stubProxy {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("启动 HTTP 代理桩失败: %v", err)
	}
	p := &stubProxy{
		ln:              ln,
		port:            ln.Addr().(*net.TCPAddr).Port,
		forwardLoopback: forwardLoopback,
	}
	t.Cleanup(p.closeAll)

	p.wg.Add(1)
	go func() {
		defer p.wg.Done()
		directTr := &http.Transport{}
		defer directTr.CloseIdleConnections()

		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			p.trackConn(conn, true)
			p.wg.Add(1)
			go func(c net.Conn) {
				defer p.wg.Done()
				defer func() {
					p.trackConn(c, false)
					_ = c.Close()
				}()
				_ = c.SetDeadline(time.Now().Add(3 * time.Second))

				br := bufio.NewReader(c)
				req, err := http.ReadRequest(br)
				if err != nil {
					return
				}

				if req.Method == http.MethodConnect {
					target := req.Host
					p.record(target)
					host, _, splitErr := net.SplitHostPort(target)
					if p.forwardLoopback && splitErr == nil && host == "127.0.0.1" {
						up, dialErr := net.DialTimeout("tcp", target, 2*time.Second)
						if dialErr == nil {
							defer up.Close()
							_, _ = io.WriteString(c, "HTTP/1.1 200 Connection Established\r\n\r\n")
							pipeBidirectional(c, up)
							return
						}
					}
					_, _ = io.WriteString(c, "HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
					return
				}

				target := req.URL.Host
				if target == "" {
					target = req.Host
				}
				if _, _, splitErr := net.SplitHostPort(target); splitErr != nil && target != "" {
					target = net.JoinHostPort(target, "80")
				}
				p.record(target)

				host, _, splitErr := net.SplitHostPort(target)
				if p.forwardLoopback && splitErr == nil && host == "127.0.0.1" {
					outReq, cloneErr := http.NewRequestWithContext(context.Background(), req.Method, req.URL.String(), req.Body)
					if cloneErr == nil {
						outReq.Header = req.Header.Clone()
						resp, doErr := directTr.RoundTrip(outReq)
						if doErr == nil {
							defer resp.Body.Close()
							_ = resp.Write(c)
							return
						}
					}
				}
				_, _ = io.WriteString(c, "HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
			}(conn)
		}
	}()
	return p
}

func startStubSOCKS5Proxy(t *testing.T, forwardLoopback bool) *stubProxy {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("启动 SOCKS5 代理桩失败: %v", err)
	}
	p := &stubProxy{
		ln:              ln,
		port:            ln.Addr().(*net.TCPAddr).Port,
		forwardLoopback: forwardLoopback,
	}
	t.Cleanup(p.closeAll)

	p.wg.Add(1)
	go func() {
		defer p.wg.Done()
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			p.trackConn(conn, true)
			p.wg.Add(1)
			go func(c net.Conn) {
				defer p.wg.Done()
				defer func() {
					p.trackConn(c, false)
					_ = c.Close()
				}()
				_ = c.SetDeadline(time.Now().Add(3 * time.Second))

				var greetHdr [2]byte
				if _, err := io.ReadFull(c, greetHdr[:]); err != nil || greetHdr[0] != 0x05 || greetHdr[1] == 0 {
					return
				}
				methods := make([]byte, int(greetHdr[1]))
				if _, err := io.ReadFull(c, methods); err != nil {
					return
				}
				if _, err := c.Write([]byte{0x05, 0x00}); err != nil {
					return
				}

				var reqHdr [4]byte
				if _, err := io.ReadFull(c, reqHdr[:]); err != nil || reqHdr[0] != 0x05 || reqHdr[1] != 0x01 {
					return
				}

				var host string
				switch reqHdr[3] {
				case 0x01:
					var ip4 [4]byte
					if _, err := io.ReadFull(c, ip4[:]); err != nil {
						return
					}
					host = net.IP(ip4[:]).String()
				case 0x03:
					var n [1]byte
					if _, err := io.ReadFull(c, n[:]); err != nil || n[0] == 0 {
						return
					}
					domain := make([]byte, int(n[0]))
					if _, err := io.ReadFull(c, domain); err != nil {
						return
					}
					host = string(domain)
				case 0x04:
					var ip6 [16]byte
					if _, err := io.ReadFull(c, ip6[:]); err != nil {
						return
					}
					host = net.IP(ip6[:]).String()
				default:
					return
				}

				var portBuf [2]byte
				if _, err := io.ReadFull(c, portBuf[:]); err != nil {
					return
				}
				port := int(binary.BigEndian.Uint16(portBuf[:]))
				target := net.JoinHostPort(host, strconv.Itoa(port))
				p.record(target)

				if p.forwardLoopback && host == "127.0.0.1" {
					up, dialErr := net.DialTimeout("tcp", target, 2*time.Second)
					if dialErr == nil {
						defer up.Close()
						if _, err := c.Write([]byte{0x05, 0x00, 0x00, 0x01, 127, 0, 0, 1, 0, 0}); err != nil {
							return
						}
						pipeBidirectional(c, up)
						return
					}
				}
				// REP=0x05 (Connection refused)，无需任何外网连接即可完成握手记录。
				_, _ = c.Write([]byte{0x05, 0x05, 0x00, 0x01, 0, 0, 0, 0, 0, 0})
			}(conn)
		}
	}()
	return p
}

func pipeBidirectional(a, b net.Conn) {
	var wg sync.WaitGroup
	wg.Add(2)
	copySide := func(dst, src net.Conn) {
		defer wg.Done()
		_, _ = io.Copy(dst, src)
		if tc, ok := dst.(*net.TCPConn); ok {
			_ = tc.CloseWrite()
		}
	}
	go copySide(a, b)
	go copySide(b, a)
	wg.Wait()
}

func patchServerProxySettings(t *testing.T, srv *Server, client *http.Client, baseRevision int, mode, host string, port int) AppSettings {
	t.Helper()
	payload := fmt.Sprintf(
		`{"baseRevision":%d,"changes":{"proxyMode":%q,"proxyHost":%q,"proxyPort":%d}}`,
		baseRevision, mode, host, port,
	)
	req, err := http.NewRequest(http.MethodPatch, "http://"+srv.Addr()+"/v1/settings", strings.NewReader(payload))
	if err != nil {
		t.Fatalf("构造 PATCH 请求失败: %v", err)
	}
	req.Header.Set("X-Jove-Token", srv.Token())
	req.Header.Set("Content-Type", "application/json")

	resp, err := client.Do(req)
	if err != nil {
		t.Fatalf("发送 PATCH /v1/settings 失败: %v", err)
	}
	defer resp.Body.Close()

	raw, err := io.ReadAll(resp.Body)
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("PATCH /v1/settings 状态异常: status=%d err=%v body=%s", resp.StatusCode, err, string(raw))
	}
	var saved AppSettings
	if err := json.Unmarshal(raw, &saved); err != nil {
		t.Fatalf("解析 PATCH /v1/settings 响应失败: %v body=%s", err, string(raw))
	}
	return saved
}

func currentJMClientPtr(svc *Service) *jmgo.Client {
	svc.jmMu.RLock()
	defer svc.jmMu.RUnlock()
	return svc.jmClient
}

func TestJMProxyStartupAndDynamicSettingsSwitch(t *testing.T) {
	httpProxy1 := startStubHTTPProxy(t, false)
	httpProxy2 := startStubHTTPProxy(t, false)
	socksProxy := startStubSOCKS5Proxy(t, false)

	root := t.TempDir()
	initialSettings := fmt.Sprintf(
		`{"schemaVersion":1,"revision":1,"proxyMode":"http","proxyHost":"127.0.0.1","proxyPort":%d}`,
		httpProxy1.port,
	)
	if err := os.WriteFile(filepath.Join(root, "settings.json"), []byte(initialSettings), 0o600); err != nil {
		t.Fatalf("写入初始 settings.json 失败: %v", err)
	}

	srv, err := StartServer(ServiceOptions{
		DataDir:        root,
		GeneralSources: []sources.Source{},
	})
	if err != nil {
		t.Fatalf("启动 Server 失败: %v", err)
	}
	t.Cleanup(srv.Stop)

	svc := srv.Service()
	initialPtr := currentJMClientPtr(svc)
	if initialPtr == nil {
		t.Fatal("默认 jmClient 不应为 nil")
	}

	localAPIClient := &http.Client{
		Transport: &http.Transport{},
		Timeout:   5 * time.Second,
	}
	t.Cleanup(localAPIClient.CloseIdleConnections)

	exerciseJMRequests := func(bookID string) []string {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()

		_ = svc.ProbeSource(ctx, JMSourceID)
		_ = svc.Discover(ctx, JMSourceID, "popular", 1)
		_, _ = svc.GetDetail(ctx, JMSourceID, bookID)
		_, _ = svc.GetChapterManifest(ctx, JMSourceID, bookID, bookID, "第 1 话")
		_, _, _ = svc.FetchCover(ctx, JMSourceID, bookID, "jm-cover://"+bookID, "")

		return []string{
			"18comic.vip:443",
			"18comic.vip:443",
			"18comic.vip:443",
			"18comic.vip:443",
			"cdn-msp.jmapiproxy1.cc:443",
		}
	}

	// 1) 启动配置 http 代理（httpProxy1）：探测、浏览、详情、章节、封面均命中 HTTP CONNECT 代理。
	wantTargets := exerciseJMRequests("420001")
	if got := httpProxy1.Targets(); !reflect.DeepEqual(got, wantTargets) {
		t.Fatalf("启动 HTTP 代理命中记录不符: got=%v, want=%v", got, wantTargets)
	}
	if httpProxy2.Count() != 0 || socksProxy.Count() != 0 {
		t.Fatalf("未启用代理不应被命中: httpProxy2=%d socksProxy=%d", httpProxy2.Count(), socksProxy.Count())
	}

	// 2) 通过 PATCH /v1/settings 动态切换到另一端口的 http 代理（httpProxy2）。
	savedHTTP2 := patchServerProxySettings(t, srv, localAPIClient, 1, "http", "127.0.0.1", httpProxy2.port)
	if savedHTTP2.Revision != 2 || savedHTTP2.ProxyMode != "http" || savedHTTP2.ProxyPort != httpProxy2.port {
		t.Fatalf("切换至 httpProxy2 设置返回值异常: %+v", savedHTTP2)
	}
	if ptr := currentJMClientPtr(svc); ptr != initialPtr {
		t.Fatalf("切换 HTTP 代理后 jmClient 指针被替换: before=%p after=%p", initialPtr, ptr)
	}

	wantTargets2 := exerciseJMRequests("420002")
	if got := httpProxy2.Targets(); !reflect.DeepEqual(got, wantTargets2) {
		t.Fatalf("切换后新 HTTP 代理命中记录不符: got=%v, want=%v", got, wantTargets2)
	}
	if httpProxy1.Count() != len(wantTargets) {
		t.Fatalf("切换后旧 HTTP 代理计数不应继续增长: got=%d, want=%d", httpProxy1.Count(), len(wantTargets))
	}
	if socksProxy.Count() != 0 {
		t.Fatalf("未切换到 SOCKS5 前不应命中 socksProxy: got=%d", socksProxy.Count())
	}

	// 3) 通过 PATCH /v1/settings 动态切换到 socks5 代理（socksProxy）。
	savedSOCKS := patchServerProxySettings(t, srv, localAPIClient, 2, "socks5", "127.0.0.1", socksProxy.port)
	if savedSOCKS.Revision != 3 || savedSOCKS.ProxyMode != "socks5" || savedSOCKS.ProxyPort != socksProxy.port {
		t.Fatalf("切换至 socksProxy 设置返回值异常: %+v", savedSOCKS)
	}
	if ptr := currentJMClientPtr(svc); ptr != initialPtr {
		t.Fatalf("切换 SOCKS5 代理后 jmClient 指针被替换: before=%p after=%p", initialPtr, ptr)
	}

	wantTargets3 := exerciseJMRequests("420003")
	if got := socksProxy.Targets(); !reflect.DeepEqual(got, wantTargets3) {
		t.Fatalf("切换后 SOCKS5 代理命中记录不符: got=%v, want=%v", got, wantTargets3)
	}
	if httpProxy1.Count() != len(wantTargets) || httpProxy2.Count() != len(wantTargets2) {
		t.Fatalf("切换至 SOCKS5 后旧 HTTP 代理计数不应增长: http1=%d http2=%d", httpProxy1.Count(), httpProxy2.Count())
	}
}

func TestDynamicJMTransportLoopbackForwardingAndNoneMode(t *testing.T) {
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = io.WriteString(w, "ok:"+r.URL.Path)
	}))
	t.Cleanup(upstream.Close)

	httpProxy := startStubHTTPProxy(t, true)
	socksProxy := startStubSOCKS5Proxy(t, true)

	jmTr := newDynamicJMTransport()
	t.Cleanup(jmTr.CloseIdleConnections)
	client := &http.Client{Transport: jmTr, Timeout: 5 * time.Second}

	fetch := func(path string) string {
		t.Helper()
		resp, err := client.Get(upstream.URL + path)
		if err != nil {
			t.Fatalf("请求 %s 失败: %v", path, err)
		}
		defer resp.Body.Close()
		body, err := io.ReadAll(resp.Body)
		if err != nil || resp.StatusCode != http.StatusOK {
			t.Fatalf("响应 %s 异常: status=%d err=%v", path, resp.StatusCode, err)
		}
		return string(body)
	}

	jmTr.SetProxy("http", "127.0.0.1", httpProxy.port)
	if got := fetch("/via-http"); got != "ok:/via-http" || httpProxy.Count() != 1 || socksProxy.Count() != 0 {
		t.Fatalf("HTTP 代理转发结果异常: body=%q http=%d socks=%d", got, httpProxy.Count(), socksProxy.Count())
	}

	jmTr.SetProxy("socks5", "127.0.0.1", socksProxy.port)
	if got := fetch("/via-socks5"); got != "ok:/via-socks5" || httpProxy.Count() != 1 || socksProxy.Count() != 1 {
		t.Fatalf("SOCKS5 代理转发结果异常: body=%q http=%d socks=%d", got, httpProxy.Count(), socksProxy.Count())
	}

	jmTr.SetProxy("none", "", 0)
	if got := fetch("/direct"); got != "ok:/direct" || httpProxy.Count() != 1 || socksProxy.Count() != 1 {
		t.Fatalf("none 直连结果异常: body=%q http=%d socks=%d", got, httpProxy.Count(), socksProxy.Count())
	}

	// 并发切换代理与收发请求，确保 dynamicJMTransport 读写锁无竞态。
	var wg sync.WaitGroup
	for i := 0; i < 6; i++ {
		wg.Add(1)
		go func(worker int) {
			defer wg.Done()
			for step := 0; step < 8; step++ {
				switch (worker + step) % 3 {
				case 0:
					jmTr.SetProxy("http", "127.0.0.1", httpProxy.port)
				case 1:
					jmTr.SetProxy("socks5", "127.0.0.1", socksProxy.port)
				default:
					jmTr.SetProxy("none", "", 0)
				}
				if got := fetch("/concurrent"); got != "ok:/concurrent" {
					t.Errorf("并发请求响应异常: %q", got)
					return
				}
			}
		}(i)
	}
	wg.Wait()
}

type jmProxyTestRoundTripFunc func(*http.Request) (*http.Response, error)

func (f jmProxyTestRoundTripFunc) RoundTrip(req *http.Request) (*http.Response, error) {
	return f(req)
}

func TestNewServicePreservesInjectedJMClient(t *testing.T) {
	httpProxy := startStubHTTPProxy(t, false)
	customTr := jmProxyTestRoundTripFunc(func(req *http.Request) (*http.Response, error) {
		return nil, context.Canceled
	})
	customJM, err := jmgo.NewClient(jmgo.Options{Media: true, Transport: customTr})
	if err != nil {
		t.Fatalf("创建自定义 JMClient 失败: %v", err)
	}

	root := t.TempDir()
	initialSettings := fmt.Sprintf(
		`{"schemaVersion":1,"revision":1,"proxyMode":"http","proxyHost":"127.0.0.1","proxyPort":%d}`,
		httpProxy.port,
	)
	if err := os.WriteFile(filepath.Join(root, "settings.json"), []byte(initialSettings), 0o600); err != nil {
		t.Fatal(err)
	}

	srv, err := StartServer(ServiceOptions{
		DataDir:        root,
		GeneralSources: []sources.Source{},
		JMClient:       customJM,
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(srv.Stop)

	svc := srv.Service()
	if got := currentJMClientPtr(svc); got != customJM {
		t.Fatalf("注入的 JMClient 被覆盖: got=%p want=%p", got, customJM)
	}

	localAPIClient := &http.Client{Transport: &http.Transport{}, Timeout: 5 * time.Second}
	t.Cleanup(localAPIClient.CloseIdleConnections)

	_ = patchServerProxySettings(t, srv, localAPIClient, 1, "none", "", 0)
	if got := currentJMClientPtr(svc); got != customJM {
		t.Fatalf("动态切换代理后注入的 JMClient 不应变化: got=%p want=%p", got, customJM)
	}
	_ = svc.ProbeSource(context.Background(), JMSourceID)
	if httpProxy.Count() != 0 {
		t.Fatalf("显式注入自定义 JMClient 时不应走默认代理: count=%d", httpProxy.Count())
	}
}
