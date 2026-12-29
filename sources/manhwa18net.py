"""
manhwa18.net — Laravel + Inertia
搜索: GET /action/search?q= → {data:[{name,slug,cover_url,...}]}
详情/章节: #app[data-page] JSON props
"""
import json
import re
from html import unescape
from urllib.parse import urljoin

from bs4 import BeautifulSoup

from .base import MangaSource


class Manhwa18NetSource(MangaSource):
    name = "Manhwa18Net"
    base_url = "https://manhwa18.net"
    icon = "📘"

    def _abs(self, href: str) -> str:
        if not href:
            return ""
        return href if href.startswith("http") else urljoin(self.base_url + "/", href.lstrip("/"))

    def _inertia_props(self, html: str) -> dict:
        m = re.search(r'data-page="([^"]+)"', html)
        if not m:
            return {}
        raw = unescape(m.group(1))
        try:
            data = json.loads(raw)
        except Exception:
            return {}
        props = data.get("props")
        return props if isinstance(props, dict) else {}

    def _cards_from_items(self, items) -> list[dict]:
        results = []
        if not isinstance(items, list):
            return results
        for it in items:
            if not isinstance(it, dict):
                continue
            slug = it.get("slug") or ""
            title = (it.get("name") or slug or "").strip()
            if not slug or not title:
                continue
            cover = it.get("cover_url") or it.get("cover") or it.get("thumbnail")
            results.append({
                "title": title,
                "url": f"{self.base_url}/manga/{slug}",
                "cover": self._abs(cover) if cover else None,
                "genres": "",
            })
        return results

    def search(self, keyword: str) -> list[dict]:
        resp = self.session.get(f"{self.base_url}/action/search?q={keyword}", timeout=15)
        resp.raise_for_status()
        try:
            payload = resp.json()
        except Exception:
            return []
        items = payload.get("data") if isinstance(payload, dict) else payload
        return self._cards_from_items(items)

    def _list_from_manga_list(self, page: int = 1) -> list[dict]:
        url = f"{self.base_url}/manga-list" + (f"?page={page}" if page > 1 else "")
        resp = self.session.get(url, timeout=(2.5, 8))
        resp.raise_for_status()
        props = self._inertia_props(resp.text)
        paginate = props.get("paginate") or {}
        items = paginate.get("data") if isinstance(paginate, dict) else None
        if items is None:
            items = props.get("mangas") or props.get("data") or []
            if isinstance(items, dict):
                items = items.get("data") or items.get("items") or []
        return self._cards_from_items(items)

    def get_popular(self, page: int = 1) -> list[dict]:
        # 第 1 页优先首页 popularManga；后续页走 manga-list 分页
        try:
            if page <= 1:
                resp = self.session.get(self.base_url + "/", timeout=(2.5, 8))
                resp.raise_for_status()
                props = self._inertia_props(resp.text)
                cards = self._cards_from_items(props.get("popularManga"))
                if cards:
                    return cards
            return self._list_from_manga_list(page)
        except Exception:
            return []

    def get_latest(self, page: int = 1) -> list[dict]:
        try:
            if page <= 1:
                resp = self.session.get(self.base_url + "/", timeout=(2.5, 8))
                resp.raise_for_status()
                props = self._inertia_props(resp.text)
                cards = self._cards_from_items(props.get("latestManhwaMain"))
                if cards:
                    return cards
            return self._list_from_manga_list(page)
        except Exception:
            return []

    def get_manga_info(self, manga_url: str) -> dict:
        resp = self.session.get(manga_url, timeout=15)
        resp.raise_for_status()
        props = self._inertia_props(resp.text)
        manga = props.get("manga") if isinstance(props.get("manga"), dict) else {}
        title = manga.get("name") or "Unknown"
        cover = manga.get("cover_url") or manga.get("cover")
        desc = manga.get("pilot") or manga.get("description") or manga.get("note") or ""
        if isinstance(desc, str) and "<" in desc:
            desc = BeautifulSoup(desc, "html.parser").get_text(" ", strip=True)
        slug = manga.get("slug") or manga_url.rstrip("/").split("/")[-1]
        return {
            "title": title,
            "manga_id": str(manga.get("id") or slug),
            "url": manga_url if manga_url.startswith("http") else self._abs(manga_url),
            "cover": self._abs(cover) if cover else None,
            "description": (desc or "")[:500],
            "genres": "",
        }

    def get_chapters(self, manga_url: str, manga_id: str = None) -> list[dict]:
        resp = self.session.get(manga_url, timeout=15)
        resp.raise_for_status()
        props = self._inertia_props(resp.text)
        manga = props.get("manga") if isinstance(props.get("manga"), dict) else {}
        manga_slug = manga.get("slug") or manga_url.rstrip("/").split("/")[-1]
        raw = props.get("chapters") or []
        if not isinstance(raw, list):
            raw = []
        chapters = []
        for ch in raw:
            if not isinstance(ch, dict):
                continue
            slug = ch.get("slug") or ""
            if not slug:
                continue
            title = (ch.get("name") or slug).strip()
            href = f"{self.base_url}/manga/{manga_slug}/{slug}"
            chapters.append({
                "title": title,
                "url": href,
                "date": (ch.get("created_at") or "")[:10],
            })
        # API 常按新→旧，统一成旧→新
        chapters.reverse()
        return chapters

    def get_chapter_images(self, chapter_url: str) -> list[str]:
        resp = self.session.get(chapter_url, timeout=15)
        resp.raise_for_status()
        props = self._inertia_props(resp.text)
        content = props.get("chapterContent") or ""
        images = []
        seen = set()
        if isinstance(content, str) and content:
            soup = BeautifulSoup(content, "html.parser")
            for img in soup.select("img"):
                src = (img.get("data-src") or img.get("src") or "").strip()
                if not src:
                    continue
                full = self._abs(src)
                if full in seen:
                    continue
                seen.add(full)
                images.append(full)
        if images:
            return images
        # 整页回退
        for src in re.findall(r'https?://[^"\']+\.(?:jpg|jpeg|png|webp)', resp.text, re.I):
            if any(x in src.lower() for x in ("logo", "avatar", "cover", "icon")):
                continue
            if src not in seen:
                seen.add(src)
                images.append(src)
        return images
