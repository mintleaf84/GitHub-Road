#!/bin/sh
# test-libpin.sh -- offline regression tests for the libpin.c LD_PRELOAD shim.
#
#   run:  sh skills/github-road-linux/files/test-libpin.sh      (must exit 0)
#
# Nothing here touches the network: every lookup is for `localhost` (answered by
# the "files" NSS source from /etc/hosts) or for an address we pinned in the pin
# file, so results are deterministic. The .so is built into a temp dir with
# exactly the compiler flags install.sh uses (install.sh:246), then driven
# through getent(1) and two tiny C programs this script writes itself.
#
# What is under test, and why (all measured on this box 2026-12-01):
#   - a pinned host must still get the REAL answer behind the pins, because one
#     dead pin used to leave every client with no fallback at all (curl -> HTTP
#     000, git ls-remote -> "Failed to connect ... port 443 after 31 s");
#   - the pin file must be re-read when the selector rewrites it (once per
#     GITHUB_ROAD_INTERVAL, default 900 s) without reloading the library;
#   - malformed pin lines must not crash or confuse the resolver;
#   - the legacy gethostbyname* buffers must not be shared between threads.
set -u

#SRC: 192.0.2.0/24 is RFC 5737 "TEST-NET-1" (a documentation range): a name like
#      localhost can never legitimately resolve into it, so "the pinned address
#      came first" is unambiguous. 192.0.2.2 is the second address of that same
#      documented block and drives the pin-file-change case.
PIN_IP=192.0.2.1
PIN_IP2=192.0.2.2
#SRC: dimless: loop count for the two-thread probe -- 200 rounds x 2 threads runs
#      in well under a second here and gives ~400 chances for the two threads to
#      interleave and trip over a shared buffer.
ITERS=200

HERE="$(cd "$(dirname "$0")" && pwd)"
TMPBASE="${TMPDIR:-/tmp/opencode}"
mkdir -p "$TMPBASE"
WORK="$(mktemp -d "$TMPBASE/ghr-libpin.XXXXXX")"
SO="$WORK/libpin.so"
PIN="$(mktemp "$WORK/pin.XXXXXX")"
fails=0

pass() { printf 'PASS %s\n' "$1"; }
die() {
    printf 'FAIL %s\n' "$1" >&2
    printf '     workdir 保留以便排查: %s\n' "$WORK" >&2
    KEEP_WORK=1
    exit 1
}
t() { # t '<shell test>' "description"
    if eval "$1"; then
        pass "$2"
    else
        printf 'FAIL %s\n' "$2" >&2
        printf '     workdir 保留以便排查: %s\n' "$WORK" >&2
        fails=$((fails + 1))
    fi
}
cleanup() { [ "${KEEP_WORK:-0}" = 1 ] || rm -rf "$WORK"; }
trap cleanup EXIT INT TERM

# ------------------------------------------------------------------ 0. build
command -v gcc   >/dev/null || die "gcc not found (install.sh needs it too)"
command -v getent >/dev/null || die "getent not found -- the shim is tested through it"
#SRC: install.sh:246 is the only supported build line; compiling the test with
#      different flags would not be testing the artifact the user gets.
gcc -shared -fPIC -O2 -Wall -o "$SO" "$HERE/libpin.c" -ldl >"$WORK/build.log" 2>&1 \
    || die "building libpin.so failed (see $WORK/build.log)"
[ ! -s "$WORK/build.log" ] || die "-Wall produced warnings: $(cat "$WORK/build.log")"
env LD_PRELOAD="$SO" true >/dev/null 2>&1 || die "libpin.so sanity check failed"
pass "builds clean under install.sh's flags (gcc -shared -fPIC -O2 -Wall -ldl), sanity check ok"

