"""热门/新作同名去重：有效章节(拆 Raw) 60% + 速度 40%。

仅对撞车组拉章节；独苗直接保留。
章节探测：全组一次并行、总预算约 1s，超时后立刻按已有数据打分，
绝不因慢源 get_chapters 阻塞列表首屏。
"""
from __future__ import annotations

import json
import os
import re
import threading
import time
from concurrent.futures import ThreadPoolExecutor, as_completed
from typing import Any

from config import CONFIG_DIR

_CACHE_PATH = os.path.join(CONFIG_DIR, "listing_dedupe_cache.json")
_CACHE_TTL = 12 * 3600
_FAIL_CACHE_TTL = 10 * 60  # 探测失败 / 0 章：短缓存，避免 12h 锁死差结果
_PROBE_BUDGET = 1.0  # 整次去重章节探测总墙钟上限（秒）
_MAX_PROBES = 20  # 单次最多探测多少条（超了的用速度分）
_MAX_WORKERS = 8

_cache_lock = threading.Lock()
_mem_cache: dict[str, dict] = {}
_cache_loaded = False

_PUNCT_RE = re.compile(r"[\s\W_]+", re.UNICODE)
_RAW_TITLE_RE = re.compile(
    r"(?:\braw\b|uncensored|무수정|무검열|未審查|未审查)",
    re.I,
)
_RAW_CHAPTER_RE = re.compile(
    r"(?:\braw\b|uncensored|무수정|무검열|未審查|未审查)",
    re.I,
)


def norm_title(title: str) -> str:
    t = (title or "").strip().lower()
    t = _PUNCT_RE.sub(" ", t)
    return re.sub(r"\s+", " ", t).strip()


def title_version(title: str) -> str:
    return "raw" if _RAW_TITLE_RE.search(title or "") else "default"


def dedupe_key(title: str) -> str:
    return f"{norm_title(title)}#{title_version(title)}"


def is_raw_chapter_title(title: str) -> bool:
    return bool(_RAW_CHAPTER_RE.search(title or ""))


def classify_chapters(chapters: list) -> dict:
    raw_n = 0
    non_raw_n = 0
    for ch in chapters or []:
        if isinstance(ch, dict):
            name = ch.get("title") or ch.get("name") or ""
        else:
            name = str(ch)
        if is_raw_chapter_title(name):
            raw_n += 1
        else:
            non_raw_n += 1
    return {
        "raw_n": raw_n,
        "non_raw_n": non_raw_n,
        "effective": max(raw_n, non_raw_n),
    }


def _cache_key(source: str, url: str) -> str:
    return f"{source}|{url}"


def _load_cache() -> None:
    global _cache_loaded, _mem_cache
    if _cache_loaded:
        return
    with _cache_lock:
        if _cache_loaded:
            return
        try:
            if os.path.isfile(_CACHE_PATH):
                with open(_CACHE_PATH, "r", encoding="utf-8") as f:
                    data = json.load(f)
                if isinstance(data, dict):
                    _mem_cache = data
        except Exception:
            _mem_cache = {}
        _cache_loaded = True


def _save_cache_async() -> None:
    def _write():
        try:
            os.makedirs(CONFIG_DIR, exist_ok=True)
            with _cache_lock:
                payload = dict(_mem_cache)
            tmp = _CACHE_PATH + ".tmp"
            with open(tmp, "w", encoding="utf-8") as f:
                json.dump(payload, f, ensure_ascii=False, separators=(",", ":"))
            try:
                os.replace(tmp, _CACHE_PATH)
            except OSError:
                try:
                    if os.path.isfile(tmp):
                        os.remove(tmp)
                except OSError:
                    pass
        except Exception as exc:
            print(f"[LISTING-DEDUPE] cache save: {exc}")

    threading.Thread(target=_write, daemon=True, name="listing-dedupe-cache").start()


