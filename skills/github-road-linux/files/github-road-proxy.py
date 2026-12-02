#!/usr/bin/env python3
"""github-road-proxy.py -- a loopback forward proxy that dials the IPs already
pinned by github-road-linux (same pin file, same order, same failover as libpin.so).

Why this file exists (all measurements on this box, 2026-12-01):
  #SRC: the LD_PRELOAD shim cannot reach Go clients. Pinning api.github.com to the
  #     blackhole 192.0.2.1 made `curl` fail (HTTP 000) while `gh api meta` still
  #     returned 200 in 2 s -- `gh` is a Go binary and does not call libc
  #     getaddrinfo, so there is nothing for the shim to intercept.
  #SRC: dialing the pinned IP *inside a userspace proxy* does reach Go clients. The
  #     60-line prototype at /tmp/cproxy.py was verified here: pin=192.0.2.1 ->
  #     `curl -x http://127.0.0.1:18080 https://github.com/` -> 502; pin=20.27.177.113
  #     -> 200 (21.6 s); `HTTPS_PROXY=http://127.0.0.1:18080 gh api meta` -> 200 in
  #     3 s. HTTPS_PROXY is honoured by Go, curl and git at the same time, so this is
  #     the only mechanism on this box that covers all three clients at once.

What it does:
  * CONNECT host:port  -> byte tunnel. TLS stays end-to-end: the proxy never sees
    plaintext and cannot read credentials. This is the path https:// clients use.
  * absolute-URI HTTP (GET/POST/... plus origin-form + Host) -> plain forwarding,
    which is also what makes the offline test suite (test-proxy.sh) possible.
  * Dial order = pin-file order for that host; on connect failure the next pinned IP
    is tried (same semantics as the shim's addrinfo failover list). No pin for the
    host -> normal resolution, unless ONLY_PINNED=1, which refuses with 502 so a
    "fail closed" user can prove the pin is doing the work.
  * The pin file is re-read as soon as it changes (stat signature compare), so the
    selector's updates take effect without restarting the proxy.

What it deliberately is NOT: no credentials/auth, no caching, no TLS termination, no
non-loopback bind (see BIND below).

Usage:  python3 github-road-proxy.py            # every knob is in the CONFIG block
Diagnostics: one line per dial -- `proxy <host>:<port> -> <ip> (ok|fail)`, plus a
`proxy start ...` line naming the pin file and the port.
"""

# ============================================================================
# CONFIG -- every tunable of this program is here: a named constant, its unit,
# the environment variable that overrides it, and #SRC: for the number.
# Names all carry the GITHUB_ROAD_PROXY_ prefix so this program can never be
# configured by accident through another component's variable.
# ============================================================================

import os
import signal
import socket
import sys
import threading


def _cfg_int(name, default, unit, lo=0, hi=1 << 30):
    raw = os.environ.get(name)
    if raw is None or raw == "":
        return default
    try:
        val = int(raw)
    except ValueError:
        sys.stderr.write("proxy: %s=%r is not an integer %s; using %s\n"
                         % (name, raw, unit, default))
        return default
    if val < lo or val > hi:
        sys.stderr.write("proxy: %s=%s out of range %s..%s %s; using %s\n"
                         % (name, val, lo, hi, unit, default))
        return default
    return val


def _cfg_num(name, default, unit, lo=0.0, hi=3600.0):
    raw = os.environ.get(name)
    if raw is None or raw == "":
        return default
    try:
        val = float(raw)
    except ValueError:
        sys.stderr.write("proxy: %s=%r is not a number of %s; using %s\n"
                         % (name, raw, unit, default))
        return default
    if val < lo or val > hi:
        sys.stderr.write("proxy: %s=%s out of range %s..%s %s; using %s\n"
                         % (name, val, lo, hi, unit, default))
        return default
    return val


def _cfg_flag(name, default):
    raw = os.environ.get(name)
    if raw is None or raw == "":
        return default
    return raw.strip().lower() in ("1", "true", "yes", "on")