# --- helpers ---------------------------------------------------------------
# GITHUB_ROAD_PIN is always overridden, so the real $HOME/.hermes/github-pin can
# never leak into these runs; GITHUB_ROAD_DEBUG is removed for the quiet runs so
# an inherited value cannot break the "nothing on stderr" check.
shim()    { LD_PRELOAD="$SO" GITHUB_ROAD_PIN="$PIN" env -u GITHUB_ROAD_DEBUG "$@"; }
shimdbg() { LD_PRELOAD="$SO" GITHUB_ROAD_PIN="$PIN" GITHUB_ROAD_DEBUG=1 "$@"; }
pin_to()  { printf '%s %s\n' "$1" "$2" >"$PIN"; }
# addresses of a getent ahostsv4 run, in the order the client would try them
addrs()      { awk 'NF{print $1}' "$1"; }
uniq_addrs() { addrs "$1" | sort -u; }
first_addr() { addrs "$1" | sed -n '1p'; }
pos()   { addrs "$1" | grep -nxF "$2" | cut -d: -f1 | sed -n '1p'; }  # 1-based, empty if absent
has()   { addrs "$1" | grep -qxF "$2"; }

# A second name that /etc/hosts answers with a non-loopback IPv4 address, for
# the two-thread probe: two DIFFERENT pinned names is what exposes a shared
# static hostent. Read from this box, never hard-coded, so a stock /etc/hosts
# (no second name) simply falls back to the single-name form of the check.
# No {n,m} intervals in these regexes: /usr/bin/awk here is mawk.
IPV4_RE='^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'
PRIV_RE='^(127|10|172|192|169|0)\.'
HOST2="$(awk -v ip="$IPV4_RE" -v priv="$PRIV_RE" '
             /^[[:space:]]*#/ {next}
             $1 ~ priv {next}
             $1 ~ ip {for (i = 2; i <= NF; i++) if ($i != "localhost") {print $i; exit}}
         ' /etc/hosts 2>/dev/null)"
ADDR2=""
[ -n "$HOST2" ] && ADDR2="$(awk -v h="$HOST2" -v ip="$IPV4_RE" '
                               $1 ~ ip {for (i = 2; i <= NF; i++) if ($i == h) {print $1; exit}}
                           ' /etc/hosts 2>/dev/null)"
case "$ADDR2" in ''|*[!0-9.]*) HOST2=""; ADDR2="" ;; esac

# ------------------------------------------------------------------ 1. quiet
# The cheapest proof that the shim does not disturb a machine it must not touch.
: > "$PIN"
getent ahostsv4 localhost >"$WORK/plain" 2>"$WORK/plain.err" \
    || die "getent ahostsv4 localhost failed even without the shim (no NSS files entry for localhost?)"
shim getent ahostsv4 localhost >"$WORK/unpin" 2>"$WORK/unpin.err"
rc=$?
t '[ "$rc" = 0 ] && cmp -s "$WORK/plain" "$WORK/unpin"' \
  "unpinned host: output byte-identical with and without the shim"
t '[ ! -s "$WORK/unpin.err" ]' \
  "GITHUB_ROAD_DEBUG unset: nothing on stderr (a chatty shim corrupts the output of the tools it wraps)"

# A pin file that does not exist must behave exactly like an empty one.
LD_PRELOAD="$SO" GITHUB_ROAD_PIN="$WORK/no-such-pin-file" getent ahostsv4 localhost \
    >"$WORK/nopin" 2>"$WORK/nopin.err"
rc=$?
t '[ "$rc" = 0 ] && cmp -s "$WORK/plain" "$WORK/nopin"' \
  "missing pin file behaves exactly like no pin file"

# ------------------------------------------------- 2. pinned first, real kept
pin_to localhost "$PIN_IP"
shimdbg getent ahostsv4 localhost >"$WORK/pin1" 2>"$WORK/pin1.err"
rc=$?
t '[ "$rc" = 0 ]' "pinned localhost: the client still exits 0"
t '[ "$(first_addr "$WORK/pin1")" = "$PIN_IP" ]' \
  "pinned localhost: $PIN_IP (RFC 5737 TEST-NET-1, can never be a real localhost answer) is tried first"
t 'has "$WORK/pin1" 127.0.0.1' \
  "the real answer 127.0.0.1 is still behind the pin -- this fallback did not exist before"
