"""热门 / 最新列表缓存。

设计目标：首屏要快。
- 冷启动只同步抓各源第 1 页，短超时后立刻返回已完成结果
- 后续页在后台 expand，不阻塞首屏
- 缓存过期但未超 stale_ttl 时：先返回旧数据，后台静默刷新（SWR）
- 并发请求同一 pool 时共用一次构建，避免打爆源站
- 磁盘落盘：进程重启后可立刻用上次结果
"""
import concurrent.futures
import json
import os
import threading
import time

from config import CONFIG_DIR

_DISK_DIR = os.path.join(CONFIG_DIR, "listing_cache")
_disk_lock = threading.Lock()


def _disk_path(pool_key: str) -> str:
    safe = pool_key.replace(":", "__").replace("/", "_").replace("\\", "_")
    if not safe:
        safe = "default"
    return os.path.join(_DISK_DIR, f"{safe}.json")


def _load_disk_pool(state, pool_key: str):
    path = _disk_path(pool_key)
    try:
        if not os.path.isfile(path):
            return None
        with open(path, "r", encoding="utf-8") as f:
            data = json.load(f)
        items = data.get("items") or []
        if not items:
            return None
        pool_data = {
            "ts": float(data.get("ts") or 0),
            "items": items,
            "next_src_page": int(data.get("next_src_page") or 2),
            "exhausted": bool(data.get("exhausted")),
            "target": None,
            "method": data.get("method") or pool_key.split(":", 1)[0],
            "from_disk": True,
        }
        if time.time() - pool_data["ts"] > getattr(state, "stale_ttl", 86400):
            return None
        return pool_data
    except Exception:
        return None


def _save_disk_pool(pool_key: str, pool_data: dict):
    items = pool_data.get("items") or []
    if not items:
        return

    def _write():
        try:
            os.makedirs(_DISK_DIR, exist_ok=True)
            slim = []
            for item in items[:500]:
                slim.append({
                    "title": item.get("title", ""),
                    "url": item.get("url", ""),
                    "cover": item.get("cover"),
                    "genres": item.get("genres", ""),
                    "_source": item.get("_source", ""),
                })
            payload = {
                "ts": pool_data.get("ts") or time.time(),
                "items": slim,
                "next_src_page": pool_data.get("next_src_page", 2),
                "exhausted": bool(pool_data.get("exhausted")),
                "method": pool_data.get("method"),
            }
            path = _disk_path(pool_key)
            tmp = path + ".tmp"
            with _disk_lock:
                with open(tmp, "w", encoding="utf-8") as f:
                    json.dump(payload, f, ensure_ascii=False, separators=(",", ":"))
                os.replace(tmp, path)
        except Exception as exc:
            print(f"[LISTING-DISK] save {pool_key}: {exc}")

    threading.Thread(target=_write, daemon=True, name=f"listing-disk-{pool_key}").start()


def fetch_source_page(state, method_name, target_sources, src_page, timeout=None):
    """从所有源抓取第 src_page 页（并行，超时后收割已完成结果）。"""
    per_source = []
    any_has_more = False
    timeout = timeout if timeout is not None else getattr(state, "listing_fetch_timeout", 4.0)

    def _fetch(source):
        started = time.time()
        try:
            items = getattr(source, method_name)(src_page)
            latency_ms = int((time.time() - started) * 1000)
            for result in items:
                result["_source"] = source.name
                result["_latency_ms"] = latency_ms
            state.source_health[source.name] = {
                "status": "online",
                "ts": time.time(),
                "ms": latency_ms,
            }
            return items
        except Exception:
            state.source_health[source.name] = {
                "status": "offline",
                "ts": time.time(),
                "ms": -1,
            }
            return []

    if not target_sources:
        return [], False

    workers = min(max(1, len(target_sources)), getattr(state, "listing_max_workers", 8))
    pool = concurrent.futures.ThreadPoolExecutor(max_workers=workers)
    futures = {pool.submit(_fetch, source): source for source in target_sources}
    try:
        for future in concurrent.futures.as_completed(futures, timeout=timeout):
            try:
                result = future.result(timeout=0.05)
                if result:
                    per_source.append(result)
                    if len(result) >= 5:
                        any_has_more = True
            except Exception:
                pass
    except (TimeoutError, concurrent.futures.TimeoutError):
        for future, source in futures.items():
            if future.done():
                try:
                    result = future.result(timeout=0)
                    if result:
                        per_source.append(result)
                        if len(result) >= 5:
                            any_has_more = True
                except Exception:
                    pass
            else:
                state.source_health[source.name] = {"status": "offline", "ts": time.time()}
                future.cancel()
    try:
        pool.shutdown(wait=False, cancel_futures=True)
    except TypeError:
        pool.shutdown(wait=False)

    all_items = []
    if per_source:
        max_len = max(len(group) for group in per_source)
        for index in range(max_len):
            for group in per_source:
                if index < len(group):
                    all_items.append(group[index])
    return all_items, any_has_more