# --- where to listen ------------------------------------------------------
PORT = _cfg_int("GITHUB_ROAD_PROXY_PORT", 18080, "tcp port", 1, 65535)
#SRC: 18080 is the port this mechanism was verified on 2026-12-01 (prototype
#      /tmp/cproxy.py): pin=192.0.2.1 -> curl -x -> 502; pin=20.27.177.113 -> 200;
#      HTTPS_PROXY=http://127.0.0.1:18080 gh api meta -> 200 in 3 s. A high,
#      unprivileged port avoids needing root and does not collide with 8080/3128.
BIND = os.environ.get("GITHUB_ROAD_PROXY_BIND") or "127.0.0.1"
#SRC: 127.0.0.1 only, on purpose. A proxy that dials arbitrary hosts and is visible
#      on a public interface is an open-relay network hazard: anyone who can reach it
#      can use this machine as their egress, scan internal addresses through it, and
#      get its 502s/200s in their logs. The clients we serve (gh, curl, git on this
#      same box) all reach 127.0.0.1, so nothing needs a wider bind. Anything except
#      loopback is refused at startup instead of being honoured -- see main().
LOOPBACK_BINDS = ("127.0.0.1", "localhost")

# --- dialing --------------------------------------------------------------
CONNECT_TIMEOUT = _cfg_num("GITHUB_ROAD_PROXY_CONNECT_TIMEOUT", 5.0, "s", 0.1, 120.0)
#SRC: law: an unbounded connect() to a filtered/blackhole address costs the kernel's
#      SYN retry budget (tcp_syn_retries=6 -> ~127 s), so a bounded dial is not
#      optional: without it one dead pinned address hangs the client for two minutes.
#SRC: measured 2026-12-01 on this box: a working pinned address completes the TCP
#      connect in well under 1 s, and the blackhole 192.0.2.1 never completes at all
#      (curl HTTP 000). 5 s therefore only ever costs the dead addresses. With the
#      selector's PIN_COUNT=3 per host the worst case is 3x5 s = 15 s of failover,
#      still far below curl's 300 s default and below gh's own timeouts.
ONLY_PINNED = _cfg_flag("GITHUB_ROAD_PROXY_ONLY_PINNED", 0)
#SRC: 0 = fall back to normal resolution for unpinned hosts (a plain proxy, always
#      usable). 1 = fail closed with 502: for people who want the proxy to prove the
#      pin is what carries the traffic, instead of silently resolving GitHub's blocked
#      default IP. Measured reason this knob is worth having: the box's own DNS for
#      github.com points at addresses that reset on connect.
RESPONSE_HEAD_TIMEOUT = _cfg_num("GITHUB_ROAD_PROXY_RESPONSE_HEAD_TIMEOUT", 30.0, "s", 1.0, 600.0)
CLIENT_HEAD_TIMEOUT = _cfg_num("GITHUB_ROAD_PROXY_CLIENT_HEAD_TIMEOUT", 30.0, "s", 1.0, 600.0)
#SRC: 30 s is for reading a *request/response head* only. A client that never sends a
#      head and an upstream that never answers would otherwise leak a thread each.
#      30 s is comfortably above the slowest head seen here (21.6 s for a full
#      https://github.com/ fetch through the proxy, 2026-12-01) and short enough that
#      a stalled connection is cleaned up instead of piling up.
TUNNEL_IDLE_TIMEOUT = _cfg_num("GITHUB_ROAD_PROXY_TUNNEL_IDLE_TIMEOUT", 0.0, "s", 0.0, 3600.0)
#SRC: 0 = no timeout on tunnel/body bytes, which is what git push and a tarball
#      download need: a *good* pinned IP took 21.6 s end-to-end for github.com here,
#      and a slow but live connection must not be cut. A hung tunnel is ended by the
#      client closing (recv then returns empty); set this >0 only if you prefer to
#      reclaim such threads aggressively.

# --- the pin file (shared with libpin.so / select-github-ip.sh) ----------
PIN_FILE = os.path.expanduser(
    os.environ.get("GITHUB_ROAD_PROXY_PIN")     # proxy's own override
    or os.environ.get("GITHUB_ROAD_PIN")        # the name shim/selector/install use
    or "~/.hermes/github-pin")