t '[ -n "$(pos "$WORK/pin1" "$PIN_IP")" ] && [ -n "$(pos "$WORK/pin1" 127.0.0.1)" ] && \
     [ "$(pos "$WORK/pin1" "$PIN_IP")" -lt "$(pos "$WORK/pin1" 127.0.0.1)" ]' \
  "order is pinned-then-real, so automatic failover starts at the pin (measured: 2 pins = success)"
t 'grep -qxF "libpin: host=localhost pinned=1 appended=1" "$WORK/pin1.err" && \
     [ "$(grep -c "^libpin: " "$WORK/pin1.err")" = 1 ]' \
  "GITHUB_ROAD_DEBUG=1: exactly one line per resolution, with host/pinned/appended"

# Pinning an address the real answer already has must not offer it twice.
pin_to localhost 127.0.0.1
shim getent ahostsv4 localhost >"$WORK/dup" 2>/dev/null
t '[ "$(first_addr "$WORK/dup")" = 127.0.0.1 ] && [ "$(uniq_addrs "$WORK/dup" | wc -l)" = 1 ]' \
  "pinning 127.0.0.1 does not duplicate it (de-duplicated by address)"

# Several pins stay in pin-file order, real answer last.
printf 'localhost %s\nlocalhost %s\n' "$PIN_IP2" "$PIN_IP" >"$PIN"
shim getent ahostsv4 localhost >"$WORK/two" 2>/dev/null
t '[ "$(pos "$WORK/two" "$PIN_IP2")" = 1 ] && [ -n "$(pos "$WORK/two" "$PIN_IP")" ] && \
     [ "$(pos "$WORK/two" "$PIN_IP")" -gt 1 ] && has "$WORK/two" 127.0.0.1' \
  "two pins come back in pin-file order, with the real answer last"

# ------------------------------------------------------ 3. hot pin-file reload
# ONE process, two lookups, pin file rewritten in between: exactly what an
# already-running git/curl must see when the selector rewrites the file.
gcc -O1 -o "$WORK/probe" -x c - <<'EOC' >"$WORK/probe.build" 2>&1 \
    || die "building the probe program failed (see $WORK/probe.build)"
/* probe (written by this test, not shipped): resolve, run a shell command,
 * resolve again -- all in ONE process, so the library is never reloaded.
 * Blocks of addresses are separated by the --8<-- marker. */
#define _GNU_SOURCE
#include <netdb.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void lookup(const char *host, const char *svc) {
    struct addrinfo hints, *res = NULL, *p;
    char nb[NI_MAXHOST];

    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_INET;
    hints.ai_socktype = SOCK_STREAM;
    if (getaddrinfo(host, svc, &hints, &res) != 0 || !res) {
        printf("(no answer)\n");
        return;
    }
    for (p = res; p; p = p->ai_next)
        if (getnameinfo(p->ai_addr, p->ai_addrlen, nb, sizeof(nb), NULL, 0,
                        NI_NUMERICHOST) == 0)
            printf("%s\n", nb);
    freeaddrinfo(res); /* once on the head: no node of this chain is ours */
}

int main(int argc, char **argv) {
    if (argc < 3)
        return 2;
    lookup(argv[1], argv[2]);
    printf("--8<--\n");
    fflush(stdout);
    if (argc > 3)
        system(argv[3]);
    lookup(argv[1], argv[2]);
    return 0;
}
EOC
# half N FILE -> writes the Nth block of probe output to $WORK/half.N
half() { awk -v n="$1" '/^--8<--$/{i++; next} i == n - 1' "$2" >"$WORK/half.$1"; }

# 3a. same inode, same size: only st_mtime moved -> must still be picked up.
#SRC: measured here: `printf > file` keeps st_ino and (for equal-length IPs)
#      st_size, and only st_mtime changes (nanoseconds on this filesystem).
printf 'localhost %s\n' "$PIN_IP" >"$PIN"
shim "$WORK/probe" localhost 80 "printf 'localhost $PIN_IP2\n' >'$PIN'" >"$WORK/re1" 2>/dev/null
half 1 "$WORK/re1"; half 2 "$WORK/re1"
t '[ "$(head -n 1 "$WORK/half.1")" = "$PIN_IP" ] && \
     [ "$(head -n 1 "$WORK/half.2")" = "$PIN_IP2" ]' \
  "rewriting the pin file in place (same inode, same size -> mtime only) takes effect with no reload"

