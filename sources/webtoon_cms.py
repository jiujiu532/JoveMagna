"""
Manga18FX / Manhwa18CC 同类自定义 CMS
共同点: /search?q= · 详情 ul.row-content-chapter · 阅读页 img.loading
"""
from urllib.parse import urljoin

from bs4 import BeautifulSoup

from .base import MangaSource


class WebtoonCmsSource(MangaSource):
    """参数化: base_url / name / icon / path_prefix (manga|webtoon)"""

    path_prefix = "manga"  # manga18fx: manga · manhwa18cc: webtoon

    def __init__(self, base_url: str, name: str, icon: str = "📗", path_prefix: str = "manga"):
        self.base_url = base_url.rstrip("/")
        self.name = name
        self.icon = icon
        self.path_prefix = path_prefix.strip("/")
        super().__init__()

    def _abs(self, href: str) -> str:
        if not href:
            return ""
        return href if href.startswith("http") else urljoin(self.base_url + "/", href.lstrip("/"))

    def _is_series_url(self, url: str) -> bool:
        if f"/{self.path_prefix}/" not in url:
            return False
        if "/chapter" in url.lower():
            return False
        # /{prefix}/{slug} only
        path = url.split("?")[0].rstrip("/").split(f"/{self.path_prefix}/", 1)[-1]
        return bool(path) and "/" not in path

    def _parse_cards(self, soup: BeautifulSoup) -> list[dict]:
        results = []
        seen = set()

        # manhwa18.cc: .manga-item ; manga18fx: .page-item / .bsx-item / .tt
        items = soup.select(".manga-item, .page-item, .bsx-item")
        if items:
            for item in items:
                a = item.select_one(f'a[href*="/{self.path_prefix}/"]')
                if not a:
                    continue
                href = self._abs(a.get("href", ""))
                if not self._is_series_url(href) or href in seen:
                    continue
                title = (a.get("title") or a.get_text(" ", strip=True) or "").strip()
                if not title:
                    tt = item.select_one(".tt a, h3 a, h3.tt")
                    if tt:
                        title = (tt.get("title") or tt.get_text(" ", strip=True) or "").strip()
                        if not href:
                            href = self._abs(tt.get("href", ""))
                if not title or len(title) < 2:
                    continue
                cover_el = item.select_one("img")
                cover = None
                if cover_el:
                    cover = cover_el.get("data-src") or cover_el.get("src")
                    if cover:
                        cover = self._abs(cover)
                seen.add(href)
                results.append({"title": title, "url": href, "cover": cover, "genres": ""})
            return results

        # fallback: title anchors
        for a in soup.select(f'a[href*="/{self.path_prefix}/"]'):
            href = self._abs(a.get("href", ""))
            if not self._is_series_url(href) or href in seen:
                continue
            title = (a.get("title") or a.get_text(" ", strip=True) or "").strip()
            if not title or len(title) < 2:
                continue
            cover_el = a.select_one("img")
            cover = None
            if cover_el:
                cover = cover_el.get("data-src") or cover_el.get("src")
                if cover:
                    cover = self._abs(cover)
            seen.add(href)
            results.append({"title": title, "url": href, "cover": cover, "genres": ""})
        return results

    def search(self, keyword: str) -> list[dict]:
        url = f"{self.base_url}/search?q={keyword}"
        resp = self.session.get(url, timeout=15)
        resp.raise_for_status()
        return self._parse_cards(BeautifulSoup(resp.text, "html.parser"))

    def _parse_homepage(self) -> list[dict]:
        resp = self.session.get(self.base_url + "/", timeout=(2.5, 8))
        resp.raise_for_status()
        return self._parse_cards(BeautifulSoup(resp.text, "html.parser"))[:24]

    def get_popular(self, page: int = 1) -> list[dict]:
        if page > 1:
            return []
        return self._parse_homepage()

    def get_latest(self, page: int = 1) -> list[dict]:
        if page > 1:
            return []
        return self._parse_homepage()

    def get_manga_info(self, manga_url: str) -> dict:
        resp = self.session.get(manga_url, timeout=15)
        resp.raise_for_status()
        soup = BeautifulSoup(resp.text, "html.parser")

        title_el = soup.select_one("h1")
        title = title_el.get_text(" ", strip=True) if title_el else "Unknown"
        # 去掉 18+ 徽章等短前缀噪音
        title = title.replace("18+", "").strip() or title

        cover_el = soup.select_one(".summary_image img, .tab-summary img, .manga-info img, .thumb img, img.img-responsive")
        if not cover_el:
            # 首张足够大的站内封面
            for img in soup.select("img"):
                src = img.get("data-src") or img.get("src") or ""
                if any(k in src for k in ["/manga/", "/webtoon/", "cover", "thumb"]) and "logo" not in src.lower():
                    cover_el = img
                    break
        cover = None
        if cover_el:
            cover = cover_el.get("data-src") or cover_el.get("src")
            if cover:
                cover = self._abs(cover)

        desc_el = soup.select_one(".summary_content .dsct, .summary__content, .panel-story-description, .manga-panel + div p")
        description = desc_el.get_text(" ", strip=True) if desc_el else ""

        genres = ", ".join(a.get_text(strip=True) for a in soup.select(".genres-content a, .manga-genres a, a[href*='genre']")[:12])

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
        for a in soup.select("ul.row-content-chapter a.chapter-name, ul.row-content-chapter a, a.chapter-name"):
            href = self._abs(a.get("href", ""))
            if not href or "/chapter" not in href.lower() or href in seen:
                continue
            title = a.get_text(" ", strip=True) or a.get("title") or href.rstrip("/").split("/")[-1]
            seen.add(href)
            chapters.append({"title": title, "url": href, "date": ""})
        # 页面多为倒序，统一转正序
        chapters.reverse()
        return chapters

    def get_chapter_images(self, chapter_url: str) -> list[str]:
        resp = self.session.get(chapter_url, timeout=15)
        resp.raise_for_status()
        soup = BeautifulSoup(resp.text, "html.parser")
        images = []
        seen = set()
        for img in soup.select("img.loading, .read-content img, .chapter-content img, .page-chapter img, img[class*='p']"):
            src = (img.get("data-src") or img.get("data-lazy-src") or img.get("src") or "").strip()
            if not src or src.endswith(".gif") or "logo" in src.lower() or "loading" in src.lower() and "http" not in src:
                continue
            if not any(ext in src.lower() for ext in (".jpg", ".jpeg", ".png", ".webp", "/uploads/", "/online/")):
                continue
            full = self._abs(src)
            if full in seen:
                continue
            seen.add(full)
            images.append(full)
        return images
