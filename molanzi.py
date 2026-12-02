#!/usr/bin/env python3
"""Starts the lightweight local Molanzi device workbench, with no third-party dependencies."""
from __future__ import annotations

import argparse
import json
import mimetypes
import signal
from pathlib import Path
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import webbrowser

from molanzi_device import DeviceWorker
from molanzi_settings import LocalSettings

WEB_ROOT = Path(__file__).resolve().parent / "web"
MAX_BODY = 8192
STATIC_FILES = {"/": "index.html", "/index.html": "index.html", "/app.js": "app.js",
                "/style.css": "style.css", "/keycodes.js": "keycodes.js",
                "/favicon.svg": "favicon.svg"}


class MolanziServer(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, address, worker, web_root=WEB_ROOT):
        self.worker = worker
        self.web_root = Path(web_root)
        super().__init__(address, MolanziHandler)


class MolanziHandler(BaseHTTPRequestHandler):
    server_version = "Molanzi/1.0"

    def log_message(self, _format, *_args):
        pass

    def _send(self, status, data, content_type="application/json; charset=utf-8"):
        if isinstance(data, dict):
            data = json.dumps(data, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("Content-Security-Policy", "default-src 'self'; script-src 'self'; "
                         "style-src 'self'; img-src 'self' data:; connect-src 'self'; "
                         "object-src 'none'; base-uri 'none'; frame-ancestors 'none'; form-action 'none'")
        self.end_headers()
        self.wfile.write(data)

    def _valid_host(self):
        port = self.server.server_port
        return (len(self.headers.get_all("Host", [])) == 1
                and self.headers.get("Host") in (f"127.0.0.1:{port}", f"localhost:{port}"))

    def do_GET(self):
        if not self._valid_host():
            self._send(403, {"error": "Access is only allowed from the local address."})
            return
        path = self.path.split("?", 1)[0]
        if path == "/api/state":
            status, result = self.server.worker.call("state")
            self._send(status, result)
        elif path in STATIC_FILES:
            file = self.server.web_root / STATIC_FILES[path]
            if not file.is_file():
                self._send(404, {"error": "File not found."})
                return
            mime = mimetypes.guess_type(file.name)[0] or "application/octet-stream"
            self._send(200, file.read_bytes(), mime + "; charset=utf-8")
        else:
            self._send(404, {"error": "Path not found."})

    def do_POST(self):
        if (not self._valid_host()
                or len(self.headers.get_all("Origin", [])) != 1
                or self.headers.get("Origin") != f"http://{self.headers.get('Host')}"
                or self.headers.get("Sec-Fetch-Site") == "cross-site"):
            self._send(403, {"error": "Cross-site request rejected; use the local configuration page."})
            return
        if self.headers.get_content_type() != "application/json":
            self._send(415, {"error": "Requests must use application/json."})
            return
        if self.headers.get("Transfer-Encoding") or len(self.headers.get_all("Content-Length", [])) != 1:
            self._send(400, {"error": "Invalid request length."})
            return
        try:
            length = int(self.headers.get("Content-Length", "-1"))
        except ValueError:
            length = -1
        if not 0 <= length <= MAX_BODY:
            self._send(413, {"error": "Request body is too large or its length is invalid."})
            return
        try:
            payload = json.loads(self.rfile.read(length))
        except (ValueError, UnicodeDecodeError):
            self._send(400, {"error": "Invalid JSON request."})
            return
        actions = {"/api/connect": "connect", "/api/disconnect": "disconnect",
                   "/api/refresh": "refresh", "/api/apply": "apply",
                   "/api/fn": "configure_fn", "/api/fn/permissions": "fn_permissions"}
        action = actions.get(self.path)
        if not action:
            self._send(404, {"error": "Path not found."})
            return
        if action not in ("apply", "configure_fn") and payload != {}:
            self._send(400, {"error": "This operation only accepts an empty JSON object."})
            return
        status, result = self.server.worker.call(action, payload)
        self._send(status, result)

    def do_OPTIONS(self):
        self._send(403, {"error": "Cross-site access is not allowed."})


def main():
    parser = argparse.ArgumentParser(description="Molanzi · lightweight local device workbench")
    parser.add_argument("mode", nargs="?", choices=("daemon",), help="manage the background service manually")
    parser.add_argument("action", nargs="?", choices=("start", "stop", "status"))
    parser.add_argument("--port", type=int, default=8765, help="local HTTP port (default 8765)")
    parser.add_argument("--no-browser", action="store_true", help="do not open the browser automatically")
    parser.add_argument("--demo", action="store_true", help="use a standalone demo device without accessing hardware")
    parser.add_argument("--daemon-token", help=argparse.SUPPRESS)
    parser.add_argument("--daemon-ready-fd", type=int, help=argparse.SUPPRESS)
    args = parser.parse_args()
    if not 1 <= args.port <= 65535:
        parser.error("port must be between 1 and 65535")
    if args.mode == "daemon":
        if not args.action:
            parser.error("daemon requires start, stop or status")
        from molanzi_daemon import run_daemon
        raise SystemExit(run_daemon(args.action, port=args.port, demo=args.demo))
    settings = LocalSettings(persistent=not args.demo)
    worker = DeviceWorker(demo=args.demo, fn_enabled=settings.fn_enabled,
                          save_fn=settings.save_fn, settings_error=settings.error,
                          auto_connect=True)
    try:
        server = MolanziServer(("127.0.0.1", args.port), worker)
    except OSError as exc:
        worker.close()
        parser.exit(1, f"Cannot start the local service: {exc}\n")
    url = f"http://127.0.0.1:{server.server_port}"
    print(f"Molanzi started: {url}" + (" (demo mode, no hardware access)" if args.demo else ""), flush=True)
    print("Press Ctrl-C to stop.", flush=True)
    if args.daemon_ready_fd is not None:
        from molanzi_daemon import notify_ready
        notify_ready(args.daemon_ready_fd)
    if not args.no_browser:
        webbrowser.open(url)
    def terminate(_signum, _frame):
        raise KeyboardInterrupt

    original_term = signal.signal(signal.SIGTERM, terminate)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
        worker.close()
        signal.signal(signal.SIGTERM, original_term)


if __name__ == "__main__":
    main()
