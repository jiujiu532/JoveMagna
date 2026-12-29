"""
hentai20.io — Themesia / Manga Stream 变体
搜索: /?s=&post_type=wp-manga · 卡片 .bsx · 章节 .eplister · 图片 #readerarea img
"""
from urllib.parse import urljoin

from bs4 import BeautifulSoup

from .base import MangaSource


class Hentai20Source(MangaSource):
    name = "Hentai20"
    base_url = "https://hentai20.io"
    icon = "📕"

    def _abs(self, href: str) -> str:
        if not href:
            return ""
        return href if href.startswith("http") else urljoin(self.base_url + "/", href.lstrip("/"))

    def search(self, keyword: str) -> list[dict]:
        url = f"{self.base_url}/?s={keyword}&post_type=wp-manga"
        resp = self.session.get(url, timeout=15)
        resp.raise_for_status()
        soup = BeautifulSoup(resp.text, "html.parser")
        results = []
        seen = set()
        for item in soup.select(".listupd .bs, .bsx"):
            a = item.select_one("a[href*='/manga/']") if item.name != "a" else item
            if not a or not a.get("href"):
                a = item.select_one("a")
            if not a:
                continue
            href = self._abs(a.get("href", ""))
            if "/manga/" not in href or href.rstrip("/").endswith("/manga") or href in seen:
                continue
            # 只要系列根路径
            path = href.rstrip("/").split("/manga/", 1)[-1]
            if not path or "/" in path:
                continue
            title = (a.get("title") or a.get_text(" ", strip=True) or "").strip()
            if not title:
                continue
            cover_el = item.select_one("img")
            cover = None
            if cover_el:
                cover = cover_el.get("data-src") or cover_el.get("src")
                if cover:
                    cover = self._abs(cover)
            seen.add(href if href.endswith("/") else href + "/")
            # 规范化尾斜杠
            url_n = href if href.endswith("/") else href + "/"
            if any(r["url"] == url_n for r in results):
                continue
            results.append({"title": title, "url": url_n, "cover": cover, "genres": ""})
        return results

    def get_popular(self, page: int = 1) -> list[dict]:
        url = f"{self.base_url}/manga/?order=popular" + (f"&page={page}" if page > 1 else "")
        try:
            resp = self.session.get(url, timeout=(2.5, 8))
            resp.raise_for_status()
            return self._parse_listing(BeautifulSoup(resp.text, "html.parser"))
        except Exception:
            return []

    def get_latest(self, page: int = 1) -> list[dict]:
        url = f"{self.base_url}/manga/?order=update" + (f"&page={page}" if page > 1 else "")
        try:
            resp = self.session.get(url, timeout=(2.5, 8))
            resp.raise_for_status()
            return self._parse_listing(BeautifulSoup(resp.text, "html.parser"))
        except Exception:
            return []

    def _parse_listing(self, soup: BeautifulSoup) -> list[dict]:
        results = []
        seen = set()
        for item in soup.select(".listupd .bs, .bsx"):
            a = item.select_one("a[href*='/manga/']") or item.select_one("a")
            if not a:
                continue
            href = self._abs(a.get("href", ""))
            path = href.rstrip("/").split("/manga/", 1)[-1] if "/manga/" in href else ""
            if not path or "/" in path or href in seen:
                continue
            title = (a.get("title") or a.get_text(" ", strip=True) or "").strip()
            if not title:
                continue
            cover_el = item.select_one("img")
            cover = None
            if cover_el:
                cover = cover_el.get("data-src") or cover_el.get("src")
                if cover:
                    cover = self._abs(cover)
            url_n = href if href.endswith("/") else href + "/"
            seen.add(href)
            results.append({"title": title, "url": url_n, "cover": cover, "genres": ""})
        return results

    def get_manga_info(self, manga_url: str) -> dict:
        resp = self.session.get(manga_url, timeout=15)
        resp.raise_for_status()
        soup = BeautifulSoup(resp.text, "html.parser")
        title_el = soup.select_one("h1.entry-title, h1")
        title = title_el.get_text(strip=True) if title_el else "Unknown"
        cover_el = soup.select_one(".thumb img, .seriestucon img, img.wp-post-image")
        cover = None
        if cover_el:
            cover = cover_el.get("data-src") or cover_el.get("src")
            if cover:
                cover = self._abs(cover)
        desc_el = soup.select_one(".entry-content p, .seriestucontent p, .summary__content")
        description = desc_el.get_text(" ", strip=True) if desc_el else ""
        genres = ", ".join(a.get_text(strip=True) for a in soup.select(".seriestugenre a, .mgen a")[:12])
        slug = manga_url.rstrip("/").split("/")[-1]
        return {
            "title": title,
            "manga_id": slug,
            "url": manga_url,
            "cover": cover,
            "description": description,
            "genres": genres,
        }

    def get_chapters(self, manga_url: str, manga_id: str = None) -> list[dict]:
        resp = self.session.get(manga_url, timeout=15)
        resp.raise_for_status()
        soup = BeautifulSoup(resp.text, "html.parser")
        chapters = []
        seen = set()
        for a in soup.select(".eplister a, #chapterlist a, .clstyle a"):
            href = self._abs(a.get("href", ""))
            if not href or href in seen or href.endswith("#"):
                continue
            if "chapter" not in href.lower() and "-chapter-" not in href.lower():
                # hentai20: /love-cheer-chapter-13/
                if not any(x in href for x in ["-chapter-", "/chapter-"]):
                    continue
            num_el = a.select_one(".chapternum")
            title = (num_el.get_text(strip=True) if num_el else a.get_text(" ", strip=True)) or href.rstrip("/").split("/")[-1]
            date_el = a.select_one(".chapterdate")
            date = date_el.get_text(strip=True) if date_el else ""
            seen.add(href)
            chapters.append({"title": title, "url": href, "date": date})
        chapters.reverse()
        return chapters

    def get_chapter_images(self, chapter_url: str) -> list[str]:
        resp = self.session.get(chapter_url, timeout=15)
        resp.raise_for_status()
        soup = BeautifulSoup(resp.text, "html.parser")
        images = []
        seen = set()
        for img in soup.select("#readerarea img, .entry-content img, .reading-content img"):
            src = (img.get("data-src") or img.get("data-lazy-src") or img.get("src") or "").strip()
            if not src or src.endswith(".gif") or "logo" in src.lower() or "avatar" in src.lower():
                continue
            if not any(ext in src.lower() for ext in (".jpg", ".jpeg", ".png", ".webp")):
                continue
            full = self._abs(src)
            if full in seen:
                continue
            seen.add(full)
            images.append(full)
        return images