# 3b. an appended line changes the size; also proves a changed LIST is honoured.
printf 'localhost %s\n' "$PIN_IP" >"$PIN"
shim "$WORK/probe" localhost 80 "printf 'localhost $PIN_IP2\n' >>'$PIN'" >"$WORK/re2" 2>/dev/null
half 2 "$WORK/re2"
t '[ "$(head -n 1 "$WORK/half.2")" = "$PIN_IP" ] && grep -qxF "$PIN_IP2" "$WORK/half.2"' \
  "an appended pin line (size changed) is picked up too, and the older pin stays first"

# ---------------------------------------------------------------- 4. garbage
# The format is fixed by the selector's output; a bad line must be skipped.
printf '# comment line\n\n   \nlocalhost 999.1.1.1\nlocalhost 1.2.3\nlocalhost not-a-hostname\nlocalhost %s\n' \
    "$PIN_IP" >"$PIN"
shim getent ahostsv4 localhost >"$WORK/bad" 2>"$WORK/bad.err"
rc=$?
t '[ "$rc" = 0 ] && [ "$(first_addr "$WORK/bad")" = "$PIN_IP" ] && has "$WORK/bad" 127.0.0.1' \
  "malformed lines (999.1.1.1, 1.2.3, a hostname, comments, blanks) are ignored, no crash"
t '! addrs "$WORK/bad" | grep -qE "999|1\.2\.3|not-a"' \
  "no malformed text ever reaches the client as an address"

# ------------------------------------------------- 5. legacy gethostbyname*
# `getent ahosts` resolves without a family filter; python3's
# socket.gethostbyname_ex goes through gethostbyname(). Both must keep the real
# address behind the pin.
pin_to localhost "$PIN_IP"
shim getent ahosts localhost >"$WORK/legacy" 2>/dev/null
rc=$?
t '[ "$rc" = 0 ] && [ "$(first_addr "$WORK/legacy")" = "$PIN_IP" ]' \
  "getent ahosts localhost: pinned address first"
t 'has "$WORK/legacy" 127.0.0.1' \
  "getent ahosts localhost: the real 127.0.0.1 is still returned"

if command -v python3 >/dev/null; then
    shim python3 -c 'import socket; print(",".join(socket.gethostbyname_ex("localhost")[2]))' \
        >"$WORK/ghbn" 2>/dev/null
    t '[ -s "$WORK/ghbn" ] && head -n 1 "$WORK/ghbn" | grep -q "^$PIN_IP" && \
         grep -q "127\.0\.0\.1" "$WORK/ghbn"' \
      "gethostbyname() path (python3): $PIN_IP first, the real 127.0.0.1 still returned"
else
    printf 'SKIP gethostbyname() path -- python3 is not installed here\n'
fi

# ----------------------------------------------------------- 6. two threads
gcc -pthread -O1 -o "$WORK/threads" -x c - <<'EOC' >"$WORK/th.build" 2>&1 \
    || die "building the threads program failed (see $WORK/th.build)"
/* threads (written by this test, not shipped): two threads resolve two
 * DIFFERENT pinned names at the same time. With one shared static hostent --
 * the code before 2026-12-01 -- a thread can see the other thread's h_name or
 * address list, which shows up here as a wrong address or a wrong name. */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <netdb.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct spec { const char *host; const char *want; int iters; };
static volatile int bad;

