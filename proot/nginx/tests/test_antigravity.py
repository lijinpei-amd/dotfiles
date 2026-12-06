import argparse
import gzip
import http.client
import http.server
import json
import pathlib
import re
import socket
import subprocess
import tempfile
import threading
import time
import unittest


ROOT = pathlib.Path(__file__).resolve().parents[1]
NGINX = ROOT / "sbin/nginx"


class Upstream(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    last_request = {}

    def log_message(self, *args):
        pass

    def _send_chunked(self, chunks, *, content_type=None, delay=0.0):
        self.send_response(200)
        if content_type is not None:
            self.send_header("Content-Type", content_type)
        self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()
        for part in chunks:
            self.wfile.write(f"{len(part):x}\r\n".encode() + part + b"\r\n")
            self.wfile.flush()
            if delay:
                time.sleep(delay)
        self.wfile.write(b"0\r\n\r\n")
        self.wfile.flush()

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        if length:
            self.rfile.read(length)
        Upstream.last_request = {
            "path": self.path,
            "host": self.headers.get("Host"),
            "api_key": self.headers.get("Ocp-Apim-Subscription-Key"),
            "accept_encoding": self.headers.get("Accept-Encoding"),
        }

        if "/models/missing-ct:" in self.path:
            # Mirrors AMD VertexGen: omitted Content-Type and successive pretty-printed JSON objects.
            self._send_chunked([
                b'{\n  "candidates": [{"text": "one"}]\n}\n',
                b'{\n  "candidates": [{"text": "two"}]\n}\n',
            ])
        elif "/models/splits:" in self.path:
            # Split across escape sequences, quotes, braces, and multi-byte UTF-8.
            frame1 = '{"text":"quote \\"and\\\\\\" brace } \u4e2d\u6587 \U0001f680"}'.encode("utf-8")
            frame2 = b'{"n":2}'
            blob = b"[" + frame1 + b",\n" + frame2 + b"]"
            chunks = [blob[i:i + 7] for i in range(0, len(blob), 7)]
            self._send_chunked(chunks, content_type="application/json; charset=utf-8")
        elif "/models/concurrent-" in self.path:
            tag = self.path.split("/models/concurrent-")[1].split(":")[0]
            self._send_chunked(
                [f'{{"tag":"{tag}","part":'.encode(), b'1}', f'{{"tag":"{tag}","part":2}}'.encode()],
                content_type="application/json",
                delay=0.05,
            )
        elif "/models/gzip:" in self.path:
            raw = gzip.compress(b'[{"text":"compressed"}]')
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Encoding", "gzip")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)
        elif "/models/plain-text:" in self.path:
            body = b"Gateway maintenance message"
            self.send_response(200)
            self.send_header("Content-Type", "text/plain")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        elif "/models/already-sse:" in self.path:
            body = b'data: {"already":true}\n\n'
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        elif "/models/truncated:" in self.path:
            self._send_chunked([b'{"ok":1}{"partial":"cut'], content_type="application/json")
        elif "/models/large:" in self.path:
            payload = ('{"text":"' + ("a" * 512 * 1024) + '"}').encode()
            chunks = [payload[i:i + 4096] for i in range(0, len(payload), 4096)]
            self._send_chunked(chunks, content_type="application/json")
        else:
            body = b'[{"a":1},{"b":2}]'
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)


