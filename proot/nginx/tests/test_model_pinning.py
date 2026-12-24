import argparse
import copy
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
    connections_seen = set()
    model_lookups = []

    def log_message(self, *args):
        pass

    def _record_conn(self):
        self.connections_seen.add(self.client_address)

    def do_GET(self):
        self._record_conn()
        if self.path.startswith("/OpenAI/models/"):
            deployment = self.path.removeprefix("/OpenAI/models/")
            self.model_lookups.append((deployment, self.headers.get("Content-Length")))
            if deployment in ("dvue-aoai-005-gpt-6.2-sol", "pdue-aoai-006-gpt-6.2-sol"):
                return self.reply({"id": "GPT-6.2-Sol"})
            status = 503 if deployment.endswith("-gpt-6.99-astra") else 404
            return self.reply({"error": "model lookup failed"}, status=status)
        self.reply({
            "path": self.path,
            "content_length": self.headers.get("Content-Length"),
            "host": self.headers.get("Host"),
            "api_key": self.headers.get("Ocp-Apim-Subscription-Key"),
        })

    def do_POST(self):
        self._record_conn()
        if self.headers.get("Transfer-Encoding", "").lower() == "chunked":
            chunks = []
            while True:
                size = int(self.rfile.readline().strip(), 16)
                if size == 0:
                    self.rfile.readline()
                    break
                chunks.append(self.rfile.read(size))
                self.rfile.readline()
            body = b"".join(chunks)
        else:
            body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        if self.path == "/OpenAI/files":
            self.reply({"body_hex": body.hex(), "path": self.path})
            return
        payload = json.loads(body)
        if payload.get("stream"):
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(b"event: response.created\ndata: {}\n\n")
            self.wfile.flush()
            time.sleep(0.3)
            self.wfile.write(b"event: response.completed\ndata: {}\n\n")
            self.wfile.flush()
            self.close_connection = True
        else:
            self.reply({"payload": payload, "path": self.path})

    def reply(self, payload, *, status=200):
        body = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


