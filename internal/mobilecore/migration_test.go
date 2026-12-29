package mobilecore

import (
	"bytes"
	"compress/gzip"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"
)

func migrationVarint(field int, value uint64) []byte {
	return binary.AppendUvarint(binary.AppendUvarint(nil, uint64(field)<<3), value)
}

func migrationMessage(field int, values ...[]byte) []byte {
	data := bytes.Join(values, nil)
	return append(binary.AppendUvarint(binary.AppendUvarint(nil, uint64(field)<<3|2), uint64(len(data))), data...)
}

func migrationGzip(t *testing.T, data []byte) []byte {
	t.Helper()
	var buf bytes.Buffer
	w := gzip.NewWriter(&buf)
	_, err := w.Write(data)
	baselineCheck(t, err)
	baselineCheck(t, w.Close())
	return buf.Bytes()
}

func migrationProtoFixture() []byte {
	const extension = 9223372036854775806
	text := func(field int, value string) []byte { return migrationMessage(field, []byte(value)) }
	chapter := migrationMessage(16, text(1, "/chapter/3"), text(2, "第3话"), migrationVarint(4, 1), migrationVarint(5, 1),
		binary.LittleEndian.AppendUint32([]byte{9<<3 | 5}, math.Float32bits(3)), text(15, "3"), text(16, "甲组"), text(17, "zh"))
	book := migrationMessage(1, migrationVarint(1, extension), text(2, "/book"), text(3, "测试漫画"), chapter,
		migrationVarint(17, 0), migrationMessage(17, []byte{5}), migrationMessage(16, text(1, "/chapter/1"), text(2, "第1话")))
	return bytes.Join([][]byte{book, migrationMessage(2, text(1, "慢慢看"), migrationVarint(3, 111)),
		migrationMessage(2, text(1, "科幻"), migrationVarint(2, 5), migrationVarint(3, 222)),
		migrationMessage(101, text(1, "测试来源"), migrationVarint(2, extension)),
		migrationMessage(104, []byte("不可导入的偏好")), binary.LittleEndian.AppendUint64([]byte{7<<3 | 1}, 42)}, nil)
}

func TestMigrationProtoAndLegacyJSON(t *testing.T) {
	raw := migrationProtoFixture()
	for _, data := range [][]byte{raw, migrationGzip(t, raw)} {
		books, err := parseMigrationBackup(data)
		baselineCheck(t, err)
		if len(books) != 1 || books[0].Source != "9223372036854775806" || books[0].SourceName != "测试来源" ||
			!slices.Equal(books[0].Categories, []string{"慢慢看", "科幻"}) || len(books[0].Chapters) != 2 {
			t.Fatalf("来源 ID 精度或乱序分类引用错误：%+v", books)
		}
		ch := books[0].Chapters[0]
		if !ch.Read || !ch.Bookmark || ch.Number != "3" || ch.Scanlator != "甲组" || ch.Language != "zh" || books[0].Chapters[1].Read {
			t.Fatalf("章节字段错误：%+v", books[0].Chapters)
		}
	}
	legacy := []byte(`{"version":2,"mangas":[{"manga":["/a","旧档",9223372036854775806,0,0],"chapters":[["/a/1",true,10,false],["/a/2",false,0,true]],"categories":["收藏"]}],"sources":["9223372036854775806:旧站"],"categories":[["收藏",0]]}`)
	books, err := parseMigrationBackup(legacy)
	baselineCheck(t, err)
	b := books[0]
	if b.SourceName != "旧站" || b.Source != "9223372036854775806" || b.Title != "旧档" || b.item().Bookmarks != 1 || b.item().Read != 1 ||
		!b.Chapters[0].Untitled || !b.Chapters[1].Bookmark || b.Chapters[0].URL != "/a/1" || b.Categories[0] != "收藏" {
		t.Fatalf("旧档身份或读标丢失：%+v", b)
	}
	object := []byte(`{"backupManga":[{"source":42,"title":"转存","url":"/b","categories":[3],"chapters":[{"name":"第5话","chapterNumber":5.0,"read":true}]}],"backupSources":[{"sourceId":42,"name":"显示名"}],"backupCategories":[{"name":"旧书","order":3}]}`)
	books, err = parseMigrationBackup(migrationGzip(t, object))
	baselineCheck(t, err)
	if books[0].SourceName != "显示名" || !slices.Equal(books[0].Categories, []string{"旧书"}) || !books[0].Chapters[0].Read {
		t.Fatalf("对象备份解析失败：%+v", books)
	}
}