def dedup_items(items):
    seen = set()
    unique = []
    for result in items:
        url = result.get("url", "")
        if url not in seen:
            seen.add(url)
            unique.append(result)
    return unique


def resolve_targets(state, src_name):
    if src_name:
        return [source for source in state.sources if source.name == src_name]
    active = []
    now = time.time()
    for source in state.sources:
        health = state.source_health.get(source.name)
        if health and health["status"] == "offline" and now - health["ts"] < state.health_ttl:
            continue
        active.append(source)
    return active if active else list(state.sources)


def _pool_age(pool_data):
    return time.time() - pool_data.get("ts", 0)


def _is_fresh(state, pool_data):
    return bool(pool_data.get("items")) and _pool_age(pool_data) < state.cache_ttl


def _is_servable_stale(state, pool_data):
    stale_ttl = getattr(state, "stale_ttl", 86400)
    return bool(pool_data.get("items")) and _pool_age(pool_data) < stale_ttl


def _kick_refresh(state, prefetch_covers, pool_key, method_name, src_name):
    """后台静默刷新 pool（不阻塞调用方）。"""
    if pool_key in state.refreshing:
        return
    with state.expand_lock:
        if pool_key in state.refreshing:
            return
        state.refreshing.add(pool_key)

    def _work():
        try:
            target = resolve_targets(state, src_name)
            items, has_more = fetch_source_page(state, method_name, target, 1)
            if not items:
                return
            unique = dedup_items(items)
            with state.expand_lock:
                old = state.listing_pool.get(pool_key)
                if old and old.get("items"):
                    new_urls = {item.get("url", "") for item in unique}
                    tail = [item for item in old["items"] if item.get("url", "") not in new_urls]
                    merged = unique + tail
                    old["items"] = merged
                    old["ts"] = time.time()
                    old["target"] = target
                    old["method"] = method_name
                    old["next_src_page"] = 2
                    old["exhausted"] = not has_more and len(tail) == 0
                    old.pop("from_disk", None)
                    pool_data = old
                else:
                    pool_data = {
                        "ts": time.time(),
                        "items": unique,
                        "next_src_page": 2,
                        "exhausted": not has_more,
                        "target": target,
                        "method": method_name,
                    }
                    state.listing_pool[pool_key] = pool_data
            prefetch_covers(unique[: state.page_size])
            _save_disk_pool(pool_key, pool_data)
            if not pool_data["exhausted"]:
                ensure_bg_expand(state, prefetch_covers, pool_key, pool_data)
        except Exception as exc:
            print(f"[LISTING-REFRESH] {pool_key}: {exc}")
        finally:
            with state.expand_lock:
                state.refreshing.discard(pool_key)

    threading.Thread(target=_work, daemon=True, name=f"listing-refresh-{pool_key}").start()


def _build_pool(state, prefetch_covers, method_name, src_name):
    """同步构建：只抓第 1 源页，尽快返回。"""
    target = resolve_targets(state, src_name)
    items, has_more = fetch_source_page(state, method_name, target, 1)
    unique = dedup_items(items)
    ts = time.time()
    if not unique:
        ts = time.time() - state.cache_ttl + 15
    pool_data = {
        "ts": ts,
        "items": unique,
        "next_src_page": 2,
        "exhausted": not has_more if unique else True,
        "target": target,
        "method": method_name,
    }
    if unique:
        prefetch_covers(unique[: state.page_size])
    return pool_data