#SRC: same path, same variable name and the same default as libpin.c
#      (GITHUB_ROAD_PIN_REL ".hermes/github-pin", libpin.c:79) and
#      select-github-ip.sh:166 -- if the proxy read a different file, the selector
#      would keep one list and the only Go-capable client would dial another.
PIN_RELOAD_STAT = True
#SRC: the cache is re-read as soon as stat() shows a different (ino, size,
#      mtime_ns). Rule copied from libpin.c:273-279, whose #SRC is the old code
#      opening the file on every single lookup; here the same signature compare runs
#      once per *connection*, which is both cheap and live (the cron/daemon rewrites
#      the file; a long-lived proxy must pick that up without a restart).

# --- logging --------------------------------------------------------------
LOG_FILE = os.path.expanduser(
    os.environ.get("GITHUB_ROAD_PROXY_LOG") or "~/.hermes/github-road-proxy.log")
#SRC: same directory and naming as GITHUB_ROAD_LOG (default
#      ~/.hermes/github-road.log, used by status.sh / ensure-running.sh), so one
#      `tail -f` on ~/.hermes shows the whole self-healing story. Set the variable
#      to "-" or "stderr" to log to stderr instead (how test-proxy.sh runs it).
LOG_TO_STDERR = LOG_FILE in ("-", "stderr")
DEBUG = _cfg_flag("GITHUB_ROAD_PROXY_DEBUG", 0)
#SRC: mirrors GITHUB_ROAD_DEBUG in libpin.c (one extra diagnostic line per action,
#      off by default) -- the dial line keeps the documented fixed format, and the
#      reason (which error, pin vs DNS) goes on a separate DEBUG line.

# --- internal limits (no network meaning, only memory/CPU bounds) ---------
COPY_BUF = 65536
#SRC: dimless: one recv()/send() buffer, the same 64 KiB the verified prototype used.
MAX_HEAD_BYTES = 65536
#SRC: dimless: cap on a request/response head. A real GitHub request head here is
#      ~1-2 KiB; 64 KiB bounds per-connection memory against a garbage sender.
LISTEN_BACKLOG = 16
#SRC: dimless: a loopback proxy serves one machine; 16 queued connects is plenty and
#      keeps the accept queue bounded.
MAX_PINS_PER_HOST = 32
#SRC: dimless: hard cap per host, mirroring libpin.c's MAX_PINS=32 (the shipped
#      selector writes at most GITHUB_ROAD_PIN_COUNT=3, so this is a guard against a
#      hand-edited file, not a tuning knob).
MAX_HEADER_LINES = 200
#SRC: dimless: another garbage-sender bound (a real head has ~10 lines).

# ============================================================================
# End of CONFIG -- below are only the mechanisms that use the values above.
# ============================================================================

_log_lock = threading.Lock()
_log_fh = None


def log(msg):
    """One line, flushed. Dial lines keep the documented fixed format
    `proxy <host>:<port> -> <ip> (ok|fail)` exactly, so status/test can grep it."""
    global _log_fh
    line = msg if msg.startswith("proxy ") else "proxy " + msg
    with _log_lock:
        if LOG_TO_STDERR:
            sys.stderr.write(line + "\n")
            sys.stderr.flush()
            return
        if _log_fh is None:
            try:
                d = os.path.dirname(LOG_FILE)
                if d:
                    os.makedirs(d, exist_ok=True)
                _log_fh = open(LOG_FILE, "a", buffering=1, encoding="utf-8")
            except OSError as exc:
                sys.stderr.write("proxy: cannot write log %s: %s; logging to stderr\n"
                                 % (LOG_FILE, exc))
                _log_fh = False
        if _log_fh is False:
            sys.stderr.write(line + "\n")
            sys.stderr.flush()
            return
        try:
            _log_fh.write(line + "\n")
        except OSError:
            sys.stderr.write(line + "\n")


def debug(msg):
    if DEBUG:
        log("proxy debug " + msg)