static void *run(void *arg) {
    struct spec *s = (struct spec *)arg;
    int i;

    for (i = 0; i < s->iters; i++) {
        struct addrinfo hints, *res = NULL;
        struct hostent *he;
        char nb[NI_MAXHOST];

        memset(&hints, 0, sizeof(hints));
        hints.ai_family = AF_INET;
        hints.ai_socktype = SOCK_STREAM;
        res = NULL;
        if (getaddrinfo(s->host, "80", &hints, &res) != 0 || !res) {
            printf("GA-FAIL %s\n", s->host);
            bad = 1;
        } else {
            if (getnameinfo(res->ai_addr, res->ai_addrlen, nb, sizeof(nb), NULL, 0,
                            NI_NUMERICHOST) != 0 || strcmp(nb, s->want) != 0) {
                printf("GA-ADDR host=%s got=%s want=%s\n", s->host, nb, s->want);
                bad = 1;
            }
            freeaddrinfo(res);
        }
        he = gethostbyname(s->host); /* the non-reentrant, shared-buffer API */
        if (!he || !he->h_addr_list || !he->h_addr_list[0]) {
            printf("GHBN-FAIL %s\n", s->host);
            bad = 1;
        } else if (strcmp(he->h_name, s->host) != 0) {
            printf("GHBN-NAME got=%s want=%s\n", he->h_name, s->host);
            bad = 1;
        } else if (!inet_ntop(AF_INET, he->h_addr_list[0], nb, sizeof(nb)) ||
                   strcmp(nb, s->want) != 0) {
            printf("GHBN-ADDR host=%s got=%s want=%s\n", s->host, nb, s->want);
            bad = 1;
        }
    }
    return NULL;
}

int main(int argc, char **argv) {
    pthread_t t1, t2;
    struct spec a, b;

    if (argc < 5)
        return 2;
    a.host = argv[1];
    a.want = argv[2];
    a.iters = atoi(argv[4]);
    b.host = argv[3];
    b.want = argc > 5 ? argv[5] : argv[2];
    b.iters = a.iters;
    if (a.iters <= 0)
        a.iters = b.iters = 50;
    pthread_create(&t1, NULL, run, &a);
    pthread_create(&t2, NULL, run, &b);
    pthread_join(t1, NULL);
    pthread_join(t2, NULL);
    printf("%s\n", bad ? "CORRUPT" : "CLEAN");
    return bad ? 1 : 0;
}
EOC

if [ -n "$HOST2" ]; then
    printf 'localhost %s\n%s %s\n' "$PIN_IP" "$HOST2" "$PIN_IP2" >"$PIN"
    shim "$WORK/threads" localhost "$PIN_IP" "$HOST2" "$ITERS" "$PIN_IP2" >"$WORK/th" 2>&1
    rc=$?
    t '[ "$rc" = 0 ] && grep -qxF CLEAN "$WORK/th"' \
      "two threads resolving localhost and $HOST2 at once: no crossed-over results ($ADDR2 real answer kept)"
else
    printf 'SKIP two different pinned names -- /etc/hosts has no second IPv4 name on this box\n'
    printf 'localhost %s\n' "$PIN_IP" >"$PIN"
    shim "$WORK/threads" localhost "$PIN_IP" localhost "$ITERS" >"$WORK/th" 2>&1
    rc=$?
    t '[ "$rc" = 0 ] && grep -qxF CLEAN "$WORK/th"' \
      "two threads resolving one pinned name at once: results stay consistent (single-name mode)"
fi

# Concurrent clients: every debug line must arrive whole, never spliced.
printf 'localhost %s\n' "$PIN_IP" >"$PIN"
: >"$WORK/conc.err"
i=0
while [ "$i" -lt 6 ]; do
    shimdbg getent ahostsv4 localhost >/dev/null 2>>"$WORK/conc.err" &
    i=$((i + 1))
done
wait
t '[ "$(grep -c "^libpin: host=localhost pinned=1 appended=1$" "$WORK/conc.err")" = 6 ] && \
     [ "$(grep -c "^libpin: " "$WORK/conc.err")" = 6 ]' \
  "6 concurrent clients: 6 complete debug lines, none interleaved or torn"

printf '%s\n' "---- $fails failure(s) ----"
[ "$fails" = 0 ] || exit 1
exit 0