def get_or_create_pool(state, prefetch_covers, method_name, src_name=""):
    pool_key = f"{method_name}:{src_name}"
    now = time.time()

    existing = state.listing_pool.get(pool_key)
    if existing and _is_fresh(state, existing):
        return existing
    if existing and _is_servable_stale(state, existing):
        _kick_refresh(state, prefetch_covers, pool_key, method_name, src_name)
        return existing

    disk = _load_disk_pool(state, pool_key)
    if disk:
        disk["target"] = resolve_targets(state, src_name)
        state.listing_pool[pool_key] = disk
        if _is_fresh(state, disk):
            return disk
        if _is_servable_stale(state, disk):
            _kick_refresh(state, prefetch_covers, pool_key, method_name, src_name)
            return disk

    builder = None
    wait_evt = None
    with state.expand_lock:
        existing = state.listing_pool.get(pool_key)
        if existing and _is_fresh(state, existing):
            return existing
        if existing and _is_servable_stale(state, existing):
            _kick_refresh(state, prefetch_covers, pool_key, method_name, src_name)
            return existing
        if pool_key in state.building:
            wait_evt = state.building[pool_key]
        else:
            wait_evt = threading.Event()
            state.building[pool_key] = wait_evt
            builder = True

    if not builder:
        wait_evt.wait(timeout=getattr(state, "listing_fetch_timeout", 4.0) + 1.5)
        ready = state.listing_pool.get(pool_key)
        if ready and ready.get("items"):
            return ready
        with state.expand_lock:
            if pool_key in state.building:
                wait_evt = state.building[pool_key]
                builder = False
            else:
                wait_evt = threading.Event()
                state.building[pool_key] = wait_evt
                builder = True
        if not builder:
            wait_evt.wait(timeout=getattr(state, "listing_fetch_timeout", 4.0) + 1.0)
            ready = state.listing_pool.get(pool_key)
            if ready:
                return ready
            return {
                "ts": now,
                "items": [],
                "next_src_page": 1,
                "exhausted": True,
                "target": resolve_targets(state, src_name),
                "method": method_name,
            }

    try:
        pool_data = _build_pool(state, prefetch_covers, method_name, src_name)
        state.listing_pool[pool_key] = pool_data
        if pool_data.get("items"):
            _save_disk_pool(pool_key, pool_data)
        return pool_data
    finally:
        with state.expand_lock:
            evt = state.building.pop(pool_key, None)
            if evt:
                evt.set()


def expand_pool(state, prefetch_covers, pool_key, pool_data, count=None):
    if pool_data["exhausted"]:
        return
    with state.expand_lock:
        if pool_key in state.expanding:
            return
        state.expanding.add(pool_key)
    try:
        target = pool_data.get("target") or resolve_targets(state, "")
        method = pool_data["method"]
        rounds = count or state.expand_src_pages
        start = pool_data["next_src_page"]
        end = start + rounds

        new_items = []
        exhausted = False
        next_src = start
        for src_page in range(start, end):
            items, has_more = fetch_source_page(state, method, target, src_page)
            new_items.extend(items)
            next_src = src_page + 1
            if not has_more:
                exhausted = True
                break

        if new_items:
            existing_urls = {item.get("url", "") for item in pool_data["items"]}
            added = []
            for result in new_items:
                url = result.get("url", "")
                if url and url not in existing_urls:
                    existing_urls.add(url)
                    pool_data["items"].append(result)
                    added.append(result)
            if added:
                prefetch_covers(added[: state.page_size])

        pool_data["next_src_page"] = next_src
        pool_data["exhausted"] = exhausted
        if pool_data.get("items"):
            _save_disk_pool(pool_key, pool_data)
    finally:
        with state.expand_lock:
            state.expanding.discard(pool_key)