def get_cached_counts(source: str, url: str) -> dict | None:
    _load_cache()
    key = _cache_key(source, url)
    with _cache_lock:
        row = _mem_cache.get(key)
    if not row:
        return None
    ts = float(row.get("ts") or 0)
    age = time.time() - ts
    eff = int(row.get("effective") or 0)
    # 失败/0 章用短 TTL，成功结果用长 TTL
    ttl = _CACHE_TTL if eff > 0 else _FAIL_CACHE_TTL
    if age > ttl:
        return None
    return row


def set_cached_counts(source: str, url: str, counts: dict) -> None:
    if not source or not url:
        return
    _load_cache()
    key = _cache_key(source, url)
    row = {
        "raw_n": int(counts.get("raw_n") or 0),
        "non_raw_n": int(counts.get("non_raw_n") or 0),
        "effective": int(counts.get("effective") or 0),
        "ts": time.time(),
    }
    with _cache_lock:
        _mem_cache[key] = row
    _save_cache_async()


def _apply_counts(item: dict, counts: dict) -> None:
    item["_effective"] = int(counts.get("effective") or 0)
    item["_raw_n"] = int(counts.get("raw_n") or 0)
    item["_non_raw_n"] = int(counts.get("non_raw_n") or 0)


def _score_group(candidates: list[dict]) -> dict:
    """candidates: items with _effective, _latency_ms"""
    max_eff = max((c.get("_effective") or 0) for c in candidates) or 0
    lats = [c.get("_latency_ms") for c in candidates]
    valid_lats = [x for x in lats if isinstance(x, (int, float)) and x >= 0]
    min_lat = min(valid_lats) if valid_lats else 0
    max_lat = max(valid_lats) if valid_lats else 0

    best = None
    best_key = None
    for c in candidates:
        eff = int(c.get("_effective") or 0)
        chapter_score = (60.0 * eff / max_eff) if max_eff > 0 else 0.0
        lat = c.get("_latency_ms")
        if not isinstance(lat, (int, float)) or lat < 0:
            speed_score = 20.0 if len(candidates) > 1 else 40.0
            lat_for_tie = 10**9
        elif max_lat <= min_lat:
            speed_score = 40.0
            lat_for_tie = float(lat)
        else:
            speed_score = 40.0 * (1.0 - (float(lat) - min_lat) / (max_lat - min_lat))
            lat_for_tie = float(lat)
        total = chapter_score + speed_score
        src = c.get("_source") or ""
        key = (total, eff, -lat_for_tie, src)
        if best is None or key > best_key:
            best = c
            best_key = key
    return best


def _probe_chapters(source_obj, manga_url: str) -> dict:
    try:
        chapters = source_obj.get_chapters(manga_url)
        return classify_chapters(chapters)
    except Exception:
        return {"raw_n": 0, "non_raw_n": 0, "effective": 0}


def _batch_probe(
    need_probe: list[dict],
    source_by_name: dict,
    budget: float = _PROBE_BUDGET,
) -> None:
    """并行探测；严格墙钟预算；shutdown(wait=False) 不挂等慢请求。"""
    if not need_probe:
        return

    def _one(item: dict):
        src_name = item.get("_source") or ""
        url = item.get("url") or ""
        src_obj = source_by_name.get(src_name)
        if not src_obj or not url:
            return item, {"raw_n": 0, "non_raw_n": 0, "effective": 0}
        return item, _probe_chapters(src_obj, url)

    workers = min(_MAX_WORKERS, len(need_probe))
    pool = ThreadPoolExecutor(max_workers=workers)
    try:
        futs = [pool.submit(_one, it) for it in need_probe]
        deadline = time.time() + max(0.05, budget)
        try:
            for fut in as_completed(futs, timeout=budget):
                remaining = deadline - time.time()
                if remaining <= 0:
                    break
                try:
                    item, counts = fut.result(timeout=min(0.05, remaining))
                except Exception:
                    continue
                _apply_counts(item, counts)
                set_cached_counts(item.get("_source") or "", item.get("url") or "", counts)
        except TimeoutError:
            pass
        # 未完成：当 0 章处理，短缓存，避免立刻再打源
        for item in need_probe:
            if "_effective" not in item:
                zero = {"raw_n": 0, "non_raw_n": 0, "effective": 0}
                _apply_counts(item, zero)
                set_cached_counts(item.get("_source") or "", item.get("url") or "", zero)
    finally:
        # 关键：绝不等待挂起的 get_chapters
        try:
            pool.shutdown(wait=False, cancel_futures=True)
        except TypeError:
            pool.shutdown(wait=False)


