"""图片内存缓存、代理下载与章节预取。"""

from __future__ import annotations

import concurrent.futures
import threading
import time
from urllib.parse import urlparse

# CDN 域名 → 源名称（图片常在 CDN，base_url 匹配不上）
CDN_SOURCE_ALIASES = {
    "cdn.manhwahub.net": "ManhwaHub",
    "xtoon2.b-cdn.net": "XToon",
    "t1.xtoon2.com": "XToon",
    "t2.xtoon2.com": "XToon",
    "t3.xtoon2.com": "XToon",
    "xtoon2.com": "XToon",
    "xtoon.org": "XToon",
    "manga18.club": "Manga18",
    "cdn.manga18.club": "Manga18",
    "manhwa18.cc": "Manhwa18CC",
    "manga18fx.com": "Manga18FX",
    "manhwaclub.net": "ManhwaClub",
    "mangaread.org": "MangaRead",
    "www.mangaread.org": "MangaRead",
}

# 阅读器预取：先抢前 N 张，再补全
READER_PRIORITY_COUNT = 16
READER_PRIORITY_WORKERS = 28
READER_REST_WORKERS = 48

# 章节图片 URL 列表缓存
CHAPTER_IMG_TTL = 1800  # 30 分钟
CHAPTER_IMG_MAX = 256

# 全局阅读图下载池：避免每章新建/销毁 ThreadPoolExecutor
_reader_pool: concurrent.futures.ThreadPoolExecutor | None = None
_reader_pool_lock = threading.Lock()

# url / host → 源名（章节列表拿到后写入，代理命中正确 Referer）
_url_source_lock = threading.Lock()
_url_source: dict[str, str] = {}
_host_source: dict[str, str] = {}
_URL_SOURCE_MAX = 8000


def _reader_executor() -> concurrent.futures.ThreadPoolExecutor:
    global _reader_pool
    if _reader_pool is None:
        with _reader_pool_lock:
            if _reader_pool is None:
                _reader_pool = concurrent.futures.ThreadPoolExecutor(
                    max_workers=READER_REST_WORKERS,
                    thread_name_prefix="img-dl",
                )
    return _reader_pool


def get_proxy_session(state):
    if state.proxy_session is None:
        with state.proxy_session_lock:
            if state.proxy_session is None:
                import requests as req
                from requests.adapters import HTTPAdapter
                from urllib3.util.retry import Retry

                session = req.Session()
                session.headers.update(
                    {
                        "User-Agent": (
                            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
                            "(KHTML, like Gecko) Chrome/145.0.0.0 Safari/537.36"
                        ),
                        "Accept": "image/avif,image/webp,image/apng,image/*,*/*;q=0.8",
                    }
                )
                adapter = HTTPAdapter(
                    pool_connections=120,
                    pool_maxsize=240,
                    max_retries=Retry(total=1, backoff_factor=0.05, status_forcelist=[502, 503, 504]),
                    pool_block=False,
                )
                session.mount("http://", adapter)
                session.mount("https://", adapter)
                state.proxy_session = session
    return state.proxy_session


def _source_by_name(state, name: str):
    if not name:
        return None
    for source in state.sources:
        if source.name == name:
            return source
    return None


def remember_image_sources(urls, source_name: str) -> None:
    """章节图列表返回后绑定源名，后续代理/预取走正确 session+Referer。"""
    if not source_name or not urls:
        return
    hosts = set()
    with _url_source_lock:
        for url in urls:
            if not url or url.startswith("data:"):
                continue
            _url_source[url] = source_name
            try:
                host = (urlparse(url).hostname or "").lower()
            except Exception:
                host = ""
            if host:
                _host_source[host] = source_name
                hosts.add(host)
        # 简单截断，避免无限涨
        if len(_url_source) > _URL_SOURCE_MAX:
            overflow = len(_url_source) - _URL_SOURCE_MAX // 2
            for key in list(_url_source.keys())[:overflow]:
                _url_source.pop(key, None)
        if len(_host_source) > 2000:
            for key in list(_host_source.keys())[:1000]:
                _host_source.pop(key, None)


def resolve_source_name(state, url: str, preferred: str = "") -> str:
    if preferred:
        return preferred
    with _url_source_lock:
        name = _url_source.get(url)
        if name:
            return name
        try:
            host = (urlparse(url).hostname or "").lower()
        except Exception:
            host = ""
        if host and host in _host_source:
            return _host_source[host]
        if host and host in CDN_SOURCE_ALIASES:
            return CDN_SOURCE_ALIASES[host]
        for alias_host, src_name in CDN_SOURCE_ALIASES.items():
            if host.endswith("." + alias_host) or host == alias_host:
                return src_name
    return ""


