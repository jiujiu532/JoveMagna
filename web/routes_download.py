from flask import Response, jsonify, request, stream_with_context

from download_manager import TaskStatus, extract_chapter_number

from .utils import chapter_range, get_source_by_name_or_url, safe_filename
from .zip_stream import stream_zip


def register(app, state):
    @app.route("/api/download", methods=["POST"])
    def api_download():
        data = request.json or {}
        chapters = data.get("chapters", [])
        manga_title = data.get("title", "Unknown")
        src_name = data.get("source", "")
        source = get_source_by_name_or_url(state.sources, src_name)

        state.dl_manager.clear()
        try:
            state.dl_manager.chapter_concurrency = max(8, min(int(state.config["chapter_concurrency"]), 120))
        except (TypeError, ValueError):
            state.dl_manager.chapter_concurrency = 80
        try:
            state.dl_manager.image_concurrency = max(32, min(int(state.config["image_concurrency"]), 800))
        except (TypeError, ValueError):
            state.dl_manager.image_concurrency = 500
        state.dl_manager.set_fallback_sources(state.sources)
        state.dl_manager.add_tasks(chapters, manga_title, source, state.config["download_dir"])

        state.clear_logs()
        state.add_log(f"[START] {manga_title} - {len(chapters)} chapters")
        state.dl_manager.start()

        from_ch, to_ch = chapter_range(chapters, extract_chapter_number)
        state.favorites.add_download_log({
            "manga_title": manga_title,
            "source": src_name,
            "from_chapter": from_ch,
            "to_chapter": to_ch,
            "count": len(chapters),
            "type": "manual",
        })
        return jsonify({"ok": True, "count": len(chapters)})

    @app.route("/api/download/status")
    def api_download_status():
        tasks = []
        for task in state.dl_manager.tasks:
            tasks.append({
                "title": task.chapter_title,
                "status": task.status.value,
                "progress": task.progress,
                "total": task.total,
                "speed": round(task.speed, 1),
            })
        done = sum(
            1
            for task in state.dl_manager.tasks
            if task.status in (TaskStatus.COMPLETED, TaskStatus.FAILED, TaskStatus.CANCELLED)
        )
        return jsonify({"tasks": tasks, "done": done, "total": len(state.dl_manager.tasks)})

    @app.route("/api/download/pause/<int:idx>", methods=["POST"])
    def api_pause(idx):
        state.dl_manager.pause_task(idx)
        return jsonify({"ok": True})

    @app.route("/api/download/resume/<int:idx>", methods=["POST"])
    def api_resume(idx):
        state.dl_manager.resume_task(idx)
        return jsonify({"ok": True})

    @app.route("/api/download/cancel/<int:idx>", methods=["POST"])
    def api_cancel(idx):
        state.dl_manager.cancel_task(idx)
        return jsonify({"ok": True})

    @app.route("/api/download/cancel_all", methods=["POST"])
    def api_cancel_all():
        state.dl_manager.stop_all()
        return jsonify({"ok": True})

    @app.route("/api/download/zip", methods=["POST"])
    def api_download_zip():
        data = request.json or {}
        chapters = data.get("chapters", [])
        manga_title = data.get("title", "Unknown")
        src_name = data.get("source", "")
        manga_url = data.get("manga_url", "")
        if not chapters:
            return jsonify({"error": "no chapters"}), 400

        chapter_groups = [{"title": manga_title, "source": src_name, "chapters": chapters}]
        generate = stream_zip(
            chapter_groups,
            source_resolver=lambda group: get_source_by_name_or_url(state.sources, group.get("source", "")),
            archive_name_resolver=lambda group: group.get("title", "Unknown"),
        )

        from_ch, to_ch = chapter_range(chapters, extract_chapter_number)
        state.favorites.add_download_log({
            "manga_title": manga_title,
            "source": src_name,
            "from_chapter": from_ch,
            "to_chapter": to_ch,
            "count": len(chapters),
            "type": "manual",
        })
        if manga_url:
            for chapter in chapters:
                ch_title = chapter.get("title", "")
                ch_num = extract_chapter_number(ch_title)
                if ch_num:
                    is_raw = "raw" in ch_title.lower()
                    state.favorites.update_download_history(manga_url, ch_num, is_raw=is_raw)

        safe_name = safe_filename(manga_title, ".zip")
        quoted = __import__("urllib.parse", fromlist=["quote"]).quote(safe_name)
        return Response(
            stream_with_context(generate()),
            mimetype="application/zip",
            headers={
                "Content-Disposition": f"attachment; filename*=UTF-8''{quoted}",
                "X-Accel-Buffering": "no",
                "Cache-Control": "no-cache",
            },
        )

    @app.route("/api/download/logs")
    def api_logs():
        with state.log_lock:
            return jsonify(state.log_buffer[:])

    @app.route("/api/download/history")
    def api_download_history():
        return jsonify(state.favorites.get_download_log())

    @app.route("/api/download/history/clear", methods=["POST"])
    def api_download_history_clear():
        state.favorites.clear_download_log()
        return jsonify({"ok": True})

    @app.route("/api/download/analytics")
    def api_download_analytics():
        """下载统计：KPI + 14 日曲线 + 类型饼图 + 来源占比 + 近期会话。"""
        from collections import Counter, defaultdict
        from datetime import datetime, timedelta

        from .utils import build_stats

        log = state.favorites.get_download_log() or []
        disk = build_stats(state.config["download_dir"], len(state.favorites.get_all()))

        # 任务快照
        tasks = state.dl_manager.tasks
        status_counter = Counter(t.status.value for t in tasks)
        live_speed = sum(getattr(t, "speed", 0) or 0 for t in tasks if t.status == TaskStatus.DOWNLOADING)

        # 14 日章节曲线
        days = 14
        today = datetime.now().date()
        day_keys = [(today - timedelta(days=i)).strftime("%Y-%m-%d") for i in range(days - 1, -1, -1)]
        day_chapters = {k: 0 for k in day_keys}
        day_sessions = {k: 0 for k in day_keys}
        type_counter = Counter()
        source_counter = Counter()
        total_chapters = 0

        for entry in log:
            t = entry.get("time") or ""
            day = t[:10] if len(t) >= 10 else ""
            count = int(entry.get("count") or 0)
            total_chapters += count
            typ = entry.get("type") or "manual"
            type_counter[typ] += count or 1
            src = entry.get("source") or "未知"
            if src:
                source_counter[src] += count or 1
            if day in day_chapters:
                day_chapters[day] += count
                day_sessions[day] += 1

        timeline = [
            {"date": d, "label": d[5:], "chapters": day_chapters[d], "sessions": day_sessions[d]}
            for d in day_keys
        ]
        type_pie = [
            {"key": "manual", "label": "手动", "value": type_counter.get("manual", 0)},
            {"key": "update", "label": "追更", "value": type_counter.get("update", 0)},
        ]
        # 其它类型合并
        other = sum(v for k, v in type_counter.items() if k not in ("manual", "update"))
        if other:
            type_pie.append({"key": "other", "label": "其它", "value": other})

        sources = [
            {"name": name, "chapters": cnt}
            for name, cnt in source_counter.most_common(8)
        ]
        recent = log[:12]

        return jsonify(
            {
                "kpi": {
                    "sessions": len(log),
                    "chapters": total_chapters,
                    "manga_on_disk": disk.get("manga_count", 0),
                    "disk_mb": disk.get("total_size_mb", 0),
                    "favorites": disk.get("favorites_count", 0),
                    "active_tasks": status_counter.get("Downloading", 0) + status_counter.get("Waiting", 0),
                    "live_speed_kbs": round(live_speed, 1),
                },
                "task_status": dict(status_counter),
                "timeline": timeline,
                "type_pie": type_pie,
                "sources": sources,
                "recent": recent,
            }
        )
