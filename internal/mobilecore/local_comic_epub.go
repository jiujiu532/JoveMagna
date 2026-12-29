package mobilecore

import (
	"archive/zip"
	"bytes"
	"encoding/xml"
	"io"
	"net/url"
	"path"
	"strings"
)

type comicEPUBItem struct {
	ID   string `xml:"id,attr"`
	Href string `xml:"href,attr"`
	Type string `xml:"media-type,attr"`
}

// EPUB 只解析容器、书目与图片引用，不执行脚本、加载外部实体或访问网络。
func epubChapters(files map[string]*zip.File) ([]comicChapter, string, error) {
	budget := uint64(comicMaxText)
	readXML := func(name string) ([]byte, error) {
		f := files[name]
		if f == nil {
			return nil, errComicArchive
		}
		cost := max(f.UncompressedSize64, f.CompressedSize64)
		if cost > comicMaxXML || cost > budget {
			return nil, errComicLimit
		}
		budget -= cost
		r, err := f.Open()
		if err != nil {
			return nil, errComicArchive
		}
		defer r.Close()
		data, err := io.ReadAll(io.LimitReader(r, comicMaxXML+1))
		if err != nil || uint64(len(data)) != f.UncompressedSize64 {
			return nil, errComicArchive
		}
		return data, nil
	}
	var container struct {
		XMLName xml.Name `xml:"container"`
		Roots   []struct {
			Path string `xml:"full-path,attr"`
		} `xml:"rootfiles>rootfile"`
	}
	data, err := readXML("META-INF/container.xml")
	if err != nil {
		return nil, "", err
	}
	if xml.Unmarshal(data, &container) != nil || len(container.Roots) == 0 {
		return nil, "", errComicArchive
	}
	opf := comicEPUBPath("", container.Roots[0].Path)
	data, err = readXML(opf)
	if err != nil {
		return nil, "", err
	}
	var pkg struct {
		XMLName xml.Name        `xml:"package"`
		Title   string          `xml:"metadata>title"`
		Items   []comicEPUBItem `xml:"manifest>item"`
		Spine   []struct {
			Ref string `xml:"idref,attr"`
		} `xml:"spine>itemref"`
	}
	if xml.Unmarshal(data, &pkg) != nil || len(pkg.Spine) > comicMaxEntries || len(pkg.Items) > comicMaxEntries {
		return nil, "", errComicArchive
	}
	items := make(map[string]comicEPUBItem, len(pkg.Items))
	for _, item := range pkg.Items {
		if item.ID == "" || items[item.ID].ID != "" {
			return nil, "", errComicArchive
		}
		items[item.ID] = item
	}
	ch := comicChapter{title: "正文"}
	for _, ref := range pkg.Spine {
		item, ok := items[ref.Ref]
		if !ok {
			return nil, "", errComicArchive
		}
		name := comicEPUBPath(opf, item.Href)
		switch item.Type {
		case "image/jpeg", "image/png", "image/gif", "image/webp":
			ch.pages = append(ch.pages, files[name])
		case "application/xhtml+xml", "text/html", "image/svg+xml":
			data, err := readXML(name)
			if err != nil {
				return nil, "", err
			}
			if err := appendEPUBImages(&ch, files, name, data); err != nil {
				return nil, "", err
			}
		default:
			return nil, "", errComicArchive
		}
		if len(ch.pages) > maxImageTokens {
			return nil, "", errComicLimit
		}
	}
	if len(ch.pages) == 0 {
		return nil, "", errComicArchive
	}
	return []comicChapter{ch}, strings.TrimSpace(pkg.Title), nil
}

// 允许章节相对引用 ../Images，解码后不得越过归档根目录。
func comicEPUBPath(base, href string) string {
	u, err := url.Parse(href)
	if err != nil || u.IsAbs() || u.Host != "" || u.Path == "" || strings.HasPrefix(u.Path, "/") {
		return ""
	}
	name := path.Join(path.Dir(base), u.Path)
	if !validComicPath(name) {
		return ""
	}
	return name
}

func appendEPUBImages(ch *comicChapter, files map[string]*zip.File, name string, data []byte) error {
	d := xml.NewDecoder(bytes.NewReader(data))
	d.Entity = xml.HTMLEntity
	for {
		token, err := d.Token()
		if err == io.EOF {
			return nil
		}
		if err != nil {
			return errComicArchive
		}
		start, ok := token.(xml.StartElement)
		if !ok || (start.Name.Local != "img" && start.Name.Local != "image") {
			continue
		}
		var href string
		for _, attr := range start.Attr {
			if start.Name.Local == "img" && attr.Name.Local == "src" || start.Name.Local == "image" && attr.Name.Local == "href" {
				href = attr.Value
				break
			}
		}
		f := files[comicEPUBPath(name, href)]
		if f == nil {
			return errComicArchive
		}
		if len(ch.pages) >= maxImageTokens {
			return errComicLimit
		}
		ch.pages = append(ch.pages, f)
	}
}
