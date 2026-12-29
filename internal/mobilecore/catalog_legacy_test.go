package mobilecore

import (
	"bytes"
	"errors"
	"os"
	"path/filepath"
	"testing"

	"jovecomic/internal/sources"
)

func TestCatalogLegacyResumeAfterRefresh(t *testing.T) {
	for _, keyed := range []bool{false, true} {
		name := "旧位置"
		if keyed {
			name = "离线重存位置和书签"
		}
		t.Run(name, func(t *testing.T) {
			s, src := newCatalogFixture(t, 1)
			key := BookKey("fixture", "book")
			old := MangaDetail{SourceID: "fixture", BookID: "book", BookKey: key, Title: "目录样书",
				Chapters: []ChapterSummary{{ID: "c1", Title: src.chapters[0].Title}}}
			baselineCheck(t, s.store.SaveBookMeta(old))
			image := makeSamplePNG(t, 2, 30)
			addOfflineReadChapter(t, s, old.SourceID, old.BookID, "c1", 0, image)
			d, ok := s.OfflineDetail(old.SourceID, old.BookID, "c1")
			if !ok || len(d.Chapters) != 1 || !d.Chapters[0].Downloaded {
				t.Fatal("旧版离线目录不可读")
			}
			ch := d.Chapters[0]
			a := ReadingAnchor{SourceID: old.SourceID, BookID: old.BookID, BookKey: key, ChapterID: ch.ID,
				ChapterTitle: ch.Title, ImageID: "p001", TotalInChapter: 1, RelativeOffset: .62}
			if keyed {
				a.ChapterKey, a.EditionKey = ch.ChapterKey, ch.EditionKey
				baselineCheck(t, s.changeChapters(catalogCommand(d, "bookmark", ch)))
				baselineCheck(t, s.changeChapters(catalogCommand(d, "autoProgress", ch)))
			}
			baselineCheck(t, s.store.SaveProgress(a, old.Title, "", ""))
			for _, id := range []string{"42", "43"} {
				src.detail.MangaID = id
				next := fixtureDetail(t, s, true)
				if len(next.Chapters) != 2 || next.Anchor == nil || next.Anchor.ChapterKey != ch.ChapterKey ||
					next.Chapters[0].Downloaded || next.Chapters[0].Bookmarked || next.Chapters[0].ReadState != "unread" ||
					next.Chapters[1].ChapterKey != ch.ChapterKey || !next.Chapters[1].Downloaded || next.Chapters[1].Bookmarked != keyed ||
					(keyed && next.Chapters[1].ReadState != "inProgress") {
					t.Fatalf("新目录认领了旧副本，或旧版位置、书签和读标失效：%+v", next.Chapters)
				}
				if _, err := s.downloader.enqueue(EnqueueDownloadRequest{SourceID: old.SourceID, BookID: old.BookID, Chapters: next.Chapters[:1]}); !errors.Is(err, errLibraryConflict) {
					t.Fatal("不得重下同址新版本覆盖无键旧副本")
				}
			}
			_, err := s.SetSourceEnabled(old.SourceID, false)
			baselineCheck(t, err)
			reopened, err := NewService(ServiceOptions{DataDir: s.store.Root(), GeneralSources: []sources.Source{src}})
			baselineCheck(t, err)
			defer reopened.Close()
			offline, ok := reopened.OfflineDetail(old.SourceID, old.BookID, "")
			if !ok || offline.Anchor == nil || offline.Anchor.RelativeOffset != .62 || offline.Anchor.ChapterKey != ch.ChapterKey || offline.Anchor.EditionKey != ch.EditionKey {
				t.Fatal("重开禁源后未能恢复 62% 的旧位置")
			}
			stored, _ := reopened.store.GetAnchor(key)
			if stored == nil || stored.ChapterKey != a.ChapterKey || stored.EditionKey != a.EditionKey {
				t.Fatal("只读兼容路径重写了原始进度")
			}
			if _, err := reopened.chapterManifest(t.Context(), old.SourceID, old.BookID, offline.Chapters[0]); err == nil {
				t.Fatal("同址正式版不应读到旧原图")
			}
			books := reopened.downloader.Overview(0).OfflineBooks
			if len(books) != 1 || len(books[0].Chapters) != 1 || !sameDownloadTarget(ch, books[0].Chapters[0]) {
				t.Fatal("下载总览未沿用旧目录的双键")
			}
			m, err := reopened.chapterManifest(t.Context(), old.SourceID, old.BookID, books[0].Chapters[0])
			baselineCheck(t, err)
			if !m.Offline || len(m.Pages) != 1 || m.ChapterKey != ch.ChapterKey {
				t.Fatal("旧版正文清单失效")
			}
			data, _, err := reopened.FetchImageByToken(t.Context(), m.Pages[0].ImageToken)
			if err != nil || !bytes.Equal(image, data) || src.detailCalls.Load() != 2 {
				t.Fatal("禁源后未从原副本恢复")
			}
		})
	}
}