# --- pin file: same format, same order, same validation as libpin.c ------
_pin_lock = threading.Lock()
_pin_stat = None
_pin_map = {}


def valid_ipv4(text):
    """Strict dotted quad. #SRC: mirrors libpin.c's inet_pton(AF_INET) gate
    (libpin.c:228) -- python's inet_aton() would accept "1.2.3" as 1.0.0.3 and
    "999.1.1.1" would be rejected by neither check; both must never be dialed
    (test-selector.sh case (f) pins the same rule for the selector)."""
    parts = text.split(".")
    if len(parts) != 4:
        return False
    for p in parts:
        if not p.isdigit() or len(p) > 3 or int(p) > 255:
            return False
    return True


def parse_pin(path):
    """host -> [ip, ...] in file order. '#' comments, blank/short lines and any
    address that is not a strict IPv4 are skipped, exactly like cache_fill_locked()
    in libpin.c:209-243. Hosts are matched case-insensitively (strcasecmp there)."""
    out = {}
    try:
        with open(path, "r", errors="replace") as fh:
            for raw in fh:
                line = raw.lstrip(" \t")
                if not line or line[0] == "#":
                    continue
                fields = line.split()
                if len(fields) < 2:
                    continue
                host, ip = fields[0], fields[1]
                if not valid_ipv4(ip):
                    continue
                slot = out.setdefault(host.lower(), [])
                if len(slot) >= MAX_PINS_PER_HOST:
                    continue
                slot.append(ip)
    except OSError:
        return {}
    return out


def pins_for(host):
    """Pinned IPv4s for host, in file order; [] if none. Re-reads the file when its
    stat signature changed (PIN_RELOAD_STAT), which is how selector updates reach a
    running proxy."""
    global _pin_stat, _pin_map
    with _pin_lock:
        try:
            st = os.stat(PIN_FILE)
            sig = (st.st_ino, st.st_size, st.st_mtime_ns)
        except OSError:
            sig = None
        if sig != _pin_stat:
            _pin_map = parse_pin(PIN_FILE) if sig else {}
            _pin_stat = sig
            debug("pin file re-read: %s hosts=%d" % (PIN_FILE, len(_pin_map)))
        return list(_pin_map.get(host.lower(), []))


def resolve_normally(host):
    """Normal resolution for unpinned hosts, IPv4 only.
    #SRC: dimless + consistency: the pin file and the shim are IPv4-only
    (libpin.c inet_pton(AF_INET)), so an unpinned host is dialed over IPv4 too;
    otherwise "unpinned" would silently take a different address family than
    "pinned" and the two paths would not be comparable."""
    out = []
    try:
        for ai in socket.getaddrinfo(host, None, socket.AF_INET, socket.SOCK_STREAM):
            ip = ai[4][0]
            if ip not in out:
                out.append(ip)
    except OSError as exc:
        debug("resolution for %s failed: %s" % (host, exc))
    return out


def dial(host, port):
    """Connect to host:port through the pinned addresses, in file order, trying the
    next one after a failure. Returns a connected socket or None."""
    ips = pins_for(host)
    source = "pin"
    if not ips:
        if ONLY_PINNED:
            log("proxy %s:%d -> none (fail)" % (host, port))
            debug("no pin for %s and ONLY_PINNED=1 -> refusing to resolve" % host)
            return None
        ips = resolve_normally(host)
        source = "resolve"
        if ips:
            debug("%s not pinned; resolving normally: %s" % (host, " ".join(ips)))
    if not ips:
        log("proxy %s:%d -> none (fail)" % (host, port))
        return None
    last_err = None
    for ip in ips:
        try:
            sock = socket.create_connection((ip, port), CONNECT_TIMEOUT)
        except OSError as exc:
            last_err = exc
            log("proxy %s:%d -> %s (fail)" % (host, port, ip))
            debug("connect to %s (%s) failed: %s" % (ip, source, exc))
            continue
        log("proxy %s:%d -> %s (ok)" % (host, port, ip))
        return sock
    debug("all %d address(es) for %s:%d failed (last: %s)"
          % (len(ips), host, port, last_err))
    return None


