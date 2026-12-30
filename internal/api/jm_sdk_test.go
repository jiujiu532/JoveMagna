//go:build jmsdk

package api

import (
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"flag"
	"fmt"
	"net/http"
	"net/url"
	"os/exec"
	"strconv"
	"strings"
	"testing"
	"time"

	"jovecomic/internal/cache"
	"jovecomic/internal/config"
	"jovecomic/internal/downloader"
	"jovecomic/internal/httpclient"
	"jovecomic/internal/jm"
	"jovecomic/internal/sources"
	"jovecomic/internal/store"
)

// 仅显式集成测试需要 JVM。发行包不包含测试入口，也不允许通过参数启动模拟服务。
var jmTestClasspath = flag.String("jm-test-classpath", "", "已编译的 JVM 测试类和发行库目录")

func startJMFixture(t *testing.T) Options {
	t.Helper()
	if *jmTestClasspath == "" {
		t.Fatal("需指定 -jm-test-classpath")
	}
	ctx, cancel := context.WithTimeout(t.Context(), 40*time.Second)
	cmd := exec.CommandContext(ctx, "java", "-Dfile.encoding=UTF-8", "-cp", *jmTestClasspath, "app.jovecomic.jm.LoopbackFixture")
	cmd.Dir = t.TempDir()
	in, err := cmd.StdinPipe()
	if err != nil {
		cancel()
		t.Fatal(err)
	}
	out, err := cmd.StdoutPipe()
	if err != nil {
		cancel()
		t.Fatal(err)
	}
	if err := cmd.Start(); err != nil {
		cancel()
		t.Fatal(err)
	}
	t.Cleanup(func() {
		in.Close()
		// t.Context 在清理前已取消，父子进程的测试生命周期一致。
		_ = cmd.Wait()
		cancel()
	})
	var random [32]byte
	if _, err := rand.Read(random[:]); err != nil {
		t.Fatal(err)
	}
	key := hex.EncodeToString(random[:])
	if _, err := fmt.Fprintln(in, key); err != nil {
		t.Fatal(err)
	}
	line, err := bufio.NewReader(out).ReadString('\n')
	if err != nil {
		t.Fatal("JVM 测试端未就绪，请检查类路径：", err)
	}
	port, err := strconv.ParseUint(strings.TrimSpace(line), 10, 16)
	if err != nil || port == 0 {
		t.Fatal("JVM 测试端未返回有效的回环端口")
	}
	return Options{JMProvider: fmt.Sprintf("http://127.0.0.1:%d", port), JMProviderKey: key}
}

