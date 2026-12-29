import threading
import time

from config import Config
from download_manager import DownloadManager, extract_chapter_number
from favorites import FavoritesManager
from sources import get_all_sources

from .image_cache import prefetch_covers
from .listing_cache import start_auto_refresh


class WebState:
    """Web 侧共享状态与单例容器。"""

    def __init__(self):
        self.config = Config()
        self.favorites = FavoritesManager()
        self.sources = get_all_sources()
        self.dl_manager = DownloadManager(
            max(16, int(self.config.get("chapter_concurrency") or 80)),
            max(64, int(self.config.get("image_concurrency") or 500)),
        )

        self.log_buffer = []
        self.log_lock = threading.Lock()

        self.source_health = {}
        # 源短暂 offline 只跳过 45s，避免慢源拖死后续刷新
        self.health_ttl = 45

        self.listing_pool = {}
        self.cache_ttl = 300          # 新鲜缓存 5 分钟
        self.stale_ttl = 86400        # 过期后 24h 内仍可先返回旧数据
        self.page_size = 30
        self.initial_src_pages = 1    # 首屏只同步抓 1 源页（速度关键）
        self.expand_src_pages = 2     # 后台每次扩 2 源页
        self.listing_fetch_timeout = 3.5  # 单轮多源抓取收割超时（秒）
        self.listing_max_workers = 8
        self.expand_lock = threading.Lock()
        self.expanding = set()
        self.bg_loop_running = set()
        self.building = {}            # pool_key -> Event，并发构建去重
        self.refreshing = set()       # SWR 后台刷新中
        self.auto_refresh_started = False  # 定时后台刷新是否已启动（防重复）

        self.img_cache = {}
        self.img_cache_lock = threading.Lock()
        self.img_downloading = {}
        self.img_downloading_lock = threading.Lock()
        self.img_cache_max = 6000  # 连读多章 + 预取下一章，加大内存池减少重下
        self.img_cache_ttl = 7200
        self.proxy_session = None
        self.proxy_session_lock = threading.Lock()

        # 章节图片 URL 列表缓存（避免每次重抓 HTML）
        self.chapter_img_cache = {}
        self.chapter_img_cache_lock = threading.Lock()
        self.chapter_img_cache_ttl = 1800
        self.chapter_img_cache_max = 256

        self._wire_callbacks()

    def _wire_callbacks(self):
        self.dl_manager.task_log.connect(self.add_log)
        self.dl_manager.task_updated.connect(self.on_task_updated)

    def add_log(self, msg):
        with self.log_lock:
            self.log_buffer.append(msg)
            if len(self.log_buffer) > 200:
                self.log_buffer.pop(0)

    def clear_logs(self):
        with self.log_lock:
            self.log_buffer.clear()

    def on_task_updated(self, idx):
        try:
            task = self.dl_manager.tasks[idx]
            if task.status.value == "Completed":
                ch_num = extract_chapter_number(task.chapter_title)
                is_raw = "raw" in task.chapter_title.lower()
                for item in self.favorites.get_all():
                    if normalize_title(item["title"]) == normalize_title(task.manga_title):
                        self.favorites.update_download_history(item["url"], ch_num, is_raw=is_raw)
                        break
        except Exception:
            pass

    def preload_listings(self, fetch_listing):
        """启动后立即后台预热热门/最新首屏缓存（并行）。"""

        def _one(method):
            try:
                t0 = time.time()
                data = fetch_listing(method, "", 1)
                n = len((data or {}).get("items") or [])
                print(f"[PRELOAD] {method}: {n} items in {time.time() - t0:.2f}s")
            except Exception as exc:
                print(f"[PRELOAD] {method} warning: {exc}")

        def _preload():
            # 并行预热两个列表
            threads = [
                threading.Thread(target=_one, args=("get_popular",), daemon=True),
                threading.Thread(target=_one, args=("get_latest",), daemon=True),
            ]
            for t in threads:
                t.start()
            for t in threads:
                t.join(timeout=12)
            # 预热完成后再启动定时刷新循环，避免和冷启动抓取同时打源站
            start_auto_refresh(self, lambda items: prefetch_covers(self, items))

        threading.Thread(target=_preload, daemon=True, name="listing-preload").start()


def normalize_title(title: str) -> str:
    import re

    return re.sub(r"[^a-z0-9\u4e00-\u9fff]", "", title.lower())