class Buf(object):
    """Socket reader with an explicit buffer.

    makefile()/BufferedReader cannot be mixed with raw send()/recv() on the same
    socket: the buffered reader may already have pulled bytes off the kernel buffer,
    and those bytes are lost when the tunnel starts -- for CONNECT that is exactly
    the client's first TLS record."""

    def __init__(self, sock):
        self.sock = sock
        self.buf = b""

    def readline(self, limit=MAX_HEAD_BYTES):
        while b"\n" not in self.buf:
            if len(self.buf) > limit:
                raise ValueError("head line too long")
            chunk = self.sock.recv(COPY_BUF)
            if not chunk:
                if not self.buf:
                    return b""
                line, self.buf = self.buf, b""
                return line
            self.buf += chunk
        line, self.buf = self.buf.split(b"\n", 1)
        return line + b"\n"

    def read_exact(self, n):
        """Exactly n bytes, or None at clean EOF before them."""
        while len(self.buf) < n:
            chunk = self.sock.recv(COPY_BUF)
            if not chunk:
                return None
            self.buf += chunk
        out, self.buf = self.buf[:n], self.buf[n:]
        return out

    def read_some(self):
        """Up to COPY_BUF bytes, b"" at EOF (used by the tunnel)."""
        if self.buf:
            out, self.buf = self.buf, b""
            return out
        try:
            return self.sock.recv(COPY_BUF)
        except OSError:
            return b""

    def read_up_to(self, n):
        """At most n bytes, never more: the rest stays in the buffer. Needed for
        length-framed bodies, where overshooting the frame would corrupt the next
        response on the same connection."""
        if not self.buf:
            try:
                chunk = self.sock.recv(min(COPY_BUF, n))
            except OSError:
                return None
            if not chunk:
                return None
            self.buf = chunk
        out, self.buf = self.buf[:n], self.buf[n:]
        return out


def send_simple(client, code, reason, note):
    body = ("github-road-proxy: %d %s\n%s\n" % (code, reason, note)).encode("utf-8")
    client.sendall(b"HTTP/1.1 %d %s\r\n"
                   b"Content-Type: text/plain\r\n"
                   b"Content-Length: %d\r\n"
                   b"Connection: close\r\n\r\n"
                   b"%s" % (code, reason.encode("ascii"), len(body), body))


def header_value(headers, name):
    """Last value of a header (RFC 9110: a repeated Transfer-Encoding is the last
    one that counts), case-insensitively."""
    want = name.lower()
    val = None
    for raw in headers:
        name_b, _, rest = raw.partition(b":")
        if name_b.strip().lower().decode("latin-1") == want:
            val = rest.strip().decode("latin-1", "replace")
    return val


def split_authority(text, default_port):
    """host, port from `host:port` or `[v6]:port` (IPv6 is parsed but never dialed;
    see resolve_normally)."""
    text = text.strip()
    if text.startswith("["):
        host, _, rest = text[1:].partition("]")
        port = default_port
        if rest.startswith(":"):
            try:
                port = int(rest[1:])
            except ValueError:
                port = default_port
        return host, port
    if text.count(":") == 1:
        host, _, raw = text.partition(":")
        try:
            return host, int(raw)
        except ValueError:
            return host, default_port
    return text, default_port


def read_head(reader):
    """Request/status line + header block. Returns (line_fields, headers) or None."""
    line = reader.readline()
    while line in (b"\r\n", b"\n"):
        line = reader.readline()
    if not line:
        return None
    parts = line.decode("latin-1").split()
    if len(parts) != 3:
        return "badline"
    headers = []
    total = len(line)
    while True:
        raw = reader.readline()
        if not raw:
            break
        total += len(raw)
        if total > MAX_HEAD_BYTES or len(headers) > MAX_HEADER_LINES:
            return "toobig"
        if raw in (b"\r\n", b"\n"):
            break
        headers.append(raw)
    return parts, headers


