"""A minimal LSP client for testing mglsp: JSON-RPC over a pipe, standard library only."""
import json, os, select, subprocess, time


class LspError(Exception):
    pass


class Client:
    def __init__(self, cmd, env=None, cwd=None):
        self.proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=subprocess.PIPE, env=env, cwd=cwd)
        self.buf = b""
        self.next_id = 1
        self.notes = []  # notifications received and not yet consumed

    def send(self, obj):
        body = json.dumps(obj).encode()
        self.send_raw(b"Content-Length: %d\r\n\r\n" % len(body) + body)

    def send_raw(self, data):
        self.proc.stdin.write(data)
        self.proc.stdin.flush()

    def _read_some(self, deadline):
        left = deadline - time.time()
        if left <= 0:
            raise LspError("timeout waiting for the server")
        r, _, _ = select.select([self.proc.stdout], [], [], left)
        if not r:
            raise LspError("timeout waiting for the server")
        chunk = os.read(self.proc.stdout.fileno(), 65536)
        if not chunk:
            raise LspError("the server closed its output (exit status %s)" % self.proc.poll())
        self.buf += chunk

    def read_message(self, timeout=20):
        deadline = time.time() + timeout
        while b"\r\n\r\n" not in self.buf:
            self._read_some(deadline)
        head, rest = self.buf.split(b"\r\n\r\n", 1)
        length = None
        for line in head.split(b"\r\n"):
            k, _, v = line.partition(b":")
            if k.strip().lower() == b"content-length":
                length = int(v.strip())
        if length is None:
            raise LspError("message without Content-Length: %r" % head)
        self.buf = rest
        while len(self.buf) < length:
            self._read_some(deadline)
        body, self.buf = self.buf[:length], self.buf[length:]
        return json.loads(body.decode("utf-8"))

    def request(self, method, params=None, timeout=20):
        rid = self.next_id
        self.next_id += 1
        msg = {"jsonrpc": "2.0", "id": rid, "method": method}
        if params is not None:
            msg["params"] = params
        self.send(msg)
        return self.wait_response(rid, timeout)

    def wait_response(self, rid, timeout=20):
        deadline = time.time() + timeout
        while True:
            m = self.read_message(max(0.01, deadline - time.time()))
            if "id" in m and "method" not in m and m["id"] == rid:
                return m
            if "method" in m:
                self.notes.append(m)

    def notify(self, method, params=None):
        msg = {"jsonrpc": "2.0", "method": method}
        if params is not None:
            msg["params"] = params
        self.send(msg)

    def wait_notification(self, method, pred=lambda m: True, timeout=20):
        for i, m in enumerate(self.notes):
            if m["method"] == method and pred(m):
                del self.notes[i]
                return m
        deadline = time.time() + timeout
        while True:
            m = self.read_message(max(0.01, deadline - time.time()))
            if m.get("method") == method and pred(m):
                return m
            if "method" in m:
                self.notes.append(m)

    def close(self, timeout=10):
        try:
            self.proc.stdin.close()
        except Exception:
            pass
        try:
            return self.proc.wait(timeout)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            raise LspError("the server did not exit")
