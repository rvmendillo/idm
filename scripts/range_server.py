#!/usr/bin/env python3
"""Local HTTP/1.1 test server with Range support. Used by ReyDLCore engine tests.

Usage: range_server.py <dir> <port>    (port 0 = pick one; the chosen port is printed on stdout)

Files are served from <dir> by basename. Query options:
  norange=1       ignore Range, always send 200 with the whole body
  nolength=1      omit Content-Length (implies norange; connection closes at end)
  status=<code>   reply with this status and an empty body
  cd=<name>       add Content-Disposition: attachment; filename="<name>"
  drop=<n>        drop the connection after <n> body bytes ...
  dropcount=<k>   ... for the first <k> data requests of this URL (default 1)
  delay=<ms>      sleep this long between 32 KB chunks
"""
import http.server, mimetypes, os, re, sys, socketserver, threading, time, urllib.parse

ROOT = os.path.abspath(sys.argv[1])
LOCK = threading.Lock()
DROPS = {}
STATS = {"active": 0, "max": 0}


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def do_GET(self):
        parsed = urllib.parse.urlparse(self.path)
        q = {k: v[0] for k, v in urllib.parse.parse_qs(parsed.query).items()}
        if parsed.path == "/_stats":
            body = f'{{"max":{STATS["max"]}}}'.encode()
            with LOCK:
                STATS["max"] = 0
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if "status" in q:
            self.send_response(int(q["status"]))
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        path = os.path.join(ROOT, os.path.basename(parsed.path))
        if not os.path.isfile(path):
            self.send_response(404)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        size = os.path.getsize(path)
        last_modified = self.date_time_string(int(os.path.getmtime(path)))
        if_range = self.headers.get("If-Range")
        no_length = q.get("nolength") == "1"
        ranges = q.get("norange") != "1" and not no_length
        rng = self.headers.get("Range", "")
        m = re.match(r"bytes=(\d+)-(\d*)$", rng)
        start, end, code = 0, size - 1, 200
        if if_range is not None and if_range != last_modified:
            m = None  # validator mismatch: RFC 9110 says send the whole (new) representation
        if ranges and m:
            start = int(m.group(1))
            end = min(int(m.group(2) or size - 1), size - 1)
            code = 206
        drop_at = None
        if "drop" in q and rng != "bytes=0-0":
            with LOCK:
                left = DROPS.setdefault(self.path, int(q.get("dropcount", "1")))
                if left > 0:
                    DROPS[self.path] = left - 1
                    drop_at = int(q["drop"])
        self.send_response(code)
        self.send_header("Last-Modified", last_modified)
        if ranges:
            self.send_header("Accept-Ranges", "bytes")
        if code == 206:
            self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
        if not no_length:
            self.send_header("Content-Length", str(end - start + 1))
        else:
            self.send_header("Connection", "close")
            self.close_connection = True
        if "cd" in q:
            self.send_header("Content-Disposition", f'attachment; filename="{q["cd"]}"')
        self.send_header("Content-Type", mimetypes.guess_type(path)[0] or "application/octet-stream")
        self.end_headers()
        delay = int(q.get("delay", "0")) / 1000
        with LOCK:
            STATS["active"] += 1
            STATS["max"] = max(STATS["max"], STATS["active"])
        try:
            with open(path, "rb") as f:
                f.seek(start)
                left = end - start + 1
                sent = 0
                while left > 0:
                    n = min(left, 32768)
                    if drop_at is not None:
                        n = min(n, drop_at - sent)
                        if n <= 0:
                            self.close_connection = True
                            self.connection.shutdown(2)
                            return
                    chunk = f.read(n)
                    if not chunk:
                        break
                    self.wfile.write(chunk)
                    left -= len(chunk)
                    sent += len(chunk)
                    if delay:
                        time.sleep(delay)
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass
        finally:
            with LOCK:
                STATS["active"] -= 1


class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    request_queue_size = 128


# Optional 3rd arg: bind address (CI binds 0.0.0.0 so the Android emulator can reach 10.0.2.2).
srv = Server((sys.argv[3] if len(sys.argv) > 3 else "127.0.0.1", int(sys.argv[2])), Handler)
print(srv.server_address[1], flush=True)
srv.serve_forever()