def find_session_for_url(state, url, preferred_source: str = ""):
    """为图片 URL 选带 Referer/连接池的 session，优先匹配显式源 / CDN / 源域名。"""
    preferred = resolve_source_name(state, url, preferred_source)
    if preferred:
        src = _source_by_name(state, preferred)
        if src is not None:
            return src.session, src.base_url.rstrip("/") + "/"

    host = ""
    try:
        host = urlparse(url).hostname or ""
    except Exception:
        host = ""
    host = host.lower()

    if host in CDN_SOURCE_ALIASES:
        src = _source_by_name(state, CDN_SOURCE_ALIASES[host])
        if src is not None:
            return src.session, src.base_url.rstrip("/") + "/"

    for alias_host, src_name in CDN_SOURCE_ALIASES.items():
        if host.endswith("." + alias_host) or host == alias_host:
            src = _source_by_name(state, src_name)
            if src is not None:
                return src.session, src.base_url.rstrip("/") + "/"

    for source in state.sources:
        if not source.base_url:
            continue
        if source.base_url in url:
            return source.session, source.base_url.rstrip("/") + "/"
        try:
            domain = source.base_url.split("//", 1)[1].split("/", 1)[0].lower()
        except Exception:
            continue
        if domain and domain in host:
            return source.session, source.base_url.rstrip("/") + "/"
        bare = domain[4:] if domain.startswith("www.") else domain
        if bare and bare in host:
            return source.session, source.base_url.rstrip("/") + "/"

    return get_proxy_session(state), (url.rsplit("/", 1)[0] + "/" if url else "")


