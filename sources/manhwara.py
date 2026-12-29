"""
manhwara.com — 自建站
搜索: /catalog?q= · 系列 /series/{slug} · 章节 /series/{slug}/ch-N · 图片 .mw-reader-page-img
"""
import re
from urllib.parse import urljoin

from bs4 import BeautifulSoup

from .base import MangaSource


class ManhwaraSource(MangaSource):
    name = "Manhwara"
    base_url = "https://manhwara.com"
    icon = "📓"

    def _abs(self, href: str) -> str:
        if not href:
            return ""
        return href if href.startswith("http") else urljoin(self.base_url + "/", href.lstrip("/"))

    def _series_root(self, href: str) -> str | None:
        href = self._abs(href).split("?")[0].rstrip("/")
        m = re.match(r"(https?://[^/]+/series/[^/]+)$", href)
        return m.group(1) if m else None

    def _parse_series_cards(self, soup: BeautifulSoup) -> list[dict]:
        results = []
        seen = set()
        for a in soup.select('a[href*="/series/"]'):
            root = self._series_root(a.get("href", ""))
            if not root or root in seen:
                continue
            # 标题：优先卡片内文案
            title = (a.get("title") or "").strip()
            if not title:
                h = a.select_one("h2, h3, .line-clamp-2, .font-semibold, .font-bold")
                title = h.get_text(" ", strip=True) if h else a.get_text(" ", strip=True)
            title = re.sub(r"\s+", " ", title or "").strip()
            # 过滤过短/导航噪音
            if not title or len(title) < 2 or title.lower() in {"series", "catalog", "home"}:
                # 从 slug 回退
                title = root.split("/series/")[-1].replace("-", " ").title()
            cover_el = a.select_one("img")
            cover = None
            if cover_el:
                cover = cover_el.get("src") or cover_el.get("data-src")
                if cover:
                    cover = self._abs(cover)
            seen.add(root)
            results.append({"title": title, "url": root, "cover": cover, "genres": ""})
        return results

    def search(self, keyword: str) -> list[dict]:
        url = f"{self.base_url}/catalog?q={keyword}"
        resp = self.session.get(url, timeout=15)
        resp.raise_for_status()
        return self._parse_series_cards(BeautifulSoup(resp.text, "html.parser"))

    def get_popular(self, page: int = 1) -> list[dict]:
        if page > 1:
            return []
        try:
            resp = self.session.get(self.base_url + "/", timeout=(2.5, 8))
            resp.raise_for_status()
            return self._parse_series_cards(BeautifulSoup(resp.text, "html.parser"))[:24]
        except Exception:
            return []

    def get_latest(self, page: int = 1) -> list[dict]:
        return self.get_popular(page)

    def get_manga_info(self, manga_url: str) -> dict:
        root = self._series_root(manga_url) or manga_url.rstrip("/")
        resp = self.session.get(root, timeout=15)
        resp.raise_for_status()
        soup = BeautifulSoup(resp.text, "html.parser")
        title_el = soup.select_one("h1")
        title = title_el.get_text(" ", strip=True) if title_el else root.split("/")[-1]
        cover_el = soup.select_one('img[alt*="cover" i], img[src*="thumbnail"], img[src*="storage.manhwara"]')
        cover = None
        if cover_el:
            cover = cover_el.get("src") or cover_el.get("data-src")
            if cover:
                cover = self._abs(cover)
        desc_el = soup.select_one("p")
        description = desc_el.get_text(" ", strip=True) if desc_el else ""
        slug = root.rstrip("/").split("/")[-1]
        return {
            "title": title,
            "manga_id": slug,
            "url": root,
            "cover": cover,
            "description": description,
            "genres": "",
        }

    def get_chapters(self, manga_url: str, manga_id: str = None) -> list[dict]:
        root = self._series_root(manga_url) or manga_url.rstrip("/")
        resp = self.session.get(root, timeout=15)
        resp.raise_for_status()
        soup = BeautifulSoup(resp.text, "html.parser")
        chapters = []
        seen = set()
        for a in soup.select('a[href*="/ch-"], a[href*="/chapter"]'):
            href = self._abs(a.get("href", "")).split("?")[0].rstrip("/")
            if not href or href in seen:
                continue
            if "/ch-" not in href and "/chapter" not in href.lower():
                continue
            # 只要本章系列下的
            if root.rstrip("/") not in href:
                continue
            title = a.get_text(" ", strip=True)
            if not title or len(title) > 80 or "jump to" in title.lower():
                m = re.search(r"ch-(\d+(?:\.\d+)?)", href, re.I)
                title = f"Chapter {m.group(1)}" if m else href.split("/")[-1]
            # 去重注释噪音
            title = re.sub(r"\s+", " ", title).replace("<!-- -->", "").strip()
            seen.add(href)
            chapters.append({"title": title, "url": href, "date": ""})

        def _num(ch):
            m = re.search(r"ch-(\d+(?:\.\d+)?)", ch["url"], re.I)
            return float(m.group(1)) if m else 0

        chapters.sort(key=_num)
        return chapters

    def get_chapter_images(self, chapter_url: str) -> list[str]:
        resp = self.session.get(chapter_url, timeout=15)
        resp.raise_for_status()
        soup = BeautifulSoup(resp.text, "html.parser")
        images = []
        seen = set()
        for img in soup.select("img.mw-reader-page-img, img[src*='storage.manhwara']"):
            src = (img.get("src") or img.get("data-src") or "").strip()
            if not src or "logo" in src.lower() or "thumbnail" in src.lower():
                continue
            full = self._abs(src)
            if full in seen:
                continue
            seen.add(full)
            images.append(full)
        return images