def copy_framed_body(src, dst, headers):
    """Copy a request body using the framing the sender declared. Returns False if
    the sender ended mid-body."""
    te = (header_value(headers, "transfer-encoding") or "").lower()
    if "chunked" in te:
        while True:
            line = src.readline(64)
            if not line:
                return False
            size_txt = line.split(b";", 1)[0].strip()
            try:
                size = int(size_txt, 16)
            except ValueError:
                return False
            dst.sendall(line)
            if size == 0:
                while True:
                    raw = src.readline()
                    if not raw:
                        return True
                    dst.sendall(raw)
                    if raw in (b"\r\n", b"\n"):
                        return True
            data = src.read_exact(size)
            if data is None:
                return False
            dst.sendall(data)
            trail = src.read_exact(2)
            if trail is None:
                return False
            dst.sendall(trail)
        return True
    cl = header_value(headers, "content-length")
    if cl is not None and cl.isdigit():
        remaining = int(cl)
        while remaining > 0:
            data = src.read_up_to(remaining)
            if data is None:
                return False
            dst.sendall(data)
            remaining -= len(data)
        return True
    return True   # no body declared


def parse_target(target, headers):
    """-> (host, port, path) or an error tag. absolute-URI is what a proxy gets from
    curl/git; origin-form + Host is accepted too; '*' has no host to dial."""
    if target == "*":
        return None, "the * request-target names no host to dial"
    if "://" in target:
        scheme, _, rest = target.partition("://")
        if scheme.lower() != "http":
            return None, ("only plain-HTTP absolute URIs can be forwarded; %s:// "
                          "needs CONNECT tunneling (use https://host/ directly and "
                          "let the client send CONNECT)" % scheme)
        authority, sep, path = rest.partition("/")
        host, port = split_authority(authority, 80)
        if not host:
            return None, "absolute URI has no host"
        return (host, port, (sep + path) or "/"), None
    host_hdr = header_value(headers, "host")
    if not host_hdr:
        return None, "origin-form request without a Host header"
    host, port = split_authority(host_hdr, 80)
    return (host, port, target or "/"), None


def status_code(status_line):
    """The 3-digit code of a status line as bytes, or None if it is not one."""
    parts = status_line.split(b" ")
    if len(parts) < 2 or not parts[0].startswith(b"HTTP/"):
        return None
    code = parts[1].strip()
    return code if len(code) == 3 and code.isdigit() else None