func TestMigrationMalformedAndLimits(t *testing.T) {
	good := migrationProtoFixture()
	gz := migrationGzip(t, good)
	broken := slices.Clone(gz)
	broken[len(broken)-5] ^= 1
	many := `{"mangas":[{"source":1,"title":"长章","url":"/b","chapters":[` + strings.Repeat(`{"name":"a"},`, migrationMaxPerBook) + `{"name":"z"}]}]}`
	for name, data := range map[string][]byte{
		"empty": nil, "noBooks": []byte(`{"mangas":[]}`), "nullBook": []byte(`{"mangas":[null]}`),
		"truncated": good[:len(good)-1], "wrongWire": migrationVarint(1, 1), "badTag": {0}, "group": {11},
		"overlongVarint": bytes.Repeat([]byte{0xff}, 12), "lengthOverflow": binary.AppendUvarint([]byte{10}, math.MaxUint64),
		"badPacked":    migrationMessage(1, migrationVarint(1, 2), migrationMessage(2, []byte("/b")), migrationMessage(3, []byte("title")), migrationMessage(17, []byte{255})),
		"trailingGzip": append(slices.Clone(gz), 1), "twoMembers": append(slices.Clone(gz), gz...), "badCRC": broken,
		"trailingJSON": []byte(`{"mangas":[{"source":1,"title":"书","url":"/a"}]} {}`),
		"missingURL":   []byte(`{"mangas":[{"title":"缺身份","source":1}]}`), "tooMany": []byte(many),
		"largeInput": make([]byte, maxBackupPayloadBytes+1), "inflatedLimit": migrationGzip(t, make([]byte, migrationMaxBytes+1)),
	} {
		t.Run(name, func(t *testing.T) {
			if books, err := parseMigrationBackup(data); !errors.Is(err, errLibraryInvalid) || len(books) != 0 {
				t.Fatalf("损坏或超限的备份通过解析：%v", err)
			}
		})
	}
}

const migrationTestID = "0123456789abcdef0123456789abcdef"

func migrationInput(t *testing.T, s *Service, data []byte) string {
	t.Helper()
	dir := filepath.Join(s.store.Root(), "exchange")
	baselineCheck(t, os.MkdirAll(dir, 0o700))
	file := filepath.Join(dir, migrationTestID)
	baselineCheck(t, os.WriteFile(file, data, 0o600))
	return file
}

func migrationHTTP(t *testing.T, s *Service, endpoint, body string, status int, dst any) {
	t.Helper()
	mux := http.NewServeMux()
	(&Server{svc: s}).registerRoutes(mux)
	method := http.MethodPost
	if endpoint == "books" && body == "" {
		method = http.MethodGet
	}
	w := httptest.NewRecorder()
	mux.ServeHTTP(w, httptest.NewRequest(method, "/v1/migration/"+endpoint, strings.NewReader(body)))
	if w.Code != status || !strings.Contains(w.Header().Get("Content-Type"), "application/json") || !json.Valid(w.Body.Bytes()) {
		t.Fatalf("%s 期望 %d，实际 %d，%s", endpoint, status, w.Code, w.Body.String())
	}
	if status != 200 {
		var failure struct{ Code, Error string }
		baselineCheck(t, json.Unmarshal(w.Body.Bytes(), &failure))
		if failure.Error == "" || failure.Code == "" || strings.Contains(failure.Error, s.store.Root()) {
			t.Fatalf("错误格式错误：%s", w.Body.String())
		}
	}
	if dst != nil {
		baselineCheck(t, json.Unmarshal(w.Body.Bytes(), dst))
	}
}

