"""
下载任务管理器 (Web 版)
逐章任务队列，支持暂停/恢复/取消，速度统计，失败重试

架构:
  1. 流水线预取: 并行预取章节图片 URL（与下载重叠）
  2. 全局图片池: 所有章节图片进同一大线程池
  3. 高并发默认 + 进度节流（避免 UI 回调拖垮下载）
"""
import os
import re
import time
import threading
import difflib
from enum import Enum
from concurrent.futures import ThreadPoolExecutor, as_completed, wait, FIRST_COMPLETED
from collections import deque


class TaskStatus(Enum):
    WAITING = "Waiting"
    DOWNLOADING = "Downloading"
    PAUSED = "Paused"
    COMPLETED = "Completed"
    FAILED = "Failed"
    CANCELLED = "Cancelled"


class SimpleSignal:
    """简易信号/回调系统"""
    def __init__(self):
        self._callbacks = []

    def connect(self, fn):
        self._callbacks.append(fn)

    def emit(self, *args):
        for fn in self._callbacks:
            try:
                fn(*args)
            except Exception:
                pass


class ChapterTask:
    """单章节下载任务"""
    __slots__ = (
        "chapter_title", "chapter_url", "manga_title", "source",
        "save_dir", "status", "progress", "total", "speed",
        "error", "is_raw", "chapter_num",
    )

    def __init__(self, chapter_title, chapter_url, manga_title, source,
                 save_dir, is_raw=False, chapter_num=""):
        self.chapter_title = chapter_title
        self.chapter_url = chapter_url
        self.manga_title = manga_title
        self.source = source
        self.save_dir = save_dir
        self.status = TaskStatus.WAITING
        self.progress = 0
        self.total = 0
        self.speed = 0.0
        self.error = ""
        self.is_raw = is_raw
        self.chapter_num = chapter_num


def extract_chapter_number(title: str) -> str:
    m = re.search(r'(\d+(?:\.\d+)?)', title)
    return m.group(1) if m else title


def format_chapter_dir(chapter_num: str, is_raw: bool) -> str:
    try:
        num = float(chapter_num)
        if num == int(num):
            formatted = f"{int(num):02d}"
        else:
            formatted = chapter_num
    except (ValueError, TypeError):
        formatted = re.sub(r'[<>:"/\\|?*]', '_', str(chapter_num))
    name = f"第{formatted}话"
    if is_raw:
        name += "_raw"
    return name