def forward(client, reader, method, target, version, headers):
    """Plain-HTTP forwarding. One fresh upstream connection per request (we send
    Connection: close upstream), while the client may reuse ours when the response
    framing allowed it."""
    spec, err = parse_target(target, headers)
    if spec is None:
        send_simple(client, 400, "Bad Request", err)
        return False
    host, port, path = spec
    upstream = dial(host, port)
    if upstream is None:
        send_simple(client, 502, "Bad Gateway",
                    "could not connect to %s:%d through the pinned addresses "
                    "(see the proxy log for the dial attempts)" % (host, port))
        return True
    try:
        upstream.settimeout(RESPONSE_HEAD_TIMEOUT)
        up_reader = Buf(upstream)
        # Forward the request with the target rewritten to origin-form, dropping the
        # proxy-only (hop-by-hop) headers. Credentials in the URL or in Authorization
        # are forwarded untouched -- that is the caller's call, and the reason the
        # usage text warns never to put credentials in a plain-HTTP URL via a proxy.
        # No socket.makefile() here: closing that file object closes the socket, and
        # the response has to be read from the very same connection afterwards.
        head = ("%s %s %s\r\n" % (method, path, version)).encode("latin-1")
        for raw in headers:
            name_b, _, _rest = raw.partition(b":")
            if name_b.strip().lower() in (b"proxy-connection", b"proxy-authorization",
                                          b"connection"):
                continue
            head += raw if raw.endswith(b"\n") else raw + b"\r\n"
        head += b"Connection: close\r\n\r\n"
        upstream.sendall(head)
        if not copy_framed_body(reader, upstream, headers):
            send_simple(client, 400, "Bad Request", "request body ended mid-transfer")
            return False

        # Response head. A 1xx response (101 aside) carries no body and is skipped;
        # the real status line follows it.
        status_line = up_reader.readline()
        while True:
            early = status_code(status_line)
            if early is not None and b"100" <= early < b"200" and early != b"101":
                while True:
                    raw = up_reader.readline()
                    if not raw or raw in (b"\r\n", b"\n"):
                        break
                status_line = up_reader.readline()
                continue
            break
        if not status_line:
            send_simple(client, 502, "Bad Gateway",
                        "upstream %s:%d closed before sending a status line" % (host, port))
            return False
        resp_headers = []
        total = len(status_line)
        while True:
            raw = up_reader.readline()
            if not raw:
                break
            total += len(raw)
            if total > MAX_HEAD_BYTES or len(resp_headers) > MAX_HEADER_LINES:
                send_simple(client, 502, "Bad Gateway", "upstream head too large")
                return False
            if raw in (b"\r\n", b"\n"):
                break
            resp_headers.append(raw)

        code = status_code(status_line)
        if code is None:
            send_simple(client, 502, "Bad Gateway", "upstream sent an unreadable status line")
            return False
        chunked = "chunked" in (header_value(resp_headers, "transfer-encoding") or "").lower()
        cl = header_value(resp_headers, "content-length")
        # Framing decides whether the client may reuse our connection. We promised
        # Connection: close upstream, so a body with no length is close-delimited and
        # the client connection has to go with it.
        no_body = code in (b"204", b"304")
        framed = chunked or (cl is not None and cl.isdigit()) or no_body or code == b"101"
        keep_alive = framed and version.upper() == "HTTP/1.1"

        client.sendall(status_line if status_line.endswith(b"\r\n") else status_line + b"\r\n")
        for raw in resp_headers:
            name_b, _, _r = raw.partition(b":")
            if name_b.strip().lower() in (b"connection", b"keep-alive"):
                continue
            client.sendall(raw if raw.endswith(b"\n") else raw + b"\r\n")
        client.sendall(b"Connection: %s\r\n\r\n" % (b"keep-alive" if keep_alive else b"close"))

        if no_body:
            return keep_alive
        upstream.settimeout(TUNNEL_IDLE_TIMEOUT if TUNNEL_IDLE_TIMEOUT > 0 else None)
        if code == b"101":
            # Protocol upgrade: from here on the bytes are opaque, so tunnel both ways
            # with the *same* Buf the request was read through (a fresh Buf would drop
            # bytes already pulled off the socket).
            up_thread = threading.Thread(target=bridge, args=(up_reader, client), daemon=True)
            up_thread.start()
            bridge(reader, upstream)
            up_thread.join(timeout=5.0)   # dimless: both halves usually end together
            return False
        if chunked:
            while True:
                line = up_reader.readline(64)
                if not line:
                    return False
                client.sendall(line)
                size_txt = line.split(b";", 1)[0].strip()
                try:
                    size = int(size_txt, 16)
                except ValueError:
                    return False
                if size == 0:
                    while True:
                        raw = up_reader.readline()
                        if not raw:
                            return True
                        client.sendall(raw)
                        if raw in (b"\r\n", b"\n"):
                            return True
                data = up_reader.read_exact(size)
                if data is None:
                    return False
                client.sendall(data)
                trail = up_reader.read_exact(2)
                if trail is None:
                    return False
                client.sendall(trail)
        elif cl is not None and cl.isdigit():
            remaining = int(cl)
            while remaining > 0:
                data = up_reader.read_up_to(remaining)
                if data is None:
                    return False
                client.sendall(data)
                remaining -= len(data)
            return keep_alive
        else:
            while True:
                data = up_reader.read_some()
                if not data:
                    break
                client.sendall(data)
            return False
    except (OSError, ValueError) as exc:
        debug("forward to %s:%d failed: %s" % (host, port, exc))
        return False
    finally:
        try:
            upstream.close()
        except OSError:
            pass


def bridge(a, b):
    while True:
        data = a.read_some()
        if not data:
            break
        try:
            b.sendall(data)
        except OSError:
            break