func TestMigrationPrivateFileAndConfirm(t *testing.T) {
	s, src := newCatalogFixture(t, 0)
	for _, id := range []string{"", "..", "../" + migrationTestID, strings.ToUpper(migrationTestID), migrationTestID + ".gz", migrationTestID[:31]} {
		migrationHTTP(t, s, "preview", fmt.Sprintf(`{"fileId":%q}`, id), 400, nil)
	}
	migrationHTTP(t, s, "books", `{}`, 405, nil)
	migrationHTTP(t, s, "preview", `{"path":"/other"}`, 400, nil)
	migrationHTTP(t, s, "preview", `{"fileId":"`+migrationTestID+`"} {}`, 400, nil)
	if _, err := os.Stat(filepath.Join(s.store.Root(), "exchange")); !os.IsNotExist(err) {
		t.Fatal("预览不得新建交换目录")
	}
	file := migrationInput(t, s, migrationGzip(t, migrationProtoFixture()))
	previewRequest := `{"fileId":"` + migrationTestID + `"}`
	var preview migrationPreview
	migrationHTTP(t, s, "preview", previewRequest, 200, &preview)
	if preview.PreviewID == "" || preview.Added != 1 || preview.Unknown != 1 || preview.Total != 1 || preview.Duplicates != 0 ||
		len(preview.Items) != 1 || preview.Items[0].Chapters != 2 || preview.Items[0].Read != 1 || preview.Items[0].Bookmarks != 1 {
		t.Fatalf("预览错误：%+v", preview)
	}
	migrationHTTP(t, s, "apply", `{"previewId":"wrong"}`, 409, nil)
	if _, err := os.Stat(filepath.Join(s.store.Root(), migrationFile)); !os.IsNotExist(err) {
		t.Fatal("确认前写入待匹配库")
	}
	baselineCheck(t, os.WriteFile(file, []byte(`{"mangas":[]}`), 0o600))
	var applied migrationImportResult
	for range 2 {
		migrationHTTP(t, s, "apply", fmt.Sprintf(`{"previewId":%q}`, preview.PreviewID), 200, &applied)
		if applied.Added != 1 || applied.Duplicates != 0 {
			t.Fatalf("确认重放结果变化：%+v", applied)
		}
	}
	var listing struct{ Items []migrationItem }
	migrationHTTP(t, s, "books", "", 200, &listing)
	if len(listing.Items) != 1 || listing.Items[0].ID != preview.Items[0].ID || listing.Items[0].Title != "测试漫画" || listing.Items[0].Read != 1 || len(s.store.ListShelf()) != 0 || src.detailCalls.Load() != 0 {
		t.Fatalf("确认串档或生成了虚假藏书：%+v", listing)
	}
	data, err := os.ReadFile(filepath.Join(s.store.Root(), migrationFile))
	baselineCheck(t, err)
	if bytes.Contains(data, []byte("不可导入的偏好")) || !bytes.Contains(data, []byte("/chapter/3")) {
		t.Fatal("待匹配库未保留章节身份或混入偏好")
	}
	migrationInput(t, s, migrationProtoFixture())
	migrationHTTP(t, s, "preview", previewRequest, 200, &preview)
	if preview.Added != 0 || preview.Duplicates != 1 {
		t.Fatal("导入同一本书未去重")
	}
	s.migrations.pending.expiresAt = time.Now().Add(-time.Second)
	migrationHTTP(t, s, "apply", fmt.Sprintf(`{"previewId":%q}`, preview.PreviewID), 409, nil)
	link := filepath.Join(filepath.Dir(file), strings.Repeat("a", 32))
	if err := os.Link(file, link); err == nil {
		if _, err := readMigrationFile(s.store.Root(), filepath.Base(link)); !errors.Is(err, errLibraryInvalid) {
			t.Fatal("允许多链接交换文件")
		}
	}
}