func TestJMSDKBridge(t *testing.T) {
	options := startJMFixture(t)
	account, dir := testAccount(t)
	s := &Server{account: account, cfg: config.NewManagerAt(dir), engine: httpclient.NewEngine(2),
		imgCache: cache.NewImageCache(0, 0), favs: store.NewFavoritesStore(dir)}
	s.openPlatform(options) // 不启动其他六源或后台预热。
	s.dl = downloader.NewManager(s.engine, 1, 2)
	h := s.Handler(false)
	a, b := loginTestDevice(t, h), loginTestDevice(t, h)
	requestOwner(t, h, "GET", "/api/jm/status", "", nil, 401)
	read := func(device *http.Cookie, path string, result any) {
		t.Helper()
		r := requestOwner(t, h, "GET", "/api/"+path, "", device, 200)
		if bytes.Contains(r.Body.Bytes(), []byte(options.JMProviderKey)) || json.Unmarshal(r.Body.Bytes(), result) != nil {
			t.Fatal("不合规的公开响应：", path)
		}
	}
	var status jm.Status
	read(a, "jm/status", &status)
	if status.State != "unlinked" || status.Account != "sample" {
		t.Fatal("本人身份应先等待站主关联")
	}
	command := func(name string) string {
		return fmt.Sprintf(`{"action":%q,"operation_id":%q,"epoch":%q}`, name, "test-"+name, status.Epoch)
	}
	requestOwner(t, h, "POST", "/api/jm/action", command("link"), a, 200)
	read(b, "jm/status", &status)
	if status.State != "linked" || status.CheckedIn == nil || *status.CheckedIn {
		t.Fatal("第二台设备没有正确读取身份与签到状态")
	}
	checkin := command("checkin")
	requestOwner(t, h, "POST", "/api/jm/action", checkin, b, 200)
	requestOwner(t, h, "POST", "/api/jm/action", checkin, a, 200)
	read(a, "jm/status", &status)
	if status.CheckedIn == nil || !*status.CheckedIn {
		t.Fatal("回执与重新读取的签到状态不一致")
	}
	var found struct{ Items []sources.MangaCard }
	read(a, "jm/browse?kind=id&q=12", &found)
	const raw = "https://jmcomic.invalid/album/12"
	if len(found.Items) != 1 || found.Items[0].URL != raw || found.Items[0].Title != "合成作品" {
		t.Fatal("编号定位结果不符")
	}
	var album jm.Album
	read(b, "jm/album?id=12", &album)
	if album.Favorited == nil || !*album.Favorited || s.favs.Count() != 0 {
		t.Fatal("JM 收藏与本站书架未保持分离")
	}
	var detail struct{ Chapters []sources.Chapter }
	read(b, "manga?url="+url.QueryEscape(raw), &detail)
	if len(detail.Chapters) != 1 || detail.Chapters[0].URL != raw+"/chapter/91" {
		t.Fatal("SDK 目录与作品身份不符")
	}
	var list struct{ Images []string }
	read(b, "chapter-images?url="+url.QueryEscape(detail.Chapters[0].URL), &list)
	if len(list.Images) != 1 || !strings.HasPrefix(list.Images[0], options.JMProvider+"/v1/media/") {
		t.Fatal("正文未走本站本机通道")
	}
	picture := requestOwner(t, h, "GET", "/api/img-proxy?reader=1&source=JMComic&url="+url.QueryEscape(list.Images[0]), "", b, 200)
	body, _ := json.Marshal(map[string]any{"manga_url": raw, "title": "合成作品", "source": "JMComic", "chapters": detail.Chapters})
	zip := requestOwner(t, h, "POST", "/api/download/zip", string(body), a, 200)
	if pages := baselineZipFiles(t, zip.Body.Bytes()); len(pages) != 1 || !bytes.Equal(pages[0].data, picture.Body.Bytes()) {
		t.Fatal("原图与 ZIP 不一致")
	}
	updates := s.dl.Subscribe()
	defer s.dl.Unsubscribe(updates)
	requestOwner(t, h, "POST", "/api/download", string(body), a, 200)
	timeout := time.After(5 * time.Second)
	for s.dl.Status().Done != 1 {
		select {
		case <-updates:
		case <-timeout:
			t.Fatal("JVM 章节未能完整落盘")
		}
	}
	pages := baselineDiskFiles(t, s.cfg.Get().DownloadDir)
	if len(pages) != 1 || !strings.HasSuffix(pages[0].name, ".png") || !bytes.Equal(pages[0].data, picture.Body.Bytes()) {
		t.Fatal("缓存复用后落盘的文件类型或原始字节不符")
	}
	selection := fmt.Sprintf(`"folder":"","group":"待看","page":1,"epoch":%q`, status.Epoch)
	preview := requestOwner(t, h, "POST", "/api/jm/import", `{"action":"preview",`+selection+`}`, a, 200)
	var result jm.ImportResult
	if json.Unmarshal(preview.Body.Bytes(), &result) != nil || result.Added != 1 || result.PreviewID == "" || s.favs.Count() != 0 {
		t.Fatal("预览不应写入书架")
	}
	confirm := fmt.Sprintf(`{"action":"confirm","preview_id":%q,%s}`, result.PreviewID, selection)
	requestOwner(t, h, "POST", "/api/jm/import", confirm, b, 200)
	requestOwner(t, h, "POST", "/api/jm/action", command("unlink"), a, 200)
	requestOwner(t, h, "POST", "/api/jm/action", checkin, b, 409)
	read(b, "jm/status", &status)
	if status.State != "unlinked" || status.Account != "" || !s.favs.IsFavorited(raw) {
		t.Fatal("解绑未同步或误删了已导入的书架项")
	}
}