def handle_connect(client, reader, target, headers):
    """CONNECT host:port -> opaque byte tunnel. No TLS termination: the proxy never
    sees plaintext, so it cannot read credentials or body."""
    if target.count(":") < 1:
        send_simple(client, 400, "Bad Request", 'CONNECT needs a "host:port" target')
        return
    host, port = split_authority(target, 443)
    upstream = dial(host, port)
    if upstream is None:
        send_simple(client, 502, "Bad Gateway",
                    "could not connect to %s:%d through the pinned addresses "
                    "(see the proxy log for the dial attempts)" % (host, port))
        return
    try:
        client.sendall(b"HTTP/1.1 200 Connection Established\r\n\r\n")
        if TUNNEL_IDLE_TIMEOUT > 0:
            client.settimeout(TUNNEL_IDLE_TIMEOUT)
            upstream.settimeout(TUNNEL_IDLE_TIMEOUT)
        else:
            client.settimeout(None)
            upstream.settimeout(None)
        up_reader = Buf(upstream)
        down = threading.Thread(target=bridge, args=(up_reader, client), daemon=True)
        down.start()
        # Same Buf the CONNECT request was read through: a fresh one would drop any
        # byte of the client's first TLS record that was already pulled off the socket.
        bridge(reader, upstream)
        down.join(timeout=5.0)   # dimless: the peer half usually ends together
    except (OSError, ValueError) as exc:
        debug("tunnel to %s:%d ended: %s" % (host, port, exc))
    finally:
        try:
            upstream.close()
        except OSError:
            pass


def serve(client):
    peer = "?"
    try:
        peer = "%s:%d" % client.getpeername()
    except OSError:
        pass
    try:
        client.settimeout(CLIENT_HEAD_TIMEOUT)
        reader = Buf(client)
        while True:
            head = read_head(reader)
            if head is None:
                return
            if head == "badline":
                send_simple(client, 400, "Bad Request", "malformed request line")
                return
            if head == "toobig":
                send_simple(client, 431, "Request Header Fields Too Large",
                            "head exceeds MAX_HEAD_BYTES=%d" % MAX_HEAD_BYTES)
                return
            (method, target, version), headers = head
            if method.upper() == "CONNECT":
                handle_connect(client, reader, target, headers)
                return
            if not forward(client, reader, method, target, version, headers):
                return
    except (OSError, ValueError) as exc:
        debug("connection from %s ended: %s" % (peer, exc))
    finally:
        try:
            client.close()
        except OSError:
            pass


def guarded_serve(client):
    try:
        serve(client)
    except Exception as exc:                     # noqa: BLE001 - never kill the proxy
        log("proxy internal-error -> %s (fail)" % exc)


def stop_handler(signum, frame):
    log("proxy stop pid=%d signal=%d" % (os.getpid(), signum))
    sys.exit(0)


def main():
    if BIND not in LOOPBACK_BINDS:
        sys.stderr.write(
            "proxy REFUSE bind=%r is not loopback; this proxy dials arbitrary hosts "
            "and must stay on 127.0.0.1 (an open relay on a reachable interface is a "
            "network hazard). Use GITHUB_ROAD_PROXY_BIND=127.0.0.1 or a real proxy "
            "server if you really want a shared one.\n" % BIND)
        return 2
    bind_addr = "127.0.0.1"     # "localhost" is accepted as a spelling of it
    log("proxy start pid=%d bind=%s port=%d pin=%s only_pinned=%d connect_timeout=%ss"
        % (os.getpid(), bind_addr, PORT, PIN_FILE, 1 if ONLY_PINNED else 0,
           CONNECT_TIMEOUT))
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    try:
        srv.bind((bind_addr, PORT))
    except OSError as exc:
        log("proxy bind %s:%d -> %s (fail)" % (bind_addr, PORT, exc))
        return 1
    srv.listen(LISTEN_BACKLOG)
    signal.signal(signal.SIGTERM, stop_handler)
    signal.signal(signal.SIGINT, stop_handler)
    while True:
        try:
            client, _addr = srv.accept()
        except (OSError, SystemExit):
            break
        threading.Thread(target=guarded_serve, args=(client,), daemon=True).start()
    return 0


if __name__ == "__main__":
    sys.exit(main())
