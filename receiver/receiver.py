#!/usr/bin/env python3
"""A reference receiver for cpecontainers reports, for testing and as a
starting point: it checks each gateway's credential, reads the report
format strictly, keeps the report as it came and prints one line of JSON
for each.

    receiver.py --listen [::]:8081 --credentials creds.txt --store reports/

creds.txt holds "DEVICE CREDENTIAL" lines. A report is accepted only with
HTTP Basic authentication by a pair from it, and only when its device line
names the same device. Parsing the sections' contents is left to whatever
reads the store: the report keeps the output as the gateway produced it.

Python 3 standard library only.
"""

import argparse
import base64
import gzip
import hmac
import json
import os
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import socket

MAX_BYTES = 4 * 1024 * 1024
HEADER_KEYS = {"app", "recipe", "device", "model", "firmware", "tools", "time"}


class BadReport(ValueError):
    pass


def parse(raw: bytes) -> dict:
    """Reads a report. Raises BadReport for anything not in the format."""
    if raw[:2] == b"\x1f\x8b":
        raw = gzip.decompress(raw)
    pos = 0

    def line() -> str:
        nonlocal pos
        end = raw.find(b"\n", pos)
        if end < 0:
            raise BadReport("unterminated line")
        text = raw[pos:end].decode("utf-8")
        pos = end + 1
        return text

    if line() != "cpecontainers-report 1":
        raise BadReport("not a version 1 report")
    header, sections = {}, []
    while pos < len(raw):
        text = line()
        word, _, rest = text.partition(" ")
        if word == "section":
            parts = rest.split(" ")
            if len(parts) != 5 or not all(p.lstrip("-").isdigit() for p in parts[1:]):
                raise BadReport(f"bad section line: {text!r}")
            sid, at, ms, code, size = parts[0], *map(int, parts[1:])
            if size < 0 or pos + size + 1 > len(raw) or raw[pos + size : pos + size + 1] != b"\n":
                raise BadReport(f"section {sid} is not {size} bytes")
            sections.append({"id": sid, "time": at, "ms": ms, "exit": code, "output": raw[pos : pos + size]})
            pos += size + 1
        elif word in HEADER_KEYS:
            header[word] = rest
        # Lines a later version adds are ignored, as the format says.
    for key in ("app", "device", "time"):
        if key not in header:
            raise BadReport(f"no {key} line")
    return {"header": header, "sections": sections}


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--listen", default="[::]:8081")
    ap.add_argument("--credentials", required=True)
    ap.add_argument("--store", required=True)
    args = ap.parse_args()

    creds = {}
    with open(args.credentials) as f:
        for row in f:
            if row.strip() and not row.startswith("#"):
                dev, cred = row.split(None, 1)
                creds[dev] = cred.strip()

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def reply(self, code: int, why: str = "") -> None:
            self.send_response(code)
            if code == 401:
                # Some clients, uclient-fetch among them, send credentials
                # only when challenged.
                self.send_header("WWW-Authenticate", 'Basic realm="reports"')
            self.send_header("Content-Length", "0")
            self.end_headers()
            if why:
                print(json.dumps({"refused": code, "why": why, "peer": self.client_address[0]}), flush=True)

        def body(self):
            """The request body, whole or chunked (uclient-fetch sends a
            file chunked), or None past MAX_BYTES."""
            if self.headers.get("Transfer-Encoding", "").lower() == "chunked":
                out = b""
                while True:
                    size = int(self.rfile.readline().split(b";")[0].strip() or b"0", 16)
                    if size == 0:
                        self.rfile.readline()
                        return out or None
                    if len(out) + size > MAX_BYTES:
                        return None
                    out += self.rfile.read(size)
                    self.rfile.readline()
            length = int(self.headers.get("Content-Length", "0"))
            if not 0 < length <= MAX_BYTES:
                return None
            return self.rfile.read(length)

        def do_POST(self):
            auth = self.headers.get("Authorization", "")
            try:
                dev, _, cred = base64.b64decode(auth.removeprefix("Basic ")).decode().partition(":")
            except Exception:
                dev, cred = "", ""
            if not hmac.compare_digest(creds.get(dev, "\0"), cred):
                return self.reply(401, "credential")
            raw = self.body()
            if raw is None:
                return self.reply(413, "size")
            try:
                report = parse(raw)
            except (BadReport, OSError, UnicodeDecodeError, EOFError) as e:
                return self.reply(400, str(e))
            if report["header"]["device"] != dev:
                return self.reply(403, "device line does not match the credential")
            folder = os.path.join(args.store, "".join(c for c in dev if c.isalnum() or c in "-_."))
            os.makedirs(folder, exist_ok=True)
            with open(os.path.join(folder, f"{time.time_ns()}.report"), "wb") as f:
                f.write(raw)
            self.reply(204)
            print(json.dumps({
                "device": dev,
                **{k: report["header"].get(k) for k in ("app", "recipe", "time")},
                "sections": [
                    {"id": s["id"], "exit": s["exit"], "bytes": len(s["output"])} for s in report["sections"]
                ],
            }), flush=True)

    host, _, port = args.listen.rpartition(":")
    host = host.strip("[]")

    class Server(ThreadingHTTPServer):
        address_family = socket.AF_INET6 if ":" in host else socket.AF_INET

        def server_bind(self):
            if self.address_family == socket.AF_INET6:
                # One socket for IPv6 and IPv4.
                self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
            super().server_bind()

    Server((host, int(port)), Handler).serve_forever()


if __name__ == "__main__":
    sys.exit(main())
