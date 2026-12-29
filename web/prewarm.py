"""
启动时 TLS/TCP 连接预热

各漫画源均在 Cloudflare 之后，DNS+TCP 握手耗时约 1.2~1.4s，若不预热，
首次并行抓取多源列表时每个源都要各自承担一次握手开销。启动时提前用
各源自己的 requests.Session 打一个轻量请求，把连接建好放进连接池；
之后再周期性地保活，避免连接被服务端/中间设备闲置断开。
"""

import threading
import time
from concurrent.futures import ThreadPoolExecutor

PREWARM_TIMEOUT = (3, 5)  # (连接超时, 读超时)，源多且个别源（XToon）经常超时，超时要短
PREWARM_INTERVAL = 75  # 保活间隔（秒），60~90s 区间取中间值
MAX_WORKERS = 8


def _ping_source(source) -> bool:
    """对单个源发一次轻量请求，让连接进入其 session 的连接池"""
    if not getattr(source, "base_url", ""):
        return False
    try:
        resp = source.session.head(source.base_url, timeout=PREWARM_TIMEOUT, allow_redirects=True)
        resp.close()
        return True
    except Exception:
        # HEAD 不被支持时退化为 GET（部分站点对 HEAD 返回 405）
        try:
            resp = source.session.get(source.base_url, timeout=PREWARM_TIMEOUT, stream=True)
            resp.close()
            return True
        except Exception:
            return False


def _ping_all(sources) -> int:
    """并发预热全部源，返回成功数"""
    ok = 0
    with ThreadPoolExecutor(max_workers=MAX_WORKERS) as pool:
        futures = [pool.submit(_ping_source, src) for src in sources]
        for fut in futures:
            try:
                if fut.result():
                    ok += 1
            except Exception:
                pass
    return ok


def _keepalive_loop(sources):
    """后台循环，周期性重新 ping 各源，防止连接池空闲断开"""
    while True:
        time.sleep(PREWARM_INTERVAL)
        try:
            _ping_all(sources)
        except Exception:
            pass


def start_prewarm(state):
    """启动后台预热线程，不阻塞服务启动"""

    def _run():
        t0 = time.time()
        ok = _ping_all(state.sources)
        total = len(state.sources)
        print(f"[PREWARM] {ok}/{total} connections ready in {time.time() - t0:.2f}s")

        threading.Thread(target=_keepalive_loop, args=(state.sources,), daemon=True, name="prewarm-keepalive").start()

    threading.Thread(target=_run, daemon=True, name="prewarm-init").start()