def resolve_collision_group(
    candidates: list[dict],
    source_by_name: dict,
    latency_by_source: dict | None = None,
) -> dict:
    """单组兼容入口（测试/外部调用）：缓存 → 并行探测 → 打分。"""
    latency_by_source = latency_by_source or {}
    need_probe = []
    for item in candidates:
        src = item.get("_source") or ""
        url = item.get("url") or ""
        cached = get_cached_counts(src, url) if url else None
        if cached:
            _apply_counts(item, cached)
        else:
            need_probe.append(item)
        lat = latency_by_source.get(src)
        if lat is None and isinstance(item.get("_latency_ms"), (int, float)):
            lat = item.get("_latency_ms")
        item["_latency_ms"] = lat if lat is not None else -1

    _batch_probe(need_probe, source_by_name, budget=_PROBE_BUDGET)
    return _score_group(candidates) or candidates[0]


def dedupe_listing_items(
    items: list[dict],
    sources: list,
    latency_by_source: dict | None = None,
    enabled: bool = True,
) -> list[dict]:
    """按 dedupe_key 分组，每组保留评分最高的一项。

    章节探测跨组合并为一次并行批处理，总预算约 1s。
    """
    if not enabled or not items:
        return items

    source_by_name = {s.name: s for s in (sources or [])}
    latency_by_source = latency_by_source or {}

    groups: dict[str, list[dict]] = {}
    order: list[str] = []
    for item in items:
        key = dedupe_key(item.get("title") or "")
        if not key or key == "#default":
            key = f"url:{(item.get('url') or '')}#{item.get('_source') or ''}"
        if key not in groups:
            groups[key] = []
            order.append(key)
        groups[key].append(item)

    # 1) 填 latency + 读缓存；收集需探测项
    need_probe: list[dict] = []
    for key in order:
        cands = groups[key]
        for item in cands:
            src = item.get("_source") or ""
            lat = latency_by_source.get(src)
            if lat is None and isinstance(item.get("_latency_ms"), (int, float)):
                lat = item.get("_latency_ms")
            item["_latency_ms"] = lat if lat is not None else -1

        if len(cands) == 1:
            continue
        for item in cands:
            src = item.get("_source") or ""
            url = item.get("url") or ""
            cached = get_cached_counts(src, url) if url else None
            if cached:
                _apply_counts(item, cached)
            else:
                need_probe.append(item)

    # 2) 截断探测量：优先列表靠前的撞车项（order 即首次出现序）
    if len(need_probe) > _MAX_PROBES:
        for item in need_probe[_MAX_PROBES:]:
            zero = {"raw_n": 0, "non_raw_n": 0, "effective": 0}
            _apply_counts(item, zero)
        need_probe = need_probe[:_MAX_PROBES]

    # 3) 一次并行批探测（硬预算）
    _batch_probe(need_probe, source_by_name, budget=_PROBE_BUDGET)

    # 4) 未标 effective 的（独苗或已处理）兜底 0，再打分
    out: list[Any] = []
    for key in order:
        cands = groups[key]
        if len(cands) == 1:
            out.append(cands[0])
            continue
        for item in cands:
            if "_effective" not in item:
                _apply_counts(item, {"raw_n": 0, "non_raw_n": 0, "effective": 0})
        out.append(_score_group(cands) or cands[0])
    return out


def strip_dedupe_fields(items: list[dict]) -> list[dict]:
    """去掉内部打分字段，避免污染 API。"""
    drop = {"_effective", "_raw_n", "_non_raw_n", "_latency_ms"}
    cleaned = []
    for item in items:
        if any(k in item for k in drop):
            cleaned.append({k: v for k, v in item.items() if k not in drop})
        else:
            cleaned.append(item)
    return cleaned
