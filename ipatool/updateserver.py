"""ProtoX 脚本更新服务（局域网 HTTP）。

给 iOS 上的 ProtoX 壳提供两个接口：
  GET /version  -> JSON: {"version": "<sha256前12位>", "name": "...", "size": N}
  GET /script   -> 脚本原文（UTF-8）

版本号直接取脚本内容的 sha256 前 12 位：文件内容不变版本号就不变，
改一行就是新版本，不需要手动维护版本号。

只监听 0.0.0.0:<port>，让同一局域网的手机能访问；服务线程可随时停止。
"""
from __future__ import annotations

import hashlib
import json
import os
import socket
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Callable


class UpdateServer:
    def __init__(self, script_path: str, port: int = 8765,
                 log: Callable[[str], None] | None = None) -> None:
        self.script_path = script_path
        self.port = port
        self.log = log or (lambda _m: None)
        self._httpd: ThreadingHTTPServer | None = None
        self._thread: threading.Thread | None = None
        self._lock = threading.Lock()

    @staticmethod
    def local_ips() -> list[str]:
        """列出本机局域网 IPv4，方便直接显示给用户输入到手机端。"""
        ips: list[str] = []
        try:
            host = socket.gethostname()
            for info in socket.getaddrinfo(host, None, socket.AF_INET):
                ip = info[4][0]
                if ip not in ips and not ip.startswith("127."):
                    ips.append(ip)
        except OSError:
            pass
        # UDP connect 不会真发包，只是让系统选出通往外网的默认网卡 IP
        try:
            s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            s.connect(("8.8.8.8", 80))
            ip = s.getsockname()[0]
            s.close()
            if ip not in ips and not ip.startswith("127."):
                ips.insert(0, ip)
        except OSError:
            pass
        return ips or ["127.0.0.1"]

    def _payload(self) -> tuple[bytes, str]:
        with open(self.script_path, "rb") as fh:
            data = fh.read()
        return data, hashlib.sha256(data).hexdigest()[:12]

    def version_info(self) -> dict:
        data, digest = self._payload()
        return {
            "version": digest,
            "name": os.path.basename(self.script_path),
            "size": len(data),
        }

    def start(self) -> None:
        with self._lock:
            if self._httpd is not None:
                raise RuntimeError("更新服务已经在运行")

            path = self.script_path
            log = self.log

            class Handler(BaseHTTPRequestHandler):
                protocol_version = "HTTP/1.1"

                def _send(self, code: int, body: bytes, ctype: str) -> None:
                    self.send_response(code)
                    self.send_header("Content-Type", ctype)
                    self.send_header("Content-Length", str(len(body)))
                    self.send_header("Cache-Control", "no-store")
                    self.end_headers()
                    self.wfile.write(body)

                def do_GET(self) -> None:  # noqa: N802
                    route = self.path.split("?", 1)[0]
                    if route == "/version":
                        try:
                            info = self.server.app.version_info()  # type: ignore[attr-defined]
                            body = json.dumps(info, ensure_ascii=False).encode("utf-8")
                            log(f"[更新服务] /version -> {info['version']}")
                        except OSError as e:
                            self._send(500, str(e).encode("utf-8"), "text/plain; charset=utf-8")
                            return
                        self._send(200, body, "application/json; charset=utf-8")
                    elif route == "/script":
                        try:
                            data, digest = self.server.app._payload()  # type: ignore[attr-defined]
                            log(f"[更新服务] /script -> {len(data)} bytes ({digest})")
                        except OSError as e:
                            self._send(500, str(e).encode("utf-8"), "text/plain; charset=utf-8")
                            return
                        self._send(200, data, "text/plain; charset=utf-8")
                    elif route == "/":
                        self._send(200, b"ProtoX update server", "text/plain; charset=utf-8")
                    else:
                        self._send(404, b"not found", "text/plain; charset=utf-8")

                def log_message(self, fmt: str, *args) -> None:
                    log("[更新服务] " + (fmt % args))

            httpd = ThreadingHTTPServer(("0.0.0.0", self.port), Handler)
            httpd.daemon_threads = True
            httpd.app = self  # type: ignore[attr-defined]
            self._httpd = httpd
            self._thread = threading.Thread(target=httpd.serve_forever,
                                            name="protox-update-server", daemon=True)
            self._thread.start()
            log(f"[更新服务] 已启动 :{self.port}  文件={path}")

    def stop(self) -> None:
        with self._lock:
            httpd = self._httpd
            self._httpd = None
            self._thread = None
        if httpd:
            httpd.shutdown()
            httpd.server_close()
            self.log(f"[更新服务] 已停止 :{self.port}")

    @property
    def running(self) -> bool:
        return self._httpd is not None