class AntigravityStream(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory(prefix="nginx-antigravity-")
        cls.prefix = pathlib.Path(cls.temp.name)
        cls.upstream = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Upstream)
        cls.thread = threading.Thread(target=cls.upstream.serve_forever, daemon=True)
        cls.thread.start()
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            cls.port = sock.getsockname()[1]
        conf = cls.prefix / "conf"
        conf.mkdir()
        for source in (ROOT / "conf").iterdir():
            if source.suffix not in (".conf", ".js") and source.name != "mime.types":
                continue
            text = source.read_text()
            text = re.sub(
                r"proxy_set_header Ocp-Apim-Subscription-Key[^;]*;",
                "proxy_set_header Ocp-Apim-Subscription-Key test-key;",
                text,
            )
            text = text.replace(
                "server llm-api.amd.com:443;",
                f"server 127.0.0.1:{cls.upstream.server_port};",
            )
            text = text.replace("https://amd_llm_api", "http://amd_llm_api")
            if source.name == "nginx.conf":
                text = re.sub(r"listen\s+(?:127\.0\.0\.1:)?[0-9]+;", f"listen 127.0.0.1:{cls.port};", text)
                text = "daemon off;\nmaster_process off;\npid logs/nginx.pid;\nerror_log logs/error.log;\n" + text
            (conf / source.name).write_text(text)
        (cls.prefix / "logs").mkdir()
        cls.error = (cls.prefix / "process.log").open("w")
        cls.process = subprocess.Popen(
            [str(NGINX), "-p", str(cls.prefix) + "/", "-c", "conf/nginx.conf"],
            stdout=cls.error,
            stderr=cls.error,
        )
        for _ in range(100):
            if cls.process.poll() is not None:
                raise RuntimeError((cls.prefix / "process.log").read_text())
            try:
                with socket.create_connection(("127.0.0.1", cls.port), timeout=0.1):
                    return
            except OSError:
                time.sleep(0.05)
        raise RuntimeError("Test Nginx did not start within five seconds")

    @classmethod
    def tearDownClass(cls):
        cls.process.terminate()
        cls.process.wait(timeout=5)
        cls.error.close()
        cls.upstream.shutdown()
        cls.upstream.server_close()
        cls.temp.cleanup()

    def post(self, path, headers=None):
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=15)
        conn.request("POST", path, body=b"{}", headers={"Content-Type": "application/json", **(headers or {})})
        response = conn.getresponse()
        body = response.read()
        meta = {
            "status": response.status,
            "content_type": response.getheader("Content-Type"),
            "content_encoding": response.getheader("Content-Encoding"),
        }
        conn.close()
        return meta, body

    def parse_sse(self, body):
        frames = []
        for event in body.decode("utf-8").strip().split("\n\n"):
            self.assertTrue(event.startswith("data: "), event)
            frames.append(json.loads(event[len("data: "):]))
        return frames

    def test_rewrite_headers_and_missing_content_type(self):
        meta, body = self.post(
            "/amd-llm-api/Antigravity/v1beta/models/missing-ct:streamGenerateContent?alt=sse",
            headers={"Accept-Encoding": "gzip"},
        )
        self.assertEqual(meta["status"], 200)
        self.assertEqual(meta["content_type"], "text/event-stream")
        self.assertEqual(
            Upstream.last_request["path"],
            "/VertexGen/v1/models/missing-ct:streamGenerateContent?alt=sse",
        )
        self.assertEqual(Upstream.last_request["host"], "llm-api.amd.com")
        self.assertEqual(Upstream.last_request["api_key"], "test-key")
        self.assertIsNone(Upstream.last_request["accept_encoding"])
        self.assertEqual(
            self.parse_sse(body),
            [{"candidates": [{"text": "one"}]}, {"candidates": [{"text": "two"}]}],
        )

    def test_chunk_splits_across_escapes_and_utf8(self):
        meta, body = self.post("/amd-llm-api/Antigravity/v1/models/splits:streamGenerateContent?alt=sse")
        self.assertTrue(meta["content_type"].startswith("text/event-stream"), meta["content_type"])
        self.assertEqual(
            self.parse_sse(body),
            [{"text": 'quote "and\\" brace } \u4e2d\u6587 \U0001f680'}, {"n": 2}],
        )

    def test_concurrent_streams_do_not_cross_talk(self):
        results = {}

        def run(tag):
            _, body = self.post(
                f"/amd-llm-api/Antigravity/v1beta/models/concurrent-{tag}:streamGenerateContent?alt=sse"
            )
            results[tag] = self.parse_sse(body)

        threads = [threading.Thread(target=run, args=(tag,)) for tag in ("alpha", "beta")]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join()

        self.assertEqual(results["alpha"], [{"tag": "alpha", "part": 1}, {"tag": "alpha", "part": 2}])
        self.assertEqual(results["beta"], [{"tag": "beta", "part": 1}, {"tag": "beta", "part": 2}])

    def test_non_sse_non_json_and_gzip_responses_pass_through(self):
        meta, body = self.post("/amd-llm-api/Antigravity/v1beta/models/plain:streamGenerateContent")
        self.assertEqual(meta["content_type"], "application/json")
        self.assertEqual(body, b'[{"a":1},{"b":2}]')

        meta, body = self.post("/amd-llm-api/Antigravity/v1beta/models/plain-text:streamGenerateContent?alt=sse")
        self.assertEqual(meta["content_type"], "text/plain")
        self.assertEqual(body, b"Gateway maintenance message")

        meta, body = self.post("/amd-llm-api/Antigravity/v1beta/models/already-sse:streamGenerateContent?alt=sse")
        self.assertEqual(meta["content_type"], "text/event-stream; charset=utf-8")
        self.assertEqual(body, b'data: {"already":true}\n\n')

        meta, body = self.post("/amd-llm-api/Antigravity/v1beta/models/gzip:streamGenerateContent?alt=sse")
        self.assertEqual(meta["content_encoding"], "gzip")
        self.assertEqual(gzip.decompress(body), b'[{"text":"compressed"}]')

    def test_truncated_stream_emits_error_frame(self):
        meta, body = self.post("/amd-llm-api/Antigravity/v1beta/models/truncated:streamGenerateContent?alt=sse")
        self.assertEqual(meta["content_type"], "text/event-stream")
        self.assertEqual(
            self.parse_sse(body),
            [{"ok": 1}, {"error": {"code": 502, "message": "Incomplete Vertex stream"}}],
        )

    def test_large_multi_chunk_frame_stays_linear_time(self):
        started = time.monotonic()
        meta, body = self.post("/amd-llm-api/Antigravity/v1beta/models/large:streamGenerateContent?alt=sse")
        elapsed = time.monotonic() - started
        self.assertEqual(meta["content_type"], "text/event-stream")
        frames = self.parse_sse(body)
        self.assertEqual(len(frames), 1)
        self.assertEqual(len(frames[0]["text"]), 512 * 1024)
        self.assertLess(elapsed, 1.0)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--nginx", type=pathlib.Path, default=NGINX)
    args, remaining = parser.parse_known_args()
    NGINX = args.nginx.resolve()
    unittest.main(argv=[__file__, *remaining])