func TestCatalogLegacyReplacementGuards(t *testing.T) {
	for _, name := range []string{"空话名", "重复地址", "异书", "混合键", "半键", "损坏JSON"} {
		t.Run(name, func(t *testing.T) {
			s, src := newCatalogFixture(t, 1)
			key := BookKey("fixture", "book")
			old := MangaDetail{SourceID: "fixture", BookID: "book", BookKey: key, Title: "旧目录",
				Chapters: []ChapterSummary{{ID: "c1", Title: "第一话"}, {ID: "c2", Title: "第二话"}}}
			switch name {
			case "空话名":
				old.Chapters[0].Title = ""
			case "重复地址":
				old.Chapters[1].ID = "c1"
			case "异书":
				old.BookID = "other"
			case "混合键":
				bindChapter(key, "source:42", &old.Chapters[1])
			case "半键":
				old.Chapters[1].EditionKey = "edition"
			}
			baselineCheck(t, s.store.SaveBookMeta(old))
			path := filepath.Join(s.store.Root(), "meta", StableHash(key)+".json")
			if name == "损坏JSON" {
				baselineCheck(t, os.WriteFile(path, []byte("{"), 0600))
			}
			before, err := os.ReadFile(path)
			baselineCheck(t, err)
			if _, err := s.cachedCatalog("fixture", "book"); !errors.Is(err, errLibraryStorage) {
				t.Fatalf("不应把不可读目录当作缓存命中或缺失：%v", err)
			}
			src.fail = true
			if _, err := s.GetDetail(t.Context(), "fixture", "book"); err == nil {
				t.Fatal("离线不应接受无效目录")
			}
			src.fail = false
			if name == "空话名" || name == "重复地址" {
				src.fetch = func() ([]sources.Chapter, error) { return nil, nil }
				if _, err := s.GetDetail(t.Context(), "fixture", "book"); err == nil {
					t.Fatal("残缺的在线目录不能替换旧目录")
				}
				src.fetch = nil
			} else if _, err := s.GetDetail(t.Context(), "fixture", "book"); !errors.Is(err, errLibraryStorage) {
				t.Fatalf("不可覆盖异常原件：%v", err)
			}
			after, err := os.ReadFile(path)
			if err != nil || !bytes.Equal(before, after) {
				t.Fatal("异常或失败时原件发生变化")
			}
			if name == "空话名" || name == "重复地址" {
				live := fixtureDetail(t, s, true)
				cached := fixtureDetail(t, s, false)
				if live.CatalogRevision != cached.CatalogRevision || len(cached.Chapters) != 1 || cached.Title != src.detail.Title {
					t.Fatal("合法在线目录未能修复旧版缓存")
				}
			}
		})
	}
}

func TestCatalogNumericTranslation(t *testing.T) {
	a := editionLabel("a", "第1话 [01汉化组]")
	if a != "01汉化组" || a == editionLabel("b", "第1话 [02汉化组]") || a != editionLabel("c", "第2话01汉化组") ||
		editionLabel("a", "第1话汉化版") != editionLabel("b", "第2话汉化版") {
		t.Fatal("数字译组不能被合并，也不能按话号拆版本")
	}
}