class DownloadManager:
    """
    下载管理器 — 流水线预取 + 全局图片池

    流程:
      阶段0: add_tasks()
      阶段1: _prefetch_pipeline()     → 并行预取图片 URL
      阶段2: _download_chapter()      → 全局池并发写盘
    """

    def __init__(self, chapter_concurrency=80, image_concurrency=500):
        self.tasks: list[ChapterTask] = []
        self.chapter_concurrency = chapter_concurrency
        self.image_concurrency = image_concurrency
        self._stop_event = threading.Event()
        self._pause_events: dict[int, threading.Event] = {}
        self._thread = None
        self._lock = threading.Lock()
        self._running = False

        self._prefetch_cache: dict[int, list[str]] = {}
        self._prefetch_ready: dict[int, threading.Event] = {}

        self._current_workers = image_concurrency
        self._speed_history: deque[float] = deque(maxlen=10)
        self._global_bytes = 0
        self._global_start = 0.0
        self._bytes_lock = threading.Lock()

        self._image_pool: ThreadPoolExecutor | None = None

        self.task_updated = SimpleSignal()
        self.task_log = SimpleSignal()
        self.all_done = SimpleSignal()
        self.speed_updated = SimpleSignal()
        self.fallback_sources = []

    def clear(self):
        with self._lock:
            self.tasks.clear()
            self._pause_events.clear()
            self._prefetch_cache.clear()
            self._prefetch_ready.clear()
            self._global_bytes = 0

    def set_fallback_sources(self, sources):
        self.fallback_sources = sources or []

    def add_tasks(self, chapters: list[dict], manga_title: str, source,
                  save_dir: str):
        with self._lock:
            for ch in chapters:
                title = ch["title"]
                is_raw = "raw" in title.lower()
                ch_num = extract_chapter_number(title)
                task = ChapterTask(
                    chapter_title=title, chapter_url=ch["url"],
                    manga_title=manga_title, source=source,
                    save_dir=save_dir, is_raw=is_raw, chapter_num=ch_num,
                )
                idx = len(self.tasks)
                self.tasks.append(task)
                self._pause_events[idx] = threading.Event()
                self._pause_events[idx].set()
                self._prefetch_ready[idx] = threading.Event()

    def start(self):
        if self._running:
            return
        self._stop_event.clear()
        self._running = True
        self._global_start = time.time()
        self._global_bytes = 0
        # 实际可用线程数：配置值夹在合理区间
        workers = max(64, min(int(self.image_concurrency or 500), 800))
        self._current_workers = workers
        self.image_concurrency = workers
        self._image_pool = ThreadPoolExecutor(
            max_workers=workers,
            thread_name_prefix="dl-img",
        )
        self._thread = threading.Thread(target=self._run, daemon=True, name="dl-main")
        self._thread.start()

    def stop_all(self):
        self._stop_event.set()
        for ev in self._pause_events.values():
            ev.set()
        for ev in self._prefetch_ready.values():
            ev.set()
        self._running = False

    def pause_task(self, idx: int):
        if 0 <= idx < len(self.tasks):
            self._pause_events[idx].clear()
            self.tasks[idx].status = TaskStatus.PAUSED
            self.task_updated.emit(idx)

    def resume_task(self, idx: int):
        if 0 <= idx < len(self.tasks):
            self._pause_events[idx].set()
            if self.tasks[idx].status == TaskStatus.PAUSED:
                self.tasks[idx].status = TaskStatus.WAITING
                self.task_updated.emit(idx)

    def cancel_task(self, idx: int):
        if 0 <= idx < len(self.tasks):
            self.tasks[idx].status = TaskStatus.CANCELLED
            self._pause_events[idx].set()
            self._prefetch_ready[idx].set()
            self.task_updated.emit(idx)

    def _run(self):
        # 速度采样（仅日志/展示，不假调节线程池）
        speed_thread = threading.Thread(target=self._speed_loop, daemon=True, name="dl-speed")
        speed_thread.start()

        prefetch_thread = threading.Thread(
            target=self._prefetch_pipeline, daemon=True, name="dl-prefetch"
        )
        prefetch_thread.start()

        # 章节并发：至少 16，最多 120（再高多半被图片池占满）
        ch_workers = max(16, min(int(self.chapter_concurrency or 80), 120))
        sem = threading.Semaphore(ch_workers)
        threads = []

        for idx, task in enumerate(self.tasks):
            if self._stop_event.is_set():
                break
            if task.status in (TaskStatus.COMPLETED, TaskStatus.CANCELLED):
                continue

            sem.acquire()
            if self._stop_event.is_set():
                sem.release()
                break

            t = threading.Thread(
                target=self._download_chapter,
                args=(idx, sem),
                daemon=True,
                name=f"dl-ch-{idx}",
            )
            t.start()
            threads.append(t)

        for t in threads:
            t.join()

        if self._image_pool:
            self._image_pool.shutdown(wait=False, cancel_futures=True)
            self._image_pool = None

        self._running = False
        self._stop_event.set()
        self.all_done.emit()

    def _prefetch_pipeline(self):
        """并行预取图片 URL；完成一章就 set ready，下载侧可立刻开跑。"""
        total = len(self.tasks)
        self.task_log.emit(f"[PREFETCH] 开始预取图片URL ({total} 章)...")

        def _fetch_one(idx: int):
            task = self.tasks[idx]
            if self._stop_event.is_set() or task.status == TaskStatus.CANCELLED:
                self._prefetch_ready[idx].set()
                return
            try:
                images = task.source.get_chapter_images(task.chapter_url)
                self._prefetch_cache[idx] = images or []
            except Exception as e:
                self._prefetch_cache[idx] = []
                self.task_log.emit(f"[PREFETCH] {task.chapter_title} 预取失败: {e}")
            finally:
                self._prefetch_ready[idx].set()

        # HTML 解析轻，给足 IO 并发；上限 80 避免把源站打爆
        prefetch_workers = max(8, min(total, 80))
        pool = ThreadPoolExecutor(max_workers=prefetch_workers, thread_name_prefix="dl-pf")
        try:
            futs = []
            for idx in range(total):
                if self._stop_event.is_set():
                    break
                task = self.tasks[idx]
                if task.status in (TaskStatus.COMPLETED, TaskStatus.CANCELLED):
                    self._prefetch_ready[idx].set()
                    continue
                futs.append(pool.submit(_fetch_one, idx))
            for f in as_completed(futs):
                if self._stop_event.is_set():
                    break
                try:
                    f.result()
                except Exception:
                    pass
        finally:
            try:
                pool.shutdown(wait=False, cancel_futures=True)
            except TypeError:
                pool.shutdown(wait=False)

        done_count = sum(1 for v in self._prefetch_cache.values() if v)
        self.task_log.emit(f"[PREFETCH] 预取完成: {done_count}/{total} 章节")

    def _download_chapter(self, idx: int, sem: threading.Semaphore):
        task = self.tasks[idx]
        max_retries = 2  # 应用层短重试；图片 session 不再 urllib3 重试

        try:
            self._pause_events[idx].wait()
            if self._stop_event.is_set() or task.status == TaskStatus.CANCELLED:
                return

            task.status = TaskStatus.DOWNLOADING
            self.task_updated.emit(idx)
            self.task_log.emit(f"[START] {task.chapter_title}")

            # 等预取；超时后同步兜底
            self._prefetch_ready[idx].wait(timeout=45)
            images = self._prefetch_cache.get(idx)

            if not images:
                self.task_log.emit(f"[FALLBACK] {task.chapter_title} 预取为空, 同步获取...")
                try:
                    images = task.source.get_chapter_images(task.chapter_url)
                except Exception as e:
                    images = []
                    self.task_log.emit(f"[FALLBACK] 同步失败: {e}")

            if not images:
                task.status = TaskStatus.FAILED
                task.error = "No images found"
                self.task_updated.emit(idx)
                self.task_log.emit(f"[FAIL] {task.chapter_title}: no images")
                return

            task.total = len(images)

            safe_manga = re.sub(r'[<>:"/\\|?*]', '_', task.manga_title)
            ch_dir_name = format_chapter_dir(task.chapter_num, task.is_raw)
            ch_dir = os.path.join(task.save_dir, safe_manga, ch_dir_name)
            os.makedirs(ch_dir, exist_ok=True)

            success = 0
            start_time = time.time()
            ch_bytes = 0
            last_emit = 0.0
            last_progress = 0

            def _maybe_emit(force=False):
                nonlocal last_emit, last_progress
                now = time.time()
                if (
                    force
                    or success - last_progress >= 4
                    or now - last_emit >= 0.2
                    or success >= task.total
                ):
                    last_emit = now
                    last_progress = success
                    elapsed = now - start_time
                    if elapsed > 0.2:
                        task.speed = (ch_bytes / 1024) / elapsed
                    task.progress = success
                    self.task_updated.emit(idx)

            def _dl_image(args):
                nonlocal ch_bytes
                img_idx, url = args
                if self._stop_event.is_set() or task.status == TaskStatus.CANCELLED:
                    return False
                ext = os.path.splitext(url.split("?")[0])[-1] or ".jpg"
                if len(ext) > 5 or not ext.startswith("."):
                    ext = ".jpg"
                path = os.path.join(ch_dir, f"{img_idx + 1:04d}{ext}")

                if os.path.exists(path) and os.path.getsize(path) > 0:
                    return True

                for attempt in range(max_retries):
                    if self._stop_event.is_set() or task.status == TaskStatus.CANCELLED:
                        return False
                    self._pause_events[idx].wait()
                    if task.status == TaskStatus.CANCELLED:
                        return False
                    try:
                        nbytes = task.source.download_image_to_file(url, path, timeout=8)
                        with self._bytes_lock:
                            ch_bytes += nbytes
                            self._global_bytes += nbytes
                        return True
                    except Exception:
                        if attempt < max_retries - 1:
                            time.sleep(0.05 * (attempt + 1))
                return False

            pool = self._image_pool
            if not pool:
                return

            futs = [pool.submit(_dl_image, (j, u)) for j, u in enumerate(images)]
            pending = set(futs)
            while pending:
                if self._stop_event.is_set() or task.status == TaskStatus.CANCELLED:
                    break
                done, pending = wait(pending, timeout=0.25, return_when=FIRST_COMPLETED)
                if not done:
                    _maybe_emit(False)
                    continue
                for fut in done:
                    try:
                        if fut.result():
                            success += 1
                    except Exception:
                        pass
                _maybe_emit(False)

            _maybe_emit(True)

            if task.status == TaskStatus.CANCELLED:
                return

            if success == len(images):
                task.status = TaskStatus.COMPLETED
                self.task_log.emit(f"[OK] {task.chapter_title}: {success}/{len(images)}")
            elif success > 0:
                task.status = TaskStatus.COMPLETED
                self.task_log.emit(f"[PARTIAL] {task.chapter_title}: {success}/{len(images)}")
            else:
                fallback_ok = False
                if self.fallback_sources:
                    self.task_log.emit(
                        f"[FAILOVER] {task.chapter_title}: 主源全部失败, 尝试备用源..."
                    )
                    fallback_ok = self._try_fallback(idx, task, ch_dir, images)
                if not fallback_ok:
                    task.status = TaskStatus.FAILED
                    task.error = "All images failed"
                    self.task_log.emit(f"[FAIL] {task.chapter_title}: all failed")

        except Exception as e:
            task.status = TaskStatus.FAILED
            task.error = str(e)
            self.task_log.emit(f"[ERROR] {task.chapter_title}: {e}")
        finally:
            task.speed = 0
            self.task_updated.emit(idx)
            sem.release()

    def _speed_loop(self):
        """采样全局吞吐量，写日志；线程池大小在 start 时已按配置固定。"""
        prev_bytes = 0
        while not self._stop_event.is_set():
            time.sleep(2.0)
            if self._stop_event.is_set():
                break
            with self._bytes_lock:
                current_bytes = self._global_bytes
            delta = current_bytes - prev_bytes
            prev_bytes = current_bytes
            speed_kbps = delta / 1024 / 2.0
            self._speed_history.append(speed_kbps)
            if len(self._speed_history) >= 2 and speed_kbps > 0:
                self.speed_updated.emit(speed_kbps)

    @staticmethod
    def _normalize_title(t: str) -> str:
        return re.sub(r'[^a-z0-9一-鿿]', '', t.lower())

    def _try_fallback(self, idx: int, task: ChapterTask, ch_dir: str,
                      original_images: list) -> bool:
        for alt in self.fallback_sources:
            if alt.name == task.source.name:
                continue
            if self._stop_event.is_set() or task.status == TaskStatus.CANCELLED:
                return False
            try:
                hits = alt.search(task.manga_title)
                best, best_score = None, 0
                nq = self._normalize_title(task.manga_title)
                for h in hits:
                    nc = self._normalize_title(h.get("title", ""))
                    if nq == nc:
                        score = 1.0
                    elif nq in nc or nc in nq:
                        score = 0.9
                    else:
                        score = difflib.SequenceMatcher(None, nq, nc).ratio()
                    if score > best_score:
                        best_score, best = score, h
                if not best or best_score < 0.75:
                    continue

                info = alt.get_manga_info(best["url"])
                chs = alt.get_chapters(best["url"], info.get("manga_id"))
                target_num = extract_chapter_number(task.chapter_title)
                match_ch = None
                for c in chs:
                    if extract_chapter_number(c["title"]) == target_num:
                        match_ch = c
                        break
                if not match_ch:
                    continue

                alt_images = alt.get_chapter_images(match_ch["url"])
                if not alt_images:
                    continue

                self.task_log.emit(
                    f"[FAILOVER] → 切换到 {alt.name} 下载 {task.chapter_title}"
                )
                task.total = len(alt_images)
                fb_success = 0
                fb_lock = threading.Lock()

                def _dl_fb(args):
                    nonlocal fb_success
                    j, url = args
                    if self._stop_event.is_set() or task.status == TaskStatus.CANCELLED:
                        return False
                    ext = os.path.splitext(url.split("?")[0])[-1] or ".jpg"
                    if len(ext) > 5 or not ext.startswith("."):
                        ext = ".jpg"
                    path = os.path.join(ch_dir, f"{j + 1:04d}{ext}")
                    if os.path.exists(path) and os.path.getsize(path) > 0:
                        with fb_lock:
                            fb_success += 1
                        return True
                    try:
                        nbytes = alt.download_image_to_file(url, path, timeout=8)
                        with fb_lock:
                            fb_success += 1
                        with self._bytes_lock:
                            self._global_bytes += nbytes
                        return True
                    except Exception:
                        return False

                workers = min(self._current_workers, max(8, len(alt_images)))
                with ThreadPoolExecutor(max_workers=workers) as pool:
                    futs = [pool.submit(_dl_fb, (j, u)) for j, u in enumerate(alt_images)]
                    for fut in as_completed(futs):
                        try:
                            fut.result()
                        except Exception:
                            pass
                        task.progress = fb_success
                        self.task_updated.emit(idx)

                if fb_success > 0:
                    task.status = TaskStatus.COMPLETED
                    self.task_log.emit(
                        f"[FAILOVER OK] {task.chapter_title}: "
                        f"{fb_success}/{len(alt_images)} via {alt.name}"
                    )
                    return True
            except Exception:
                continue
        return False