def _store_image(state, url, data, ct):
    with state.img_cache_lock:
        if len(state.img_cache) >= state.img_cache_max:
            to_evict = max(1, state.img_cache_max // 10)
            oldest_keys = sorted(state.img_cache, key=lambda key: state.img_cache[key][2])[:to_evict]
            for key in oldest_keys:
                del state.img_cache[key]
        state.img_cache[url] = (data, ct or "image/jpeg", time.time())


def _fetch_bytes(state, url, timeout=(1.5, 6), preferred_source: str = ""):
    session, referer = find_session_for_url(state, url, preferred_source=preferred_source)
    headers = {
        "Referer": referer or (url.rsplit("/", 1)[0] + "/"),
        "Accept": "image/avif,image/webp,image/apng,image/*,*/*;q=0.8",
    }
    response = session.get(url, timeout=timeout, headers=headers)
    response.raise_for_status()
    data = response.content
    if not data or len(data) < 50:
        raise ValueError("image too small")
    ct = response.headers.get("Content-Type", "image/jpeg")
    return data, ct


def download_cover_to_cache(state, url, timeout=(1.5, 6), preferred_source: str = ""):
    if not url or url.startswith("data:"):
        return False
    now = time.time()
    with state.img_cache_lock:
        if url in state.img_cache:
            _, _, ts = state.img_cache[url]
            if now - ts < state.img_cache_ttl:
                return True

    with state.img_downloading_lock:
        if url in state.img_downloading:
            evt = state.img_downloading[url]
            # 读端短等：超时后让调用方自己决定是否再下，避免双层 12s 挂死
            evt.wait(timeout=5)
            with state.img_cache_lock:
                return url in state.img_cache
        evt = threading.Event()
        state.img_downloading[url] = evt

    try:
        data, ct = _fetch_bytes(state, url, timeout=timeout, preferred_source=preferred_source)
        _store_image(state, url, data, ct)
        return True
    except Exception:
        return False
    finally:
        evt.set()
        with state.img_downloading_lock:
            state.img_downloading.pop(url, None)


def prefetch_covers(state, results):
    urls = [item.get("cover") for item in results if item.get("cover") and not item["cover"].startswith("data:")]
    urls = [url for url in urls if url not in state.img_cache]
    if not urls:
        return

    def _do():
        try:
            pool = _reader_executor()
            futs = [pool.submit(download_cover_to_cache, state, url) for url in urls[:80]]
            done = 0
            for fut in concurrent.futures.as_completed(futs, timeout=20):
                try:
                    if fut.result():
                        done += 1
                except Exception:
                    pass
            print(f"[PREFETCH] {done}/{len(urls[:80])} covers cached")
        except (RuntimeError, TimeoutError):
            pass

    threading.Thread(target=_do, daemon=True, name="cover-prefetch").start()


def _dl_one_for_batch(state, url, evts, timeout=(1.5, 6), preferred_source: str = ""):
    if not url or url.startswith("data:"):
        return False
    with state.img_cache_lock:
        if url in state.img_cache:
            _, _, ts = state.img_cache[url]
            if time.time() - ts < state.img_cache_ttl:
                return True
    try:
        data, ct = _fetch_bytes(state, url, timeout=timeout, preferred_source=preferred_source)
        _store_image(state, url, data, ct)
        return True
    except Exception:
        return False
    finally:
        evt = evts.get(url)
        if evt:
            evt.set()
        with state.img_downloading_lock:
            state.img_downloading.pop(url, None)


def start_batch_prefetch(state, urls, priority_first=READER_PRIORITY_COUNT, preferred_source: str = ""):
    """后台预取章节图：先抢 priority_first 张，再补全剩余，避免尾图挤占首屏。"""
    now = time.time()
    with state.img_cache_lock:
        urls = [
            url
            for url in urls
            if url
            and not url.startswith("data:")
            and (url not in state.img_cache or now - state.img_cache[url][2] > state.img_cache_ttl)
        ]
    if not urls:
        return "all_cached", 0

    if preferred_source:
        remember_image_sources(urls, preferred_source)

    events = {}
    with state.img_downloading_lock:
        pending = []
        for url in urls:
            if url in state.img_downloading:
                continue
            evt = threading.Event()
            state.img_downloading[url] = evt
            events[url] = evt
            pending.append(url)

    if not pending:
        return "in_flight", 0

    def _bg_prefetch(url_list, evts, src_name):
        try:
            pool = _reader_executor()
            head = url_list[:priority_first]
            rest = url_list[priority_first:]
            done = 0

            # 首批同步抢完再补尾，保证首屏优先占连接
            if head:
                futs = [
                    pool.submit(_dl_one_for_batch, state, u, evts, (1.2, 5), src_name)
                    for u in head
                ]
                for fut in concurrent.futures.as_completed(futs, timeout=12):
                    try:
                        if fut.result():
                            done += 1
                    except Exception:
                        pass
            if rest:
                futs = [
                    pool.submit(_dl_one_for_batch, state, u, evts, (1.5, 8), src_name)
                    for u in rest
                ]
                for fut in concurrent.futures.as_completed(futs, timeout=90):
                    try:
                        if fut.result():
                            done += 1
                    except Exception:
                        pass
            print(f"[READER PREFETCH] {done}/{len(url_list)} images cached")
        except (RuntimeError, TimeoutError):
            # 超时/解释器退出：释放仍挂着的 event，避免代理端一直 wait
            for u, evt in evts.items():
                if not evt.is_set():
                    evt.set()
                with state.img_downloading_lock:
                    state.img_downloading.pop(u, None)
        except Exception as exc:
            print(f"[READER PREFETCH] error: {exc}")
            for u, evt in evts.items():
                if not evt.is_set():
                    evt.set()
                with state.img_downloading_lock:
                    state.img_downloading.pop(u, None)

    threading.Thread(
        target=_bg_prefetch,
        args=(pending, events, preferred_source or ""),
        daemon=True,
        name="reader-prefetch",
    ).start()
    return "started", len(pending)


# ---------- 章节图片 URL 列表缓存 ----------


def get_cached_chapter_images(state, chapter_url):
    if not chapter_url:
        return None
    with state.chapter_img_cache_lock:
        hit = state.chapter_img_cache.get(chapter_url)
        if not hit:
            return None
        images, ts = hit
        if time.time() - ts > state.chapter_img_cache_ttl:
            state.chapter_img_cache.pop(chapter_url, None)
            return None
        return list(images)


def put_cached_chapter_images(state, chapter_url, images):
    if not chapter_url or not images:
        return
    with state.chapter_img_cache_lock:
        if len(state.chapter_img_cache) >= state.chapter_img_cache_max:
            oldest = sorted(state.chapter_img_cache.items(), key=lambda kv: kv[1][1])[
                : max(1, state.chapter_img_cache_max // 5)
            ]
            for key, _ in oldest:
                state.chapter_img_cache.pop(key, None)
        state.chapter_img_cache[chapter_url] = (list(images), time.time())
