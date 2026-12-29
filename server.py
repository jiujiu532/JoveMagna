"""
漫画下载器 Web Server — Flask 兼容入口
实际实现已拆分到 web/ 目录。
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from web import app, create_app

__all__ = ["app", "create_app"]


if __name__ == "__main__":
    host = os.environ.get("MANGADL_HOST", "127.0.0.1")
    port = int(os.environ.get("MANGADL_PORT", "5000"))
    url_host = "localhost" if host in {"0.0.0.0", "::"} else host
    url = f"http://{url_host}:{port}"

    print(f"Starting server at {url}")
    if os.environ.get("MANGADL_OPEN_BROWSER") == "1":
        import webbrowser

        webbrowser.open(url)
    app.run(host=host, port=port, debug=False, threaded=True)
