"""
漫画源适配器基类
"""
import os
import requests
from requests.adapters import HTTPAdapter
from urllib3.util.retry import Retry
from abc import ABC, abstractmethod

HEADERS = {
    "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
                  "(KHTML, like Gecko) Chrome/145.0.0.0 Safari/537.36",
    "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,image/webp,*/*;q=0.8",
    "Accept-Language": "en-US,en;q=0.5",
    "Accept-Encoding": "gzip, deflate",
    "Connection": "keep-alive",
}

IMAGE_HEADERS = {
    "User-Agent": HEADERS["User-Agent"],
    "Accept": "image/avif,image/webp,image/apng,image/*,*/*;q=0.8",
    "Accept-Language": "en-US,en;q=0.5",
    "Accept-Encoding": "gzip, deflate",
    "Connection": "keep-alive",
}


def _make_session() -> requests.Session:
    """列表/搜索/章节 HTML：中等连接池 + 有限重试"""
    s = requests.Session()
    s.headers.update(HEADERS)
    retry = Retry(
        total=2,
        backoff_factor=0.08,
        status_forcelist=[500, 502, 503, 504],
        allowed_methods=["GET", "POST"],
        raise_on_status=False,
    )
    adapter = HTTPAdapter(
        pool_connections=100,
        pool_maxsize=200,
        max_retries=retry,
        pool_block=False,
    )
    s.mount("http://", adapter)
    s.mount("https://", adapter)
    return s


def _make_image_session() -> requests.Session:
    """图片专用：大连接池、不自动重试（由上层短重试控制，失败要快）"""
    s = requests.Session()
    s.headers.update(IMAGE_HEADERS)
    adapter = HTTPAdapter(
        pool_connections=128,
        pool_maxsize=500,  # 与高 image_concurrency 对齐，避免池排队
        max_retries=Retry(total=0),
        pool_block=False,
    )
    s.mount("http://", adapter)
    s.mount("https://", adapter)
    return s


class MangaSource(ABC):
    """漫画源适配器抽象基类"""

    name: str = "Unknown"
    base_url: str = ""
    icon: str = "📖"

    def __init__(self):
        self.session = _make_session()
        self._image_session = None
        if self.base_url:
            self.session.headers["Referer"] = self.base_url

    def _get_image_session(self) -> requests.Session:
        if self._image_session is None:
            self._image_session = _make_image_session()
            if self.base_url:
                self._image_session.headers["Referer"] = self.base_url.rstrip("/") + "/"
        return self._image_session

    @abstractmethod
    def search(self, keyword: str) -> list[dict]:
        """搜索漫画 -> [{title, url, cover, genres}]"""
        ...

    @abstractmethod
    def get_manga_info(self, manga_url: str) -> dict:
        """获取漫画详情 -> {title, manga_id, url, cover, description, genres}"""
        ...

    @abstractmethod
    def get_chapters(self, manga_url: str, manga_id: str = None) -> list[dict]:
        """获取章节列表 -> [{title, url, date}]  (正序)"""
        ...

    @abstractmethod
    def get_chapter_images(self, chapter_url: str) -> list[str]:
        """获取章节图片URL列表"""
        ...

    def get_popular(self, page: int = 1) -> list[dict]:
        """获取热门漫画列表 -> [{title, url, cover, genres}]"""
        return []

    def get_latest(self, page: int = 1) -> list[dict]:
        """获取最新漫画列表 -> [{title, url, cover, genres}]"""
        return []

    def download_image(self, url: str, timeout: int = 8) -> bytes | None:
        """下载图片到内存（连接池 + 快失败）"""
        try:
            sess = self._get_image_session()
            resp = sess.get(url, timeout=(1.5, timeout))
            resp.raise_for_status()
            data = resp.content
            if not data or len(data) < 50:
                return None
            return data
        except Exception:
            return None

    def download_image_to_file(self, url: str, path: str, timeout: int = 8) -> int:
        """整包下载后一次写盘（条漫图通常 <1MB，比 stream 分块更快），返回字节数。"""
        sess = self._get_image_session()
        resp = sess.get(url, timeout=(1.5, timeout))
        resp.raise_for_status()
        data = resp.content
        size = len(data) if data else 0
        if size < 50:
            raise ValueError("Image too small")
        tmp = path + ".tmp"
        with open(tmp, "wb") as f:
            f.write(data)
        os.replace(tmp, path)
        return size
