"""图片翻译 API：配置、单图/批量翻译、缓存与测连。"""

from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor, as_completed

from flask import jsonify, request

from . import translate_service as ts


def register(app, state):
    @app.route("/api/translate/config", methods=["GET"])
    def api_translate_config_get():
        return jsonify(ts.public_config(state))

    @app.route("/api/translate/config", methods=["POST"])
    def api_translate_config_post():
        data = request.json or {}
        cfg = state.config

        if "enabled" in data:
            cfg["translate_enabled"] = bool(data.get("enabled"))
        if "api_base" in data:
            cfg["translate_api_base"] = str(data.get("api_base") or "").strip()
        if "model" in data:
            cfg["translate_model"] = str(data.get("model") or "").strip()
        if "target_lang" in data:
            cfg["translate_target_lang"] = str(data.get("target_lang") or "zh-Hans").strip() or "zh-Hans"
        if "mode" in data:
            mode = str(data.get("mode") or "overlay").strip()
            cfg["translate_mode"] = mode if mode in ("overlay", "text") else "overlay"
        if "extra_body" in data:
            cfg["translate_extra_body"] = str(data.get("extra_body") or "")
        if "concurrency" in data:
            try:
                cfg["translate_concurrency"] = max(1, min(4, int(data.get("concurrency"))))
            except (TypeError, ValueError):
                pass
        if "max_retries" in data:
            try:
                cfg["translate_max_retries"] = max(0, min(5, int(data.get("max_retries"))))
            except (TypeError, ValueError):
                pass
        if "timeout_sec" in data:
            try:
                cfg["translate_timeout_sec"] = max(10, min(180, int(data.get("timeout_sec"))))
            except (TypeError, ValueError):
                pass
        if "cache_max" in data:
            try:
                cfg["translate_cache_max"] = max(10, min(5000, int(data.get("cache_max"))))
            except (TypeError, ValueError):
                pass
        if "api_key" in data:
            key_val = data.get("api_key")
            if key_val is None:
                pass
            else:
                s = str(key_val)
                if s == "":
                    pass  # 不修改
                elif s == "__CLEAR__":
                    cfg["translate_api_key"] = ""
                else:
                    cfg["translate_api_key"] = s

        cfg.save()
        return jsonify(ts.public_config(state))

    @app.route("/api/translate/image", methods=["POST"])
    def api_translate_image():
        data = request.json or {}
        url = (data.get("url") or "").strip()
        if not url:
            return jsonify({"ok": False, "error": "缺少 url"}), 400
        source = (data.get("source") or "").strip()
        target_lang = (data.get("target_lang") or "").strip()
        force = bool(data.get("force"))
        try:
            result = ts.translate_image(state, url, source=source, target_lang=target_lang, force=force)
            return jsonify(result)
        except ts.TranslateError as e:
            return jsonify({"ok": False, "error": e.message}), e.status
        except Exception as e:
            return jsonify({"ok": False, "error": f"翻译异常: {e.__class__.__name__}"}), 500

    @app.route("/api/translate/batch", methods=["POST"])
    def api_translate_batch():
        data = request.json or {}
        items = data.get("items") or []
        if not isinstance(items, list) or not items:
            return jsonify({"ok": False, "error": "items 不能为空"}), 400
        # 整章翻译可能几十页；真正并发由 translate_service 信号量限制
        if len(items) > 80:
            return jsonify({"ok": False, "error": "items 最多 80 项"}), 400
        target_lang = (data.get("target_lang") or "").strip()
        force = bool(data.get("force"))

        def _one(item):
            if not isinstance(item, dict):
                return {"ok": False, "error": "item 无效", "url": ""}
            url = (item.get("url") or "").strip()
            source = (item.get("source") or "").strip()
            try:
                r = ts.translate_image(state, url, source=source, target_lang=target_lang, force=force)
                r["url"] = url
                return r
            except ts.TranslateError as e:
                return {"ok": False, "error": e.message, "url": url}
            except Exception as e:
                return {"ok": False, "error": f"{e.__class__.__name__}", "url": url}

        # 并发受 translate_service 内 semaphore 限制
        results = [None] * len(items)
        workers = min(4, len(items))
        with ThreadPoolExecutor(max_workers=workers) as pool:
            futs = {pool.submit(_one, it): idx for idx, it in enumerate(items)}
            for fut in as_completed(futs):
                idx = futs[fut]
                try:
                    results[idx] = fut.result()
                except Exception as e:
                    results[idx] = {"ok": False, "error": str(e.__class__.__name__), "url": ""}

        return jsonify({"ok": True, "results": results})

    @app.route("/api/translate/cache/clear", methods=["POST"])
    def api_translate_cache_clear():
        data = request.json or {}
        n = ts.clear_cache(all_entries=bool(data.get("all", True)))
        return jsonify({"ok": True, "cleared": n, "message": f"已清空 {n} 条翻译缓存"})

    @app.route("/api/translate/test", methods=["POST"])
    def api_translate_test():
        try:
            result = ts.test_connection(state)
            return jsonify(result)
        except ts.TranslateError as e:
            return jsonify({"ok": False, "error": e.message}), e.status
        except Exception as e:
            return jsonify({"ok": False, "error": f"{e.__class__.__name__}"}), 500
