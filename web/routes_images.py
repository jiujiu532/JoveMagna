from flask import Response, jsonify, request

from .image_cache import download_cover_to_cache, start_batch_prefetch

# 浏览器侧缓存（与内存 TTL 同量级）
_IMG_CC = "public, max-age=7200, stale-while-revalidate=86400, immutable"


def register(app, state):
    @app.route("/api/img-prefetch", methods=["POST"])
    def api_img_prefetch():
        data = request.json or {}
        urls = data.get("urls", [])
        if not urls:
            return jsonify({"status": "empty"})
        priority = int(data.get("priority_first", 16) or 16)
        source = (data.get("source") or "").strip()
        status, count = start_batch_prefetch(
            state, urls, priority_first=priority, preferred_source=source
        )
        if status == "all_cached":
            return jsonify({"status": status})
        return jsonify({"status": status, "count": count})

    @app.route("/api/img-proxy")
    def api_img_proxy():
        url = request.args.get("url", "")
        if not url:
            return Response("Missing url", status=400)
        preferred = (request.args.get("source") or "").strip()

        now = __import__("time").time()
        with state.img_cache_lock:
            if url in state.img_cache:
                data, ct, ts = state.img_cache[url]
                if now - ts < state.img_cache_ttl:
                    return Response(
                        data,
                        mimetype=ct or "image/jpeg",
                        headers={"Cache-Control": _IMG_CC},
                    )

        # 若后台预取已在下同一张，短等它完成，避免重复出站
        with state.img_downloading_lock:
            evt = state.img_downloading.get(url)
        if evt:
            evt.wait(timeout=4)
            with state.img_cache_lock:
                if url in state.img_cache:
                    data, ct, _ = state.img_cache[url]
                    return Response(data, mimetype=ct, headers={"Cache-Control": _IMG_CC})

        # 首屏图用更短超时，失败立刻 502 让前端重试
        if download_cover_to_cache(state, url, timeout=(1.2, 5), preferred_source=preferred):
            with state.img_cache_lock:
                data, ct, _ = state.img_cache[url]
            return Response(data, mimetype=ct, headers={"Cache-Control": _IMG_CC})
        return Response("Failed to fetch image", status=502)
