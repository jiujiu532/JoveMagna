"""
ToonTop (toonily.me 跳转目标 toontop.io)
Next.js SSR: 搜索/详情 __NEXT_DATA__；章节页 initialChapter.images
"""
import json
import re
from urllib.parse import urljoin

from bs4 import BeautifulSoup

from .base import MangaSource


class ToonTopSource(MangaSource):
    name = "ToonTop"
    base_url = "https://toontop.io"
    icon = "📗"

    def _abs(self, href: str) -> str:
        if not href:
            return ""
        return href if href.startswith("http") else urljoin(self.base_url + "/", href.lstrip("/"))

    def _next_props(self, html: str) -> dict:
        m = re.search(r'<script id="__NEXT_DATA__"[^>]*>(.*?)</script>', html, re.S)
        if not m:
            return {}
        try:
            data = json.loads(m.group(1))
            return data.get("props", {}).get("pageProps", {}) or {}
        except Exception:
            return {}

    def _items_from_props(self, props: dict) -> list[dict]:
        items = (
            props.get("items")
            or props.get("ssrItems")
            or props.get("initialItems")
            or []
        )
        results = []
        if not isinstance(items, list):
            return results
        for it in items:
            if not isinstance(it, dict):
                continue
            slug = it.get("slug") or ""
            href = self._abs(it.get("url") or (f"/{slug}" if slug else ""))
            title = (it.get("name") or slug or "").strip()
            if not href or not title:
                continue
            cover = it.get("cover") or it.get("thumbnail")
            genres = it.get("genres") or []
            if isinstance(genres, list):
                genres = ", ".join(
                    g.get("name", g) if isinstance(g, dict) else str(g) for g in genres[:8]
                )
            else:
                genres = str(genres) if genres else ""
            results.append({
                "title": title,
                "url": href,
                "cover": cover if cover and str(cover).startswith("http") else (self._abs(cover) if cover else None),
                "genres": genres,
            })
        return results

    def search(self, keyword: str) -> list[dict]:
        resp = self.session.get(f"{self.base_url}/search?q={keyword}", timeout=15)
        resp.raise_for_status()
        return self._items_from_props(self._next_props(resp.text))

    def get_popular(self, page: int = 1) -> list[dict]:
        url = f"{self.base_url}/popular" + (f"?page={page}" if page > 1 else "")
        try:
            resp = self.session.get(url, timeout=(2.5, 8))
            resp.raise_for_status()
            return self._items_from_props(self._next_props(resp.text))
        except Exception:
            return []

    def get_latest(self, page: int = 1) -> list[dict]:
        url = f"{self.base_url}/latest" + (f"?page={page}" if page > 1 else "")
        try:
            resp = self.session.get(url, timeout=(2.5, 8))
            resp.raise_for_status()
            return self._items_from_props(self._next_props(resp.text))
        except Exception:
            return []

    def get_manga_info(self, manga_url: str) -> dict:
        resp = self.session.get(manga_url, timeout=15)
        resp.raise_for_status()
        props = self._next_props(resp.text)
        manga = props.get("initialManga") or {}
        if isinstance(manga, dict) and manga:
            title = manga.get("name") or manga.get("title") or "Unknown"
            cover = manga.get("cover") or manga.get("thumbnail")
            desc = manga.get("description") or manga.get("summary") or ""
            if isinstance(desc, dict):
                desc = desc.get("text") or ""
            hsid = props.get("mangaHsid") or manga.get("id") or manga.get("hsid")
            return {
                "title": title,
                "manga_id": hsid or manga_url.rstrip("/").split("/")[-1],
                "url": manga_url,
                "cover": cover,
                "description": (desc or "")[:500],
                "genres": ", ".join(
                    g.get("name", g) if isinstance(g, dict) else str(g)
                    for g in (manga.get("genres") or [])[:12]
                ),
            }
        soup = BeautifulSoup(resp.text, "html.parser")
        title_el = soup.select_one("h1")
        return {
            "title": title_el.get_text(strip=True) if title_el else "Unknown",
            "manga_id": manga_url.rstrip("/").split("/")[-1],
            "url": manga_url,
            "cover": None,
            "description": "",
            "genres": "",
        }

    def get_chapters(self, manga_url: str, manga_id: str = None) -> list[dict]:
        resp = self.session.get(manga_url, timeout=15)
        resp.raise_for_status()
        props = self._next_props(resp.text)
        manga = props.get("initialManga") or {}
        chapters = []
        raw = manga.get("chapters") or manga.get("chapterList") or []
        if not raw and isinstance(manga.get("latestChapters"), list):
            # 详情可能只带部分；再扫 HTML 链接
            raw = []
        for ch in raw:
            if not isinstance(ch, dict):
                continue
            href = self._abs(ch.get("url") or "")
            title = (ch.get("name") or ch.get("title") or "").strip()
            if href:
                chapters.append({"title": title or href.rstrip("/").split("/")[-1], "url": href, "date": ch.get("date") or ""})

        if not chapters:
            soup = BeautifulSoup(resp.text, "html.parser")
            seen = set()
            for a in soup.select('a[href*="/chapter-"], a[href*="/chapter/"]'):
                href = self._abs(a.get("href", ""))
                if not href or href in seen:
                    continue
                seen.add(href)
                chapters.append({
                    "title": a.get_text(" ", strip=True) or href.rstrip("/").split("/")[-1],
                    "url": href,
                    "date": "",
                })
            chapters.reverse()
        return chapters

    def get_chapter_images(self, chapter_url: str) -> list[str]:
        resp = self.session.get(chapter_url, timeout=15)
        resp.raise_for_status()
        props = self._next_props(resp.text)
        chapter = props.get("initialChapter") or props.get("chapter") or {}
        images = []
        raw = chapter.get("images") or chapter.get("pages") or []
        if isinstance(raw, list):
            for item in raw:
                if isinstance(item, str):
                    images.append(item if item.startswith("http") else self._abs(item))
                elif isinstance(item, dict):
                    src = item.get("url") or item.get("src") or item.get("image")
                    if src:
                        images.append(src if src.startswith("http") else self._abs(src))
        if images:
            return images

        soup = BeautifulSoup(resp.text, "html.parser")
        seen = set()
        for img in soup.select("img"):
            src = (img.get("data-src") or img.get("src") or "").strip()
            if not src or "logo" in src.lower() or "cover" in src.lower():
                continue
            if "rx.toontop.io" in src or any(ext in src.lower() for ext in (".jpg", ".jpeg", ".png", ".webp")):
                full = self._abs(src)
                if full not in seen:
                    seen.add(full)
                    images.append(full)
        return images
