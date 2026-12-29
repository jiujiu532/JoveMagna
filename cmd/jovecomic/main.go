package main

import (
	"context"
	"embed"
	"flag"
	"fmt"
	"io/fs"
	"log"
	"net"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"runtime"
	"syscall"
	"time"

	"jovecomic/internal/api"
	"jovecomic/internal/config"
	"jovecomic/internal/owner"
)

//go:embed all:dist
var embeddedDist embed.FS

func main() {
	defaultHost := os.Getenv("MANGADL_HOST")
	if defaultHost == "" {
		defaultHost = "127.0.0.1"
	}
	defaultPort := os.Getenv("MANGADL_PORT")
	if defaultPort == "" {
		defaultPort = "5000"
	}

	host := flag.String("host", defaultHost, "listen host")
	port := flag.String("port", defaultPort, "listen port")
	openBrowser := flag.Bool("open", os.Getenv("MANGADL_OPEN_BROWSER") == "1", "open browser on startup")
	initOwner := flag.Bool("owner-init", false, "在本机初始化站主密码并退出")
	resetOwner := flag.Bool("owner-reset", false, "停服后在本机重设站主密码并退出")
	cert := flag.String("tls-cert", "", "HTTPS 证书链文件")
	key := flag.String("tls-key", "", "HTTPS 私钥文件")
	proxy := flag.Bool("behind-tls-proxy", false, "仅接受本机 HTTPS 反向代理转发")
	version := flag.Bool("version", false, "显示程序版本并退出")
	flag.Parse()
	if *version {
		fmt.Println("jovecomic", config.AppVersion)
		return
	}
	if flag.NArg() != 0 || (*initOwner && *resetOwner) {
		log.Fatal("参数无效，请选择一种启动方式；不要在命令行中传入口令")
	}
	if *initOwner || *resetOwner {
		if err := setupOwner(config.DefaultDir(), *resetOwner); err != nil {
			log.Fatal(err)
		}
		log.Print("站主密码已保存，请启动服务。")
		return
	}
	if err := validateTransport(*host, *cert, *key, *proxy); err != nil {
		log.Fatal(err)
	}
	account, err := owner.Open(config.DefaultDir())
	if err != nil {
		log.Fatal(err)
	}
	if !account.Configured() {
		log.Print("未设置站主密码，业务已锁定。请停服后在程序目录执行 ./jovecomic --owner-init，再启动。")
	}
	frontFS, err := fs.Sub(embeddedDist, "dist")
	if err != nil {
		log.Fatal(err)
	}
	srv := api.NewServer(frontFS, account)
	addr := net.JoinHostPort(*host, *port)
	httpServer := &http.Server{
		Addr:              addr,
		Handler:           srv.Handler(*proxy),
		ReadHeaderTimeout: 10 * time.Second,
		IdleTimeout:       90 * time.Second,
	}

	displayHost := *host
	if displayHost == "0.0.0.0" || displayHost == "::" {
		displayHost = "localhost"
	}
	scheme := "http"
	if *cert != "" {
		scheme = "https"
	}
	url := scheme + "://" + net.JoinHostPort(displayHost, *port)
	log.Printf("jovecomic v%s listening on %s (TLS proxy: %t)", config.AppVersion, url, *proxy)

	if *openBrowser && !*proxy {
		go func() {
			time.Sleep(350 * time.Millisecond)
			openURL(url)
		}()
	}

	go func() {
		sigCh := make(chan os.Signal, 1)
		signal.Notify(sigCh, os.Interrupt, syscall.SIGTERM)
		<-sigCh
		log.Println("shutting down jovecomic...")
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = httpServer.Shutdown(ctx)
	}()

	if *cert != "" {
		err = httpServer.ListenAndServeTLS(*cert, *key)
	} else {
		err = httpServer.ListenAndServe()
	}
	if err != nil && err != http.ErrServerClosed {
		log.Fatalf("server error: %v", err)
	}
}

func validateTransport(host, cert, key string, proxy bool) error {
	if (cert == "") != (key == "") {
		return fmt.Errorf("需要同时提供 --tls-cert 和 --tls-key")
	}
	if proxy && cert != "" {
		return fmt.Errorf("直接 HTTPS 与 --behind-tls-proxy 请二选一")
	}
	if cert == "" && host != "localhost" && !net.ParseIP(host).IsLoopback() {
		return fmt.Errorf("对外监听需要 HTTPS；使用本机反向代理时请监听 127.0.0.1")
	}
	return nil
}

func openURL(target string) {
	switch runtime.GOOS {
	case "windows":
		_ = exec.Command("rundll32", "url.dll,FileProtocolHandler", target).Start()
	case "darwin":
		_ = exec.Command("open", target).Start()
	default:
		_ = exec.Command("xdg-open", target).Start()
	}
}