def ensure_bg_expand(state, prefetch_covers, pool_key, pool_data):
    if pool_data["exhausted"] or pool_key in state.bg_loop_running:
        return
    state.bg_loop_running.add(pool_key)

    def _bg_loop():
        try:
            idle_rounds = 0
            while not pool_data["exhausted"]:
                before = len(pool_data["items"])
                expand_pool(state, prefetch_covers, pool_key, pool_data)
                after = len(pool_data["items"])
                if after == before:
                    idle_rounds += 1
                    if idle_rounds >= 3:
                        pool_data["exhausted"] = True
                        break
                else:
                    idle_rounds = 0
                pages_ready = max(1, (after + state.page_size - 1) // state.page_size)
                time.sleep(0.3 if pages_ready < 4 else 1.0)
        except RuntimeError:
            # 解释器退出时线程池已关闭，静默收尾
            pass
        except Exception as exc:
            print(f"[LISTING-EXPAND] {pool_key}: {exc}")
        finally:
            state.bg_loop_running.discard(pool_key)

    threading.Thread(target=_bg_loop, daemon=True, name=f"listing-expand-{pool_key}").start()


def start_auto_refresh(state, prefetch_covers, interval=240):
    """定时后台刷新主 pool（无源筛选的热门/最新），让缓存始终保持新鲜。

    间隔（默认 240s）小于 cache_ttl（300s），因此用户请求命中时缓存永远
    处于新鲜状态，不需要再等一次 SWR 冷启动。刷新复用 _kick_refresh，
    单个 pool 失败不影响另一个，也不会让循环退出。
    """
    if getattr(state, "auto_refresh_started", False):
        return
    state.auto_refresh_started = True

    # 只刷新无源筛选的两个主 pool，带源筛选的子 pool 沿用现有 SWR 机制即可
    targets = [("get_popular", ""), ("get_latest", "")]

    def _loop():
        while True:
            time.sleep(interval)
            for method_name, src_name in targets:
                pool_key = f"{method_name}:{src_name}"
                try:
                    _kick_refresh(state, prefetch_covers, pool_key, method_name, src_name)
                    print(f"[AUTO-REFRESH] kicked {pool_key}")
                except Exception as exc:
                    print(f"[AUTO-REFRESH] {pool_key} failed: {exc}")

    threading.Thread(target=_loop, daemon=True, name="listing-auto-refresh").start()


def _latency_map(state) -> dict:
    out = {}
    health = getattr(state, "source_health", None) or {}
    for name, row in health.items():
        if isinstance(row, dict) and isinstance(row.get("ms"), (int, float)):
            out[name] = row["ms"]
    return out


def _view_items(state, pool_data) -> list:
    """返回用于分页展示的条目；开启同名去重时仅对撞车组精算。

    结果按 (raw 条数, 去重开关) 缓存在 pool 上，同一次 pool 翻页不重复探测。
    """
    raw = pool_data.get("items") or []
    if not raw:
        return []
    enabled = bool(state.config.get("listing_dedupe", True))
    if not enabled:
        pool_data.pop("_view_cache", None)
        return raw

    cache = pool_data.get("_view_cache")
    # raw 列表原地 append 时 id 不变但 len 变；len 变化即失效
    if cache and cache.get("sig") == (len(raw), True) and cache.get("items") is not None:
        return cache["items"]

    try:
        from .listing_dedupe import dedupe_listing_items, strip_dedupe_fields

        t0 = time.time()
        deduped = dedupe_listing_items(
            raw,
            state.sources,
            latency_by_source=_latency_map(state),
            enabled=True,
        )
        view = strip_dedupe_fields(deduped)
        cost = time.time() - t0
        if cost > 0.3:
            print(f"[LISTING-DEDUPE] view {len(raw)}→{len(view)} in {cost:.2f}s")
        pool_data["_view_cache"] = {"sig": (len(raw), True), "items": view}
        return view
    except Exception as exc:
        print(f"[LISTING-DEDUPE] {exc}")
        return raw


def fetch_listing(state, prefetch_covers, method_name: str, src_name: str = "", page: int = 1):
    pool_data = get_or_create_pool(state, prefetch_covers, method_name, src_name)
    pool_key = f"{method_name}:{src_name}"

    # 用原始池估页，避免在扩页阶段多次做撞车章节探测
    raw_total = len(pool_data.get("items") or [])
    raw_pages = max(1, (raw_total + state.page_size - 1) // state.page_size) if raw_total else 1

    if page > raw_pages and not pool_data["exhausted"]:
        for _ in range(20):
            if pool_key not in state.expanding:
                break
            time.sleep(0.15)
        raw_total = len(pool_data.get("items") or [])
        raw_pages = max(1, (raw_total + state.page_size - 1) // state.page_size) if raw_total else 1
        if page > raw_pages:
            items_before = len(pool_data["items"])
            needed = page * state.page_size
            extra = min(max(1, (needed - items_before) // max(1, state.page_size) + 2), 6)
            expand_pool(state, prefetch_covers, pool_key, pool_data, extra)
            if len(pool_data["items"]) == items_before:
                pool_data["exhausted"] = True

    if page >= 1 and not pool_data["exhausted"]:
        ensure_bg_expand(state, prefetch_covers, pool_key, pool_data)

    view = _view_items(state, pool_data)
    total = len(view)
    total_pages = max(1, (total + state.page_size - 1) // state.page_size) if total else 1
    start = (page - 1) * state.page_size
    end = start + state.page_size
    items = view[start:end]
    exhausted = pool_data["exhausted"]
    has_next = (not exhausted and page <= total_pages) or page < total_pages
    return {
        "items": items,
        "page": page,
        "total_pages": total_pages,
        "has_next": has_next,
        "dedupe": bool(state.config.get("listing_dedupe", True)),
    }