class ModelPinning(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        Upstream.connections_seen = set()
        Upstream.model_lookups = []
        cls.temp = tempfile.TemporaryDirectory(prefix="nginx-model-pinning-")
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
                text = text.replace(
                    "http {", "http {\n    access_log logs/access.log;\n    client_body_buffer_size 1k;", 1
                )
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

    def request(self, path, payload=None, *, raw=None, headers=None, chunked=False):
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=5)
        body = raw if raw is not None else json.dumps(payload).encode()
        if chunked:
            body = iter([body[:13], body[13:]])
        conn.request(
            "POST", path, body=body,
            headers={"Content-Type": "application/json", **(headers or {})},
            encode_chunked=chunked,
        )
        response = conn.getresponse()
        data = response.read()
        conn.close()
        return response.status, data

    def test_dvue_pins_only_top_level_model_and_preserves_input(self):
        payload = {
            "model": "gpt-6.1-sol",
            "input": [{"model": "gpt-6.1-sol", "text": "unchanged \u4e2d\u6587"}],
            "tools": [{"type": "function", "name": "tool", "parameters": {}}],
            "previous_response_id": "resp_previous",
        }
        expected = copy.deepcopy(payload)
        expected["model"] = "dvue-aoai-006-gpt-6.1-sol"
        status, data = self.request("/OpenAI-dvue/responses?test=value", payload)
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(data), {"payload": expected, "path": "/OpenAI/responses?test=value"})

    def test_each_model_routes_to_both_instance_groups(self):
        cases = [
            ("gpt-6-astra", "dvue-aoai-006-gpt-6-astra", "pdue-aoai-009-gpt-6-astra"),
            ("gpt-6.1-sol", "dvue-aoai-006-gpt-6.1-sol", "pdue-aoai-009-gpt-6.1-sol"),
            ("gpt-6-sol", "dvue-aoai-006-gpt-6-sol", "pdue-aoai-009-gpt-6-sol"),
            ("gpt-6-luna", "dvue-aoai-006-gpt-6-luna", "pdue-aoai-009-gpt-6-luna"),
            ("gpt-5.6-terra", "dvue-aoai-001-gpt-5.6-terra", "dvue-aoai-001-gpt-5.6-terra"),
            ("gpt-5.6-luna", "dvue-aoai-001-gpt-5.6-luna", "dvue-aoai-001-gpt-5.6-luna"),
        ]
        for alias, dvue, pdue in cases:
            for endpoint in ("responses", "chat/completions"):
                for route, expected in [("OpenAI-dvue", dvue), ("OpenAI-pdue", pdue)]:
                    with self.subTest(alias=alias, route=route, endpoint=endpoint):
                        status, data = self.request(f"/{route}/{endpoint}", {"model": alias})
                        self.assertEqual(status, 200)
                        self.assertEqual(json.loads(data)["payload"]["model"], expected)
                        self.assertEqual(json.loads(data)["path"], f"/OpenAI/{endpoint}")

    def test_new_alias_is_discovered_and_cached_by_region(self):
        for region, candidates in [
            ("dvue", ["dvue-aoai-006-gpt-6.2-sol", "dvue-aoai-005-gpt-6.2-sol"]),
            ("pdue", ["pdue-aoai-009-gpt-6.2-sol", "pdue-aoai-006-gpt-6.2-sol"]),
        ]:
            with self.subTest(region=region):
                Upstream.model_lookups.clear()
                path = f"/OpenAI-{region}/responses"
                payload = {"model": "GPT-6.2-Sol", "input": "x" * 8192}
                for endpoint in (f"{path}?test=value", f"{path}/compact"):
                    status, data = self.request(endpoint, payload, chunked=True)
                    self.assertEqual(status, 200)
                    self.assertEqual(json.loads(data), {
                        "payload": {**payload, "model": candidates[-1]},
                        "path": endpoint.replace(f"-{region}", "", 1),
                    })
                self.assertEqual(Upstream.model_lookups, [(candidate, None) for candidate in candidates])

    def test_unresolved_regional_alias_gets_local_error(self):
        for model, expected in [("gpt-6.99-sol", 400), ("gpt-6.99-astra", 502)]:
            with self.subTest(model=model):
                status, data = self.request("/OpenAI-dvue/responses", {"model": model})
                self.assertEqual(status, expected)
                self.assertIn("error", json.loads(data))

    def test_pinned_unknown_and_unpinned_models_pass_through(self):
        for route, endpoint, model in [
            ("OpenAI-dvue", "responses", "pdue-aoai-009-gpt-6.1-sol"),
            ("OpenAI-pdue", "responses", "custom-model"),
            ("OpenAI", "responses", "gpt-6-astra"),
            ("OpenAI", "responses", "gpt-6.1-sol"),
            ("OpenAI", "chat/completions", "gpt-6-luna"),
            ("OpenAI", "responses", "gpt-5.6-terra"),
            ("OpenAI", "responses", "gpt-5.6-luna"),
        ]:
            with self.subTest(route=route, endpoint=endpoint, model=model):
                payload = {"model": model, "input": "preserve"}
                status, data = self.request(f"/{route}/{endpoint}", payload)
                self.assertEqual(status, 200)
                self.assertEqual(json.loads(data)["payload"], payload)

    def test_compaction_and_chunked_bodies_are_rewritten(self):
        status, data = self.request(
            "/OpenAI-pdue/responses/compact", {"model": "gpt-6.1-sol", "input": "x" * 8192}, chunked=True
        )
        self.assertEqual(status, 200)
        result = json.loads(data)
        self.assertEqual(result["payload"]["model"], "pdue-aoai-009-gpt-6.1-sol")
        self.assertEqual(result["payload"]["input"], "x" * 8192)
        self.assertEqual(result["path"], "/OpenAI/responses/compact")

    def test_invalid_json_and_compressed_bodies_are_rejected(self):
        for body, headers, expected in [
            (b"{broken", {}, 400),
            (b"[]", {}, 400),
            (b'{"input":"missing model"}', {}, 400),
            (b"compressed", {"Content-Encoding": "zstd"}, 415),
        ]:
            with self.subTest(body=body, headers=headers):
                status, data = self.request("/OpenAI-dvue/responses", raw=body, headers=headers)
                self.assertEqual(status, expected)
                self.assertIn("error", json.loads(data))

    def test_model_list_passes_through_without_content_length(self):
        for route in ("OpenAI", "OpenAI-dvue", "OpenAI-pdue"):
            with self.subTest(route=route):
                conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=5)
                conn.request("GET", f"/{route}/models")
                response = conn.getresponse()
                self.assertEqual(response.status, 200)
                body = json.loads(response.read())
                self.assertEqual(body["path"], "/OpenAI/models")
                self.assertIsNone(body["content_length"])
                self.assertEqual(body["host"], "llm-api.amd.com")
                self.assertEqual(body["api_key"], "test-key")
                conn.close()

    def test_non_responses_bodies_pass_through_without_utf8_conversion(self):
        raw = b"\xff\xfe\x00compressed-or-binary"
        for route in ("OpenAI", "OpenAI-dvue", "OpenAI-pdue"):
            with self.subTest(route=route):
                status, data = self.request(
                    f"/{route}/files", raw=raw,
                    headers={"Content-Type": "application/octet-stream", "Content-Encoding": "gzip"},
                )
                self.assertEqual(status, 200)
                self.assertEqual(json.loads(data), {"body_hex": raw.hex(), "path": "/OpenAI/files"})

    def test_upstream_keepalive_reuses_connections(self):
        Upstream.connections_seen.clear()
        for _ in range(5):
            conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=5)
            conn.request("GET", "/OpenAI/models")
            response = conn.getresponse()
            self.assertEqual(response.status, 200)
            response.read()
            conn.close()
        self.assertEqual(len(Upstream.connections_seen), 1)

    def test_sse_arrives_before_upstream_finishes(self):
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=5)
        started = time.monotonic()
        conn.request("POST", "/OpenAI-dvue/responses", json.dumps({"model": "gpt-6.1-sol", "stream": True}))
        response = conn.getresponse()
        self.assertEqual(response.status, 200)
        self.assertEqual(response.readline(), b"event: response.created\n")
        self.assertLess(time.monotonic() - started, 0.25)
        self.assertIn(b"event: response.completed", response.read())
        conn.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--nginx", type=pathlib.Path, default=NGINX)
    args, remaining = parser.parse_known_args()
    NGINX = args.nginx.resolve()
    unittest.main(argv=[__file__, *remaining])
