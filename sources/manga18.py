"""
manga18.club 适配器
搜索: GET /search?search= → JSON；列表页 /list-manga?search=
章节图: 脚本 slides_p_path 中 base64 编码的 URL
URL: /manhwa/{slug}/chapter-{N}
"""
import base64
import re
from urllib.parse import urljoin

from bs4 import BeautifulSoup

from .base import MangaSource


class Manga18Source(MangaSource):
    name = "Manga18"
    base_url = "https://manga18.club"
    icon = "🔞"

    def __init__(self):
        super().__init__()
        self.session.headers.update({
            "Referer": self.base_url,
            "Accept": "text/html,application/xhtml+xml,application/json;q=0.9,*/*;q=0.8",
        })

    def _abs(self, href: str) -> str:
        if not href:
            return ""
        return href if href.startswith("http") else urljoin(self.base_url + "/", href.lstrip("/"))

    def search(self, keyword: str) -> list[dict]:
        # 优先 JSON 自动补全接口
        try:
            resp = self.session.get(f"{self.base_url}/search?search={keyword}", timeout=15)
            resp.raise_for_status()
            data = resp.json()
            items = data.get("data") or []
            if items:
                results = []
                for it in items:
                    slug = it.get("slug") or ""
                    if not slug:
                        continue
                    results.append({
                        "title": (it.get("name") or slug).strip(),
                        "url": f"{self.base_url}/manhwa/{slug}",
                        "cover": it.get("cover_url"),
                        "genres": "",
                    })
                return results
        except Exception:
            pass

        # 回退 HTML 列表
        resp = self.session.get(f"{self.base_url}/list-manga?search={keyword}", timeout=15)
        resp.raise_for_status()
        soup = BeautifulSoup(resp.text, "html.parser")
        results = []
        for item in soup.select(".story_item, .list-story-item, .search-story-item, .story-item"):
            title_el = item.select_one("a[title], h3 a, a")
            if not title_el:
                continue
            href = self._abs(title_el.get("href", ""))
            if "/manhwa/" not in href and "/manga/" not in href:
                continue
            if "/chapter" in href:
                continue
            cover_el = item.select_one("img")
            results.append({
                "title": (title_el.get("title") or title_el.get_text(strip=True) or "").strip(),
                "url": href,
                "cover": (cover_el.get("data-src") or cover_el.get("src")) if cover_el else None,
                "genres": "",
            })
        return results

    def _parse_homepage(self) -> list[dict]:
        resp = self.session.get(self.base_url, timeout=(2.5, 6))
        resp.raise_for_status()
        soup = BeautifulSoup(resp.text, "html.parser")
        results = []
        for item in soup.select(".story_item, .list-story-item, .search-story-item, .story-item"):
            title_el = item.select_one("a[title], h3 a, a")
            if not title_el:
                continue
            href = self._abs(title_el.get("href", ""))
            if ("/manhwa/" not in href and "/manga/" not in href) or "/chapter" in href:
                continue
            cover_el = item.select_one("img")
            title = (title_el.get("title") or title_el.get_text(strip=True) or "").strip()
            if title and len(title) > 2 and not any(r["url"] == href for r in results):
                results.append({
                    "title": title,
                    "url": href,
                    "cover": (cover_el.get("data-src") or cover_el.get("src")) if cover_el else None,
                    "genres": "",
                })
        return results[:24]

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

        title_el = soup.select_one("h1, h2.manga-title, .manga-info h1")
        title = title_el.get_text(" ", strip=True) if title_el else "Unknown"

        cover_el = soup.select_one(".manga-info img, .info-image img, img.manga-thumb, .detail-info img")
        cover = None
        if cover_el:
            cover = cover_el.get("data-src") or cover_el.get("src")
        if not cover:
            for img in soup.select("img"):
                src = img.get("data-src") or img.get("src") or ""
                if "cdn.manga18.club" in src and "cover" in src:
                    cover = src
                    break

        desc_el = soup.select_one(".manga-description, .description-summary, .story-info p, .detail-content")
        description = desc_el.get_text(" ", strip=True)[:300] if desc_el else ""
        slug = manga_url.rstrip("/").split("/")[-1]

        return {
            "title": title,
            "manga_id": slug,
            "url": manga_url,
            "cover": cover,
            "description": description,
            "genres": "",
        }

    def get_chapters(self, manga_url: str, manga_id: str = None) -> list[dict]:
        resp = self.session.get(manga_url, timeout=15)
        resp.raise_for_status()
        soup = BeautifulSoup(resp.text, "html.parser")

        chapters = []
        seen = set()
        for a in soup.select("a[href*='chapter']"):
            href = a.get("href", "")
            if "/chapter-" not in href and "/chapter/" not in href:
                continue
            full = self._abs(href)
            if full in seen:
                continue
            text = a.get_text(" ", strip=True)
            if not text or len(text) > 80:
                text = full.rstrip("/").split("/")[-1]
            seen.add(full)
            chapters.append({"title": text, "url": full, "date": ""})

        chapters.reverse()
        return chapters

    def get_chapter_images(self, chapter_url: str) -> list[str]:
        resp = self.session.get(chapter_url, timeout=15)
        resp.raise_for_status()
        images = []
        seen = set()

        # 新站：slides_p_path = ["base64url", ...]
        m = re.search(r"slides_p_path\s*=\s*\[(.*?)\];", resp.text, re.S)
        if m:
            for b64 in re.findall(r'"([^"]+)"', m.group(1)):
                try:
                    url = base64.b64decode(b64).decode("utf-8", "ignore").strip()
                except Exception:
                    continue
                if url.startswith("http") and url not in seen:
                    seen.add(url)
                    images.append(url)
            if images:
                return images

        soup = BeautifulSoup(resp.text, "html.parser")
        for img in soup.select("img.image-chapter, .chapter-content img, .read-content img"):
            src = (img.get("data-src") or img.get("src") or "").strip()
            if src and src.startswith("http") and "logo" not in src and src not in seen:
                seen.add(src)
                images.append(src)
        if not images:
            for img in soup.select("img"):
                src = (img.get("data-src") or img.get("src") or "").strip()
                if ("manga18.club" in src or "cdn.manga18" in src) and src.endswith((".jpg", ".jpeg", ".png", ".webp")):
                    if "logo" not in src and src not in seen:
                        seen.add(src)
                        images.append(src)
        return images
