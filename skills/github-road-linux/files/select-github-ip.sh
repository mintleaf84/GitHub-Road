#!/bin/bash
# select-github-ip.sh -- Linux port of GitHub-Road's "verify + pick best IP" core.
#
# For each managed host:
#   1. seed candidates in TIERS and interleave them (never concatenate them):
#        a. the learned pool -- addresses recent runs verified, each with a
#           last_ok timestamp (GITHUB_ROAD_CANDIDATES_FILE)
#        b. the addresses GitHub publishes itself (GET https://api.github.com/meta)
#        c. the local DNS answer, read with the preload shim UNSET, otherwise it
#           echoes our own pin back at us (self-referential, not evidence)
#        d. DoH answers from public resolvers (the local resolver is often exactly
#           the broken part, so getent alone is untrusted)
#        e. the hardcoded fallback pool
#      The tiers are round-robined and GITHUB_ROAD_FRESH_MIN slots per run are
#      always reserved for the fresh tiers b-e. Why: measured 2026-12-01 on this
#      box the learned pool held 38 entries frozen since October and saturated the
#      old 16-slot budget, so b/c/d/e were never probed at all -- stale guesses
#      permanently outranked every live answer.
#   2. probe every candidate IP (real HTTPS over TLS via curl --resolve) and ask
#      whether it actually *serves that host*, not whether it returns a status.
#      Only syntactically valid IPv4 (four octets, each 0-255) may be probed, and
#      DoH answers must be A records in the Answer section. A sample also has to
#      have COMPLETED: curl's own exit status is checked, because a transfer cut off
#      by --max-time still prints http_code=200 with a partial body, and that is how
#      a stalled edge used to earn "best 5/5, median 10.002s" at MAX_TIME=10s
#      (GITHUB_ROAD_REQUIRE_COMPLETE_TRANSFER, and the measurements at its #SRC).
#   3. rank the usable addresses by (git-endpoint desc, successes+hysteresis desc,
#      MEDIAN latency of the successes asc); a PRIMARY pin needs at least
#      GITHUB_ROAD_MIN_OK successes; addresses that answered at all but with fewer
#      successes may only be appended after the primaries as backups (a 0/5 address
#      is dead, not a backup); write up to GITHUB_ROAD_PIN_COUNT per host.
#   4. if nothing reaches GITHUB_ROAD_MIN_OK, KEEP the previous pins for that host
#      (marked stale) instead of falling back to DNS -- on these networks DNS is
#      the broken part, so falling back to it would turn a slow link into a total
#      outage. The first time a host goes stale is recorded in the host-state file
#      so the pin header states the real outage start, and pins that stay stale
#      for GITHUB_ROAD_STALE_TTL_DAYS are dropped instead of lingering forever.
#   5. append every address this run *verified* to the learned pool together with
#      a last_ok timestamp; entries not verified for GITHUB_ROAD_LEARN_TTL_DAYS
#      are dropped. A pool that froze in October must not occupy the candidate
#      budget forever.
#   6. exit 1 when a host in GITHUB_ROAD_REQUIRED_HOSTS ends the run without a
#      usable pin and log a FAIL line naming it -- that is what lets fix-now.sh
#      and the cron entry notice breakage at all.
#   7. mirror the pins into git's http.curloptResolve (git >= 2.37), which reaches
#      git from ANY shell, while the LD_PRELOAD hook only reaches shells that
#      sourced it.
#
# Two run modes, ONE pipeline:
#     select-github-ip.sh                full selection -- every candidate tier.
#     select-github-ip.sh --revalidate   cheap re-check of the addresses already in
#                                        the pin file plus a bounded few recently
#                                        verified alternates. No api.github.com
#                                        /meta call, no DoH, no fresh DNS, so it
#                                        costs seconds instead of the measured
#                                        253-301 s of a full round, and can run 6x
#                                        more often. Ranking, MIN_OK, hysteresis,
#                                        pin format, lock and exit codes are the
#                                        same code, not a copy of it. If a host in
#                                        GITHUB_ROAD_REQUIRED_HOSTS ends such a
#                                        pass without a verified address, this
#                                        process runs a full pass immediately
#                                        ("escalate:" in the log) -- a cheap check
#                                        must never become a way to freeze a bad
#                                        pin. The "RUN MODE" block just above
#                                        run_pass() carries the measurements that
#                                        made this necessary.
#
# Several IPs per host are kept on purpose, and not as a nicety: libpin.so hands
# them to the client as a failover list. Measured 2026-12-01: pinning exactly ONE
# address for github.com made every client fail (curl exit 000, git ls-remote died
# after a 31 s connect), while pinning TWO (dead one first) made the very same
# command succeed through automatic failover in 25 s.
#
# Why "HTTP 200" is not an acceptable answer (measured, not theoretical):
# some GitHub Azure IPs are load-balancer health endpoints that reply to *every*
# path with 200 + text/plain "OK" (4 bytes) and a valid *.github.com certificate.
# Ranking on the status code alone pins one of those as the primary address, and
# then every real client breaks while `curl -I https://github.com` still looks
# green. Each host therefore declares what a genuine reply must look like, in
# HOST_PROBE below: "<path>:<accepted statuses>:<required content-type>:<max-time>".
#
# Why the git endpoint needs its own probe as well: git negotiates over
# …/<repo>.git/info/refs?service=…, which is a different code path from the web
# root, so an IP can serve real HTML at / and still not serve git. The failure
# happens at the protocol layer *after* a successful TLS connection, so the
# addrinfo failover in libpin.so cannot recover from it -- the first pinned IP is
# the one git talks to. Git hosts are therefore ranked on the git endpoint, and
# an IP that fails it is demoted behind any IP that passes, however fast it is.
# Without that check git fails with
#   fatal: '<url>' does not appear to be a git repository
# while curl and the REST API work perfectly.
#
# Why a learned pool at all: the hardcoded pools are a snapshot that nobody
# refreshes on a running machine, and DoH -- the thing that would replace them --
# is itself a reachability question (on the machine this was written on, two of
# the three providers answer and Cloudflare does not). Without persistence, an IP
# that was proven good once silently disappears the moment DoH stops naming it.
# So the learned pool keeps priority *within* the remaining budget: measured truth
# outranks any guess -- but it no longer gets to claim the whole budget.
#
# Cost of a run (measured on this box 2026-12-01, so the budgets below are not
# guesses): the unbounded version took 71 s wall time, and the log shows 58-98 s,
# because up to 6 hosts x 16 candidates x 7 requests were in flight at once. A
# *working* git-endpoint probe alone took 6.75 s through an edge whose web root
# answered in 0.4 s, so the old --max-time 10 truncated genuine traffic and turned
# working paths into false negatives (6 s "failures"). Hence: bounded fan-out
# (GITHUB_ROAD_PARALLEL), per-probe-path budgets, and a wall-time line logged on
# every run so "is it slow?" is answerable from the log. Measured cost after these
# changes: 94-97 candidate probes per full pass, 222-353 s wall time at PARALLEL=8
# while the link was degraded (log 16:41:56=222s, 16:21:51=253s, 17:02:41=268s,
# 17:23:05=353s). An earlier version of this comment claimed the run
# finishes "in seconds"; it does not, and the 71 s figure it was based on came
# from a version that was cutting the same probes short -- which is also the reason
# a cut-off transfer must not count as an answer (see REQUIRE_COMPLETE in CONFIG).
# The cadence problem is answered by the cheap --revalidate pass (69-104 s for
# 27-28 candidates), not by making a full pass cheaper.
#
# The winning IPs are written to the pin file read by libpin.so, so no root and
# no /etc/hosts edit is required.
#
# Env overrides (every default lives in the CONFIG block below, with its unit and
# a #SRC: provenance; no tunable is set anywhere else in this file):
#   paths
#     GITHUB_ROAD_PIN              pin file path   (default ~/.hermes/github-pin)
#     GITHUB_ROAD_CANDIDATES_FILE  learned IP pool (default ~/.hermes/github-candidates)
#     GITHUB_ROAD_HOST_STATE       per-host outage/give-up bookkeeping
#                                (default ~/.hermes/github-host-state)
#     GITHUB_ROAD_LOG              log path        (default ~/.hermes/github-road.log)
#     GITHUB_ROAD_LOG_ROTATE_BYTES rotate the log past this many bytes, keeping one
#                                previous file as $LOG.1                  (default 1 MiB)
#     GITHUB_ROAD_LOCK_FILE        single-instance lock path (default <pin dir>/.github-road-select.lock)
#     GITHUB_ROAD_LOCK_WAIT        seconds to wait for that lock; 0 = skip the run if
#                                another selection is already running     (default 0 s)
#     GITHUB_ROAD_GIT_RESOLVE      0 disables the http.curloptResolve output (default 1)
#     GITHUB_ROAD_GIT_RESOLVE_LIST list of entries set in git config (for uninstall)
#   probe timing and fan-out (seconds / counts)
#     GITHUB_ROAD_CONNECT_TIMEOUT  curl connect timeout for every probe      (default 3 s)
#     GITHUB_ROAD_MAX_TIME         curl max time for HTML/JSON root probes   (default 10 s)
#     GITHUB_ROAD_GIT_MAX_TIME     curl max time for git + payload paths     (default 20 s)
#     GITHUB_ROAD_DOH_CONNECT_TIMEOUT
#     GITHUB_ROAD_DOH_MAX_TIME     connect / total budget for one DoH resolver (default 2 s / 4 s)
#     GITHUB_ROAD_META_CONNECT_TIMEOUT
#                                connect timeout for api.github.com/meta      (default 2 s)
#     GITHUB_ROAD_GIT_PROBE_BYTES  bytes of the git-endpoint reply that are inspected (default 512 B)
#     GITHUB_ROAD_PROBES           service probes per candidate              (default 5)
#     GITHUB_ROAD_GIT_PROBES       git-endpoint probes per candidate on git hosts (default 3)
#     GITHUB_ROAD_MIN_BODY         bytes a reply must exceed to count as real (default 64 B)
#     GITHUB_ROAD_PARALLEL         concurrent candidate probes               (default 8)
#     GITHUB_ROAD_REQUIRE_COMPLETE_TRANSFER
#                                1 = a sample counts only if curl completed the transfer
#                                  inside its budget; 0 = judge the reply fields only
#                                  (default 1)
#   candidate budget per host (counts)
#     GITHUB_ROAD_MAX_CANDIDATES   candidate IPs probed per host             (default 24)
#     GITHUB_ROAD_MAX_LEARNED      IPs kept per host in the learned pool     (default 12)
#     GITHUB_ROAD_FRESH_MIN        slots reserved for DoH/meta/DNS/fallback  (default 8)
#     GITHUB_ROAD_META_MAX         addresses taken from api.github.com/meta per host (default 12)
#     GITHUB_ROAD_META_SAMPLE      addresses sampled out of each prefix broader than /24 (default 8)
#     GITHUB_ROAD_META_ENUM_PREFIX_MIN
#                                prefixes at least this specific are enumerated in full (default /24)
#     GITHUB_ROAD_DNS_MAX          local resolver answers used               (default 4)
#   cheap revalidation (--revalidate)
#     GITHUB_ROAD_REVALIDATE_EXTRA learned-pool alternates probed per host, on top
#                                of the addresses already in the pin file         (default 4)
#   selection policy (counts)
#     GITHUB_ROAD_MIN_OK           successes required for a primary pin      (default 2)
#     GITHUB_ROAD_PIN_HYSTERESIS   ok-count bonus for the current pins       (default 1)
#     GITHUB_ROAD_PIN_COUNT        IPs written per host, best first          (default 3)
#                                (GITHUB_ROAD_TOP_K is still read as the old name)
#   persistence and give-up (days / rounds)
#     GITHUB_ROAD_LEARN_TTL_DAYS   drop pool entries unverified this long    (default 3 d)
#     GITHUB_ROAD_STALE_TTL_DAYS   drop a host's stale pins after this long  (default 7 d)
#     GITHUB_ROAD_GIVEUP_AFTER     all-failed rounds before pausing a host   (default 10)
#     GITHUB_ROAD_GIVEUP_DAYS      how long a given-up host is not probed    (default 7 d)
#   host sets and output
#     GITHUB_ROAD_HOSTS            hosts to manage (see HOSTS below)
#     GITHUB_ROAD_REQUIRED_HOSTS   hosts whose failure makes this script exit 1
#                                (default "github.com api.github.com")
#     GITHUB_ROAD_GIT_HOSTS        hosts that serve git protocol (default github.com)
#     GITHUB_ROAD_GIT_PROBE_REPO   public repo used for the git endpoint probe (default git/git)
#     GITHUB_ROAD_QUIET            1 = no stdout, log only
set -u

# =============================================================================
# CONFIG -- every tunable of this script, in one place, each with its unit and a
# #SRC: provenance for its default. Units used below: s = seconds, B = bytes,
# n = a dimensionless count, d = days, /N = a CIDR prefix length.
# Every value here is overridable by the env var named in the header; a line
# marked DERIVED is computed FROM the constants above it and is deliberately not
# separately overridable (two knobs for one decision is how they drift apart).
#
# Deliberately NOT overridable, listed here so no function body carries a bare
# number: the IPv4/HTTPS facts (IPV4_*, HTTPS_PORT) and the git version encoding
# (GIT_VER_MINOR_SCALE + GIT_RESOLVE_MIN_VER). Structural indices in commands --
# head -n 1 (first record), awk NR==1, printf %.3f (millisecond display), sort
# keys -- are part of what the data layout means, not something to tune.
# =============================================================================

# --- paths ------------------------------------------------------------------
PIN_FILE="${GITHUB_ROAD_PIN:-$HOME/.hermes/github-pin}"
CAND_FILE="${GITHUB_ROAD_CANDIDATES_FILE:-$HOME/.hermes/github-candidates}"
HOST_STATE="${GITHUB_ROAD_HOST_STATE:-$HOME/.hermes/github-host-state}"
GIT_RESOLVE_LIST="${GITHUB_ROAD_GIT_RESOLVE_LIST:-$HOME/.hermes/github-road-git-resolve.list}"
LOG="${GITHUB_ROAD_LOG:-$HOME/.hermes/github-road.log}"
LOG_ROTATE_BYTES="${GITHUB_ROAD_LOG_ROTATE_BYTES:-1048576}"  #SRC: this box's log grew to 30 KiB in about six weeks of 30-minute runs, so 1 MiB holds roughly two years in two files
# Single instance: cron + daemon + `ghr` retry + a manual fix-now can all start a
# selection at the same moment. See the SINGLE INSTANCE section for the behaviour.
LOCK_DIR="$(dirname "$PIN_FILE")"                            # DERIVED: the lock sits next to the pin file
LOCK_FILE="${GITHUB_ROAD_LOCK_FILE:-$LOCK_DIR/.github-road-select.lock}"
LOCK_WAIT="${GITHUB_ROAD_LOCK_WAIT:-0}"                     # n s to wait for that lock; 0 = skip the run if another selection holds it
# Message marker, NOT a tunable: the lock-busy path exits 0 by design, so an
# interactive caller (fix-now.sh, ghr) cannot learn "no re-selection happened"
# from the exit code -- it greps this token instead. If you change it here you
# must change it in those two scripts too (they keep their own copy).
LOCK_BUSY_TOKEN="lock-busy"

# --- probe timing and fan-out (s / B / n) ------------------------------------
CONNECT_TIMEOUT="${GITHUB_ROAD_CONNECT_TIMEOUT:-3}"     #SRC: a live edge finishes the TCP handshake well under 1 s (measured 0.4 s web root on this box); 3 s is enough to call an address dead
MAX_TIME="${GITHUB_ROAD_MAX_TIME:-10}"                  #SRC: HTML/JSON roots on this box answer in <= 0.4 s when the edge works; 10 s is 25x that margin
GIT_MAX_TIME="${GITHUB_ROAD_GIT_MAX_TIME:-20}"          #SRC: measured 6.75 s for a WORKING git-endpoint probe through an edge whose web root answered in 0.4 s -- the old 10 s cap cut real git traffic into false negatives. Single source for BOTH the payload paths in HOST_PROBE below and the git-endpoint probe in probe_git().
DOH_CONNECT_TIMEOUT="${GITHUB_ROAD_DOH_CONNECT_TIMEOUT:-2}"  #SRC: kept at the previous budget on purpose: a reachable resolver answers in well under 1 s, a blocked one hangs to the timeout (Cloudflare does not answer at all on the machine this was written on) -- the fresh-slot floor (FRESH_MIN) is what guarantees their answers get used, not a longer timeout
DOH_MAX_TIME="${GITHUB_ROAD_DOH_MAX_TIME:-4}"           #SRC: same reasoning as DOH_CONNECT_TIMEOUT; 2 s/4 s is the budget of ONE provider, and dns_seed() asks DOH_PROVIDERS in sequence
META_CONNECT_TIMEOUT="${GITHUB_ROAD_META_CONNECT_TIMEOUT:-2}"  #SRC: measured 2026-12-01 -- api.github.com answered 200 in 0.37 s the whole time github.com was failing, i.e. the control plane is not the part that is broken, so its connect budget stays short
GIT_PROBE_BYTES="${GITHUB_ROAD_GIT_PROBE_BYTES:-512}"   #SRC: law: the service advertisement is the FIRST pkt-line of the response ("001e# service=git-upload-pack\n"); 512 B covers it plus the headers that probe_git() also checks, without downloading an advertisement for a large repo
PROBES="${GITHUB_ROAD_PROBES:-5}"                       # n service probes per candidate
GIT_PROBES="${GITHUB_ROAD_GIT_PROBES:-3}"               #SRC: with only 2 repeats a single lucky pkt-line was enough to rank an address as a git edge; 3 gives a majority to compare against
MIN_BODY="${GITHUB_ROAD_MIN_BODY:-64}"                  # B: a reply must exceed this to count as real (the LB health endpoints answer 4 B "OK")
PARALLEL="${GITHUB_ROAD_PARALLEL:-8}"                   # n concurrent candidate probes #SRC: replaces the unbounded fan-out that measured 71 s wall time; 8 concurrent TLS handshakes keeps the run short without hammering one edge
# --- what counts as an answered probe (n: 1 = strict, 0 = lenient) -----------
# A sample counts toward ok only when curl itself completed the transfer inside its
# budget. Without this, "--max-time cut the transfer off" is indistinguishable from
# "the edge answered": curl still prints http_code=200, a content-type, a partial
# body and time_total == the budget, so a stalled edge scores a full set of
# "successes" at exactly the budget and clears MIN_OK as a PRIMARY pin.
# #SRC: measured 2026-12-01 in this box's own log -- 16:17:34 "pick github.com ->
# 140.82.114.4 140.82.112.3 140.82.112.4 (best 5/5, median 10.002s ...)" and
# 16:41:54 the same shape at median 10.001s, while MAX_TIME=10 s: five samples, all
# five finished AT the limit. Minutes later those addresses failed a git-endpoint
# probe ("curl: (28) Connection timed out"), and a git ls-remote to the first
# connected at TCP level and then produced no bytes in 90 s. "Answered only after
# burning the whole budget" is precisely the address that goes dead between rounds.
# Set to 0 to restore the old lenient rule. Risk of 0: MIN_OK becomes a count of
# "answered eventually", which is what produced the two picks above -- and the
# ranking's median-latency tiebreak cannot save it, because both are still PRIMARY
# candidates and a degraded link has nothing better to offer in the same run.
# No new latency threshold is introduced: the judgement is curl's own exit status
# against the budgets already in this block (CONNECT_TIMEOUT / MAX_TIME /
# GIT_MAX_TIME), per /root/uspex-re/ANTI_OVERFIT_RULES.md R1 (named constant +
# provenance, no duplicated values).
# Cost interaction, with the numbers this box measures: a cheap pass costs 69-132 s
# for 27-28 candidates (log 17:32:54 "revalidate: run wall 69s (candidates probed:
# 28)", 17:49:59 "104s (candidates probed: 27)", 18:27:24 "total wall 132s"), a full
# round 222-353 s for 97 candidates (16:41:56, 16:21:51, 17:02:41, 17:23:05). A
# stricter pass escalates MORE often -- cheap pass finds nothing usable -> full pass
# -- i.e. it trades more full rounds (and their probe traffic) for pins that are less
# likely to be dead minutes later. Note the probe cost itself does not change: a
# candidate that is now rejected for hitting the budget still took the whole budget
# (MAX_TIME/GIT_MAX_TIME) to reject. Keeping the previous pins marked stale is the
# designed fallback when nothing usable exists; the give-up counter counts rounds
# with no *usable* answer, so a permanently-at-budget host can also be paused.
REQUIRE_COMPLETE="${GITHUB_ROAD_REQUIRE_COMPLETE_TRANSFER:-1}"

# --- candidate budget per host (n) -------------------------------------------
MAX_CAND="${GITHUB_ROAD_MAX_CANDIDATES:-24}"            #SRC: the union this box can actually produce (learned 12 + meta 12 + DNS 4 + DoH + fallback 18) is larger than the old 16 cap, which is what starved the fresh tiers. Cost measured 2026-12-01: 94-97 candidates per full pass, 222-353 s wall at PARALLEL=8 on a degraded link (log 16:41:56=222s, 16:21:51=253s, 17:02:41=268s, 17:23:05=353s) -- the old unbounded run logged 71 s but only because --max-time 10 truncated the same probes, so the two numbers are not comparable. GITHUB_ROAD_PARALLEL is the knob; the cheap pass (see REVALIDATE_EXTRA) is what changed the cadence, not this budget.
MAX_LEARNED="${GITHUB_ROAD_MAX_LEARNED:-12}"            # n IPs kept per host in the learned pool
FRESH_MIN="${GITHUB_ROAD_FRESH_MIN:-8}"                 #SRC: audit 2026-12-01 -- MAX_LEARNED=12 inside the old 16-slot budget left 0 probes for meta/DoH/DNS/fallback; 8 guarantees every live tier is exercised on every run
META_MAX="${GITHUB_ROAD_META_MAX:-12}"                  #SRC: docs.github.com/en/rest/meta/meta states these are GitHub's published address ranges, i.e. the authoritative candidate list; 12 per host covers the /32 and /24 entries (the hosted addresses) and still leaves half of MAX_CAND for the other tiers
META_SAMPLE="${GITHUB_ROAD_META_SAMPLE:-8}"             #SRC: prefixes shorter than /24 (a /16 is 65536 addresses) cannot be enumerated without starving every other tier; 8 sampled addresses each
META_ENUM_PREFIX_MIN="${GITHUB_ROAD_META_ENUM_PREFIX_MIN:-24}"  # /N: at or longer than this prefix a block is enumerated in full #SRC: docs.github.com/en/rest/meta/meta publishes the hosted services as /32 and /24 entries; anything broader (a /16 = 65536 addresses) would evict every other tier, so it is sampled with META_SAMPLE instead
DNS_MAX="${GITHUB_ROAD_DNS_MAX:-4}"                     #SRC: an authoritative GitHub edge publishes several A records -- the failover set the resolver already knows; the old code used exactly one

# --- cheap revalidation, --revalidate mode (n) --------------------------------
# How many alternates a cheap pass may try beyond the addresses that are pinned
# right now. The whole point of the mode is that it stays small enough to run
# every few minutes, so this is a cost budget, not a quality dial.
# #SRC: measured 2026-12-01 on this box. A full pass costs 253s (16:21:51, 97
# candidate probes) and 301s (16:17:37) -- a "check the pin again" cycle cannot be
# built out of that. The blockage has a minutes-scale period: the set pinned at
# 16:17 as "best 5/5" failed a git-endpoint probe at ~16:25, i.e. ~8 minutes, and
# at 16:27 an address in that set completed the TCP handshake and then produced no
# bytes for 90s. So the cheap pass must be small: all THREE of those addresses went
# bad together, so the alternates have to be enough to replace a whole PIN_COUNT=3
# set in one pass -> 4 = PIN_COUNT+1, and no more, because every extra candidate
# costs PROBES=5 requests plus, on a dead address, 5xCONNECT_TIMEOUT=3s of pure
# waiting. Result: at most PIN_COUNT+REVALIDATE_EXTRA=7 candidates per host instead
# of MAX_CAND=24 plus the discovery round-trips (meta + 3 DoH providers + getent).
REVALIDATE_EXTRA="${GITHUB_ROAD_REVALIDATE_EXTRA:-4}"   # n learned-pool alternates per host, most recently verified first; 0 = re-check the current pins only

# --- selection policy (n) ----------------------------------------------------
MIN_OK="${GITHUB_ROAD_MIN_OK:-2}"                       #SRC: the pin chosen at 08:57 with "best 1/5" was dead by 10:20 (measured 2026-12-01); one success is not evidence
PIN_HYSTERESIS="${GITHUB_ROAD_PIN_HYSTERESIS:-1}"       #SRC: the log shows a different "best" IP on every single run; +1 ok for the currently pinned addresses removes the tie-flips without hiding a real regression (a fresh address must still match the incumbent's success count)
PIN_COUNT="${GITHUB_ROAD_PIN_COUNT:-${GITHUB_ROAD_TOP_K:-3}}"  #SRC: measured -- 1 pinned IP = every client fails (curl 000, git ls-remote 31 s connect failure); 2 = the same command succeeds via failover in 25 s. 3 = one spare beyond that. GITHUB_ROAD_TOP_K is still honoured as the old name.

# --- persistence and give-up (d / rounds) ------------------------------------
LEARN_TTL_DAYS="${GITHUB_ROAD_LEARN_TTL_DAYS:-3}"      #SRC: the blockage flaps on a minutes scale (default resolver failed 10:20, worked 10:47) -- an address unverified for 3 days carries no evidence, and this box's pool was frozen since October
STALE_TTL_DAYS="${GITHUB_ROAD_STALE_TTL_DAYS:-7}"      #SRC: blockage flaps on a minutes scale, so a full week without one verified answer means the pinned edge is gone, not flapping
GIVEUP_AFTER="${GITHUB_ROAD_GIVEUP_AFTER:-10}"          #SRC: gist.github.com failed 43/43 rounds since October while burning a full candidate budget; 10 rounds of this skill's 30-minute cadence is hours of proof, far longer than the observed minutes-scale flap
GIVEUP_DAYS="${GITHUB_ROAD_GIVEUP_DAYS:-7}"            #SRC: same week-scale reasoning as STALE_TTL_DAYS

# --- unit and protocol constants (NOT tunables) ------------------------------
SECS_PER_DAY=86400                                      #SRC: dimless: 1 d = 86400 s -- the single conversion every *_DAYS knob is multiplied by
SECS_PER_HOUR=3600                                      #SRC: dimless: 1 h = 3600 s, used only to print an outage age in hours
HTTPS_PORT=443                                          #SRC: law: RFC 2818, HTTPS default port -- every --resolve target and http.curloptResolve entry uses it
IPV4_OCTETS=4                                           #SRC: law: RFC 791 -- an IPv4 address is 4 octets (libpin.so only handles A records)
IPV4_OCTET_MAX=255                                      #SRC: law: RFC 791 -- an octet is 8 bits, so 255 is its maximum
IPV4_OCTET_BITS=8                                       #SRC: law: RFC 791 -- 8 bits per octet
IPV4_PREFIX_BITS=32                                     #SRC: law: RFC 4632 -- an IPv4 prefix length is 0-32
DNS_STATUS_NOERROR=0                                    #SRC: law: RFC 1035 + RFC 8484 (DoH JSON) -- rcode 0 = NOERROR; 2/3 are SERVFAIL/NXDOMAIN
DNS_TYPE_A=1                                            #SRC: law: RFC 1035 -- qtype 1 = A (libpin.so only handles A records)
HTTP_OK_STATUS=200                                      #SRC: law: RFC 9110 -- 200 OK is the only reply accepted as "this edge really serves the path" (a 301 body is empty, and the LB health endpoints answer 200 + 4 bytes, which MIN_BODY rejects); it is a protocol fact, not a per-host setting, so HOST_PROBE writes it through this name
GIT_VER_MINOR_SCALE=100                                 #SRC: dimless: versions are compared as major*100+minor so 2.37 -> 237 = GIT_RESOLVE_MIN_VER
GIT_RESOLVE_MIN_VER=237                                 #SRC: http.curloptResolve was introduced in git 2.37 (git help config); this box runs git 2.43 and a -c http.curloptResolve fetch succeeded in 1 s while the default resolver failed
# curl(1) EXIT CODES -- the transport facts probe() and probe_git() judge a sample
# by. They are not tunables and no new latency threshold is implied: 0 means the
# transfer completed inside the budget that CONFIG already declares.
CURL_EXIT_OK=0                                          #SRC: curl(1) "EXIT CODES": 0 = success, the whole transfer completed
CURL_EXIT_WRITE_ERROR=23                                #SRC: curl(1) "EXIT CODES": 23 = write error. For probe_git() this is OUR OWN doing: `head -c "$GIT_PROBE_BYTES"` closes the pipe on purpose, so curl cannot finish writing; treating it as a failure would call every healthy git edge broken, and accepting it also proves the reply was at least GIT_PROBE_BYTES long. It cannot occur for probe() (-o /dev/null, no pipe), so allowing it there changes nothing.
CURL_EXIT_TIMEOUT=28                                    #SRC: curl(1) "EXIT CODES": 28 = operation timed out, i.e. --max-time / --connect-timeout was consumed; this is the exact code the live log hit at 16:25 ("curl: (28) Connection timed out")

# --- host sets and output ----------------------------------------------------
GIT_HOSTS="${GITHUB_ROAD_GIT_HOSTS:-github.com}"
GIT_REPO="${GITHUB_ROAD_GIT_PROBE_REPO:-git/git}"
GIT_RESOLVE="${GITHUB_ROAD_GIT_RESOLVE:-1}"
REQUIRED_HOSTS="${GITHUB_ROAD_REQUIRED_HOSTS:-github.com api.github.com}"
HOSTS="${GITHUB_ROAD_HOSTS:-github.com api.github.com raw.githubusercontent.com objects.githubusercontent.com codeload.github.com gist.github.com}"
QUIET="${GITHUB_ROAD_QUIET:-0}"

NOW="$(date +%s)"
START_WALL="$NOW"

# Fallback pools (GitHub Azure-Asia + US, Fastly for raw/objects/gist).
# These are the LAST tier now, behind GitHub's own published addresses: a running
# machine should discover its edges via api.github.com/meta and DoH instead of
# trusting this snapshot. They stay as the safety net for when every control plane
# is unreachable too. To refresh manually: resolve the host via any working
# resolver and curl --resolve each answer.
# 20.205.243.165 is kept here even though it no longer answers github.com: it is
# one of the few that really serves codeload archives.
GITHUB_CANDIDATES="140.82.112.4 20.205.243.169 140.82.114.4 20.205.243.168 140.82.121.4 20.205.243.166 20.205.243.170 20.27.177.113 20.27.177.114 20.27.177.115 20.27.177.116 140.82.112.3 140.82.113.3 140.82.113.4 140.82.114.3 140.82.116.3 140.82.121.3 20.205.243.165"
API_CANDIDATES="140.82.112.6 140.82.113.6 140.82.114.6 140.82.116.6 140.82.121.6 20.205.243.168 20.205.243.169"
FASTLY_CANDIDATES="185.199.108.133 185.199.109.133 185.199.110.133 185.199.111.133"

# DoH resolvers, "<hostname>:<pinned-IPv4>" per entry. curl pins each resolver to
# a known IP via --resolve (so a poisoned local DNS cannot redirect the DoH query
# itself) while keeping TLS certificate validation. The per-provider budget is
# DOH_CONNECT_TIMEOUT / DOH_MAX_TIME above -- not a separate number here.
DOH_PROVIDERS="dns.alidns.com:223.5.5.5 cloudflare-dns.com:1.1.1.1 doh.pub:1.12.12.12"

# --- what a genuine reply looks like, per host -------------------------------
# "<probe path>:<accepted statuses, comma separated>:<required content-type>:<max-time>"
# This table is the single place a per-host expectation is written. Its two
# numeric columns are not new numbers: the accepted status is HTTP_OK_STATUS and
# the max-time is always one of the two budgets above -- HTML/JSON roots get
# MAX_TIME, payload paths get GIT_MAX_TIME -- so changing a timeout in CONFIG
# cannot leave this table out of sync.
# Unlisted hosts default to "/:200:" (HTML/JSON root budget = MAX_TIME) plus the
# MIN_BODY floor, which alone already rejects the 4-byte "OK" health endpoints.
#   github.com   web root is HTML; a text/plain reply is a stub, not GitHub
#   api.github.com   the REST root is JSON
#   codeload.github.com / gist.github.com / raw.githubusercontent.com
#     the root tells you nothing: an IP that downloads real archives answers "/"
#     with an empty 301, while one that 400s on every real request answers with
#     GitHub's HTML error page. So each of these is probed on the exact thing it
#     exists to serve, using small stable public paths. Those payload paths get the
#     GIT_MAX_TIME budget (#SRC: measured 6.75 s for a working git/object transfer
#     through an edge whose root answered in 0.4 s); the HTML/JSON roots get
#     MAX_TIME.
# Redirects are deliberately not accepted: a redirect body is empty, which the
# MIN_BODY floor would also reject, and only a real 200 proves the service.
declare -A HOST_PROBE=(
    [github.com]="/:$HTTP_OK_STATUS:text/html:$MAX_TIME"
    [api.github.com]="/:$HTTP_OK_STATUS:application/json:$MAX_TIME"
    [codeload.github.com]="/octocat/Hello-World/tar.gz/refs/heads/master:$HTTP_OK_STATUS:application/x-gzip:$GIT_MAX_TIME"
    [raw.githubusercontent.com]="/git/git/master/README.md:$HTTP_OK_STATUS:text/plain:$GIT_MAX_TIME"
    [gist.github.com]="/:$HTTP_OK_STATUS:text/html:$MAX_TIME"
)

# objects.githubusercontent.com only ever issues signed URLs, so there is nothing
# stable to probe. It is the same Fastly anycast edge as raw, so it reuses the
# IPs that passed raw's file probe instead of burning its own candidate budget.
# The aliased host must appear before its alias in HOSTS.
declare -A HOST_ALIAS=(
    [objects.githubusercontent.com]='raw.githubusercontent.com'
)

say() { [ "$QUIET" = 1 ] || printf '%s\n' "$*"; }
log() {
    mkdir -p "$(dirname "$LOG")" 2>/dev/null
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >>"$LOG" 2>/dev/null
}

# Keep one previous log file; the run appends to the log on every cron tick, so
# without this the only way to see an old outage is to truncate by hand.
rotate_log() {
    local sz
    [ -f "$LOG" ] || return 0
    sz="$(wc -c <"$LOG" 2>/dev/null || echo 0)"
    case "$sz" in ''|*[!0-9]*) return 0 ;; esac
    [ "$sz" -gt "$LOG_ROTATE_BYTES" ] || return 0
    if mv -f "$LOG" "$LOG.1" 2>/dev/null; then
        # log() and not printf: the caller must not hold the old file open, or the
        # notice itself would end up inside the archived copy.
        log "rotate $LOG: $sz bytes > $LOG_ROTATE_BYTES, moved to $LOG.1 (one previous file kept)"
    fi
}

fmt_ts() { # unix epoch -> human stamp; degrades to the raw epoch on non-GNU date
    local t="${1:-0}" out
    out="$(date -d "@$t" '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" || out=""
    [ -n "$out" ] || out="epoch $t"
    printf '%s' "$out"
}

num() { # $1 -> $1 if it is a non-negative integer, else empty
    case "${1:-}" in ''|*[!0-9]*) printf '' ;; *) printf '%s' "$1" ;; esac
}

# Strict IPv4: the number of octets and their maximum are the protocol constants
# in CONFIG (IPV4_OCTETS / IPV4_OCTET_MAX). libpin.so only understands
# dotted-quad A records, and the old check ("anything that is not all digits and
# dots") let 999.1.1.1 and 1.2.3 through.
valid_ipv4() {
    local ip="${1:-}" o
    [ -n "$ip" ] || return 1
    case "$ip" in *[!0-9.]*|*..*|.*) return 1 ;; esac
    local IFS='.'
    set -- $ip
    [ "$#" = "$IPV4_OCTETS" ] || return 1
    for o in "$@"; do
        case "$o" in ''|*[!0-9]*) return 1 ;; esac
        [ "${#o}" -le "${#IPV4_OCTET_MAX}" ] || return 1     # DERIVED: no octet has more digits than 255 does
        [ "$o" -le "$IPV4_OCTET_MAX" ] || return 1
    done
    return 0
}

filter_ipv4() { # $1 = whitespace separated list -> one valid IPv4 per line
    local x
    for x in $1; do valid_ipv4 "$x" && printf '%s\n' "$x"; done
}

# --- learned pool -------------------------------------------------------------
# "<hostname> <ip> <last_ok-unix-epoch>" per line, comments still ignored, and
# still editable by hand: an untimestamped line is treated as "hand-added right
# now" and gets stamped the next time the pool is written, so pasting a known-good
# address keeps working as an explicit override.
declare -A LEARNED=()      # host -> ordered IPv4 list (space separated, trailing space)
declare -A LEARNED_TS=()   # "host ip" -> last_ok epoch
LEARNED_HOST_ORDER=""
LEARNED_DIRTY=0

load_learned() {
    [ -f "$CAND_FILE" ] || return 0
    local h ip ts age dropped=0
    while read -r h ip ts _; do
        case "$h" in ''|\#*) continue ;; esac
        valid_ipv4 "$ip" || continue
        ts="$(num "$ts")"
        [ -n "$ts" ] || ts="$NOW"        # hand-added line: no evidence, treat as fresh intent
        age=$((NOW - ts))
        if [ "$age" -gt "$((LEARN_TTL_DAYS * SECS_PER_DAY))" ]; then
            dropped=$((dropped + 1))
            continue
        fi
        [ -n "${LEARNED[$h]:-}" ] || LEARNED_HOST_ORDER="$LEARNED_HOST_ORDER $h"
        LEARNED[$h]="${LEARNED[$h]:-}$ip "
        LEARNED_TS["$h $ip"]="$ts"
    done <"$CAND_FILE"
    if [ "$dropped" != 0 ]; then
        # One line per run, not one per entry: the point is that the pool shrank.
        log "learned pool: dropped $dropped entr$([ "$dropped" = 1 ] && echo y || echo ies) unverified for > ${LEARN_TTL_DAYS}d (GITHUB_ROAD_LEARN_TTL_DAYS)"
        LEARNED_DIRTY=1
    fi
}

# Fold the addresses this run VERIFIED (>= MIN_OK successes) in front of what is
# already known for that host, newest last_ok first, capped per host.
merge_learned() { # $1 = host, $2 = verified IPs (space separated)
    local h="$1" new="$2" ip seen=" " uniq="" kept prev
    case "$2" in *[![:space:]]*) ;; *) return 0 ;; esac   # nothing verified
    for ip in $new; do LEARNED_TS["$h $ip"]="$NOW"; done
    for ip in ${LEARNED[$h]:-} $new; do
        case " $seen " in *" $ip "*) continue ;; esac
        seen="$seen$ip "
        uniq="${uniq}${LEARNED_TS["$h $ip"]:-$NOW} $ip"$'\n'
    done
    kept="$(printf '%s' "$uniq" | sort -k1,1nr | head -n "$MAX_LEARNED" | awk '{printf "%s ", $2}')"
    prev="${LEARNED[$h]:-}"
    [ "$prev" != "$kept " ] && LEARNED_DIRTY=1
    LEARNED[$h]="$kept "
    case " $LEARNED_HOST_ORDER " in *" $h "*) ;; *) LEARNED_HOST_ORDER="$LEARNED_HOST_ORDER $h" ;; esac
}

write_learned() {
    [ "$LEARNED_DIRTY" = 1 ] || return 0
    mkdir -p "$(dirname "$CAND_FILE")" 2>/dev/null || return 0
    local cand_tmp
    cand_tmp="$(mktemp "$(dirname "$CAND_FILE")/.gh-cand.XXXXXX" 2>/dev/null)" || cand_tmp=""
    if [ -z "$cand_tmp" ]; then say "[!!] cannot write learned pool: $CAND_FILE"; return 0; fi
    {
        printf '# learned by select-github-ip.sh: addresses verified in a past run\n'
        printf '# format: <hostname> <ip> <last_ok-unix-epoch>  -- seeded first among candidates;\n'
        printf "# entries unverified for GITHUB_ROAD_LEARN_TTL_DAYS=%sd are dropped; an untimestamped\n" "$LEARN_TTL_DAYS"
        printf '# line counts as hand-added right now (safe to edit by hand)\n'
        local lh lip
        for lh in $LEARNED_HOST_ORDER; do
            for lip in ${LEARNED[$lh]}; do
                printf '%s %s %s\n' "$lh" "$lip" "${LEARNED_TS["$lh $lip"]:-$NOW}"
            done
        done
    } >"$cand_tmp" 2>/dev/null \
        && mv -f "$cand_tmp" "$CAND_FILE" \
        && log "learned pool: $(grep -vc '^#' "$CAND_FILE" 2>/dev/null || echo 0) IPs -> $CAND_FILE" \
        || { say "[!!] cannot write learned pool: $CAND_FILE"; rm -f "$cand_tmp"; }
}

# --- per-host bookkeeping -----------------------------------------------------
# key=value lines, written atomically. Two things the pin file cannot remember on
# its own: when a host FIRST went stale (the pin header used to be re-stamped with
# the current time on every run, so the real outage duration was never recorded),
# and how many all-failed rounds a host has had (gist.github.com failed 43/43
# rounds since October while being probed with a full candidate budget).
declare -A HS_FIRST_STALE=() HS_FAIL_ROUNDS=() HS_SKIP_UNTIL=() HS_SKIP_LOGGED=()
STATE_DIRTY=0

load_host_state() {
    [ -f "$HOST_STATE" ] || return 0
    local k v h
    while IFS='=' read -r k v; do
        case "$k" in ''|\#*) continue ;; esac
        case "$k" in
            *.first_stale) h="${k%.first_stale}"; v="$(num "$v")"; [ -n "$v" ] && HS_FIRST_STALE[$h]="$v" ;;
            *.fail_rounds) h="${k%.fail_rounds}"; v="$(num "$v")"; [ -n "$v" ] && HS_FAIL_ROUNDS[$h]="$v" ;;
            *.skip_until)  h="${k%.skip_until}";  v="$(num "$v")"; [ -n "$v" ] && HS_SKIP_UNTIL[$h]="$v" ;;
            *.skip_logged) h="${k%.skip_logged}"; v="$(num "$v")"; [ -n "$v" ] && HS_SKIP_LOGGED[$h]="$v" ;;
        esac
    done <"$HOST_STATE"
}

write_host_state() {
    [ "$STATE_DIRTY" = 1 ] || return 0
    mkdir -p "$(dirname "$HOST_STATE")" 2>/dev/null || return 0
    local st tmp
    st="$(mktemp "$(dirname "$HOST_STATE")/.gh-state.XXXXXX" 2>/dev/null)" || st=""
    if [ -z "$st" ]; then say "[!!] cannot write host state: $HOST_STATE"; return 0; fi
    {
        printf '# per-host bookkeeping for select-github-ip.sh (safe to edit/delete by hand)\n'
        printf '# <host>.first_stale = unix epoch of the first round without a verified address\n'
        printf '# <host>.fail_rounds = consecutive rounds in which nothing answered\n'
        printf '# <host>.skip_until  = unix epoch until which the host is not probed at all\n'
        local all="" hh
        for hh in ${!HS_FIRST_STALE[@]} ${!HS_FAIL_ROUNDS[@]} ${!HS_SKIP_UNTIL[@]}; do
            case " $all " in *" $hh "*) continue ;; esac
            all="$all $hh"
            printf '%s\n' "$hh"
        done | sort | while read -r hh; do
            # if/fi, not "[ -n … ] && printf": the loop body's exit status is the
            # group's exit status, and a false test here would abort the write.
            if [ -n "${HS_FIRST_STALE[$hh]:-}" ]; then printf '%s.first_stale=%s\n' "$hh" "${HS_FIRST_STALE[$hh]}"; fi
            if [ -n "${HS_FAIL_ROUNDS[$hh]:-}" ]; then printf '%s.fail_rounds=%s\n' "$hh" "${HS_FAIL_ROUNDS[$hh]}"; fi
            if [ -n "${HS_SKIP_UNTIL[$hh]:-}" ]; then printf '%s.skip_until=%s\n' "$hh" "${HS_SKIP_UNTIL[$hh]}"; fi
            if [ -n "${HS_SKIP_LOGGED[$hh]:-}" ]; then printf '%s.skip_logged=%s\n' "$hh" "${HS_SKIP_LOGGED[$hh]}"; fi
        done
    } >"$st" 2>/dev/null && mv -f "$st" "$HOST_STATE" \
        || { say "[!!] cannot write host state: $HOST_STATE"; rm -f "$st"; }
}

# A host that has failed GIVEUP_AFTER rounds in a row is not probed for
# GIVEUP_DAYS. The notice is logged once per give-up window, not on every run.
skipped_host() { # $1 = host -> 0 while it is in a give-up window
    local h="$1" u
    u="${HS_SKIP_UNTIL[$h]:-}"
    [ -n "$u" ] || return 1
    if [ "$NOW" -ge "$u" ]; then
        unset "HS_SKIP_UNTIL[$h]" "HS_SKIP_LOGGED[$h]"
        HS_FAIL_ROUNDS[$h]=0
        STATE_DIRTY=1
        log "resume $h: give-up window over, probing again (fail_rounds reset)"
        return 1
    fi
    if [ "${HS_SKIP_LOGGED[$h]:-}" != "$u" ]; then
        HS_SKIP_LOGGED[$h]="$u"
        STATE_DIRTY=1
        log "skip $h: ${GIVEUP_AFTER} consecutive all-failed rounds, not probing until $(fmt_ts "$u")"
    fi
    return 0
}

# --- probing ------------------------------------------------------------------
candidates_for() {
    case "$1" in
        raw.githubusercontent.com|objects.githubusercontent.com|gist.github.com)
            printf '%s\n' "$FASTLY_CANDIDATES" ;;
        api.github.com)
            printf '%s\n' "$API_CANDIDATES" ;;
        *)
            printf '%s\n' "$GITHUB_CANDIDATES" ;;
    esac
}

# "<path>:<accepted statuses>:<content-type prefix>:<max-time>" for a host. The
# fallback for an unlisted host is "the root page must answer HTTP OK": the
# accepted status and both time budgets are the constants in CONFIG, so the only
# place a per-host expectation is written is HOST_PROBE.
probe_spec() { # $1 = host -> sets SPEC_PATH SPEC_STATUS SPEC_CTYPE SPEC_MAXTIME
    local p s c m
    IFS=':' read -r p s c m <<<"${HOST_PROBE[$1]:-/:$HTTP_OK_STATUS:}"
    SPEC_PATH="$p"
    SPEC_STATUS="${s:-$HTTP_OK_STATUS}"
    SPEC_CTYPE="$c"
    SPEC_MAXTIME="$(num "$m")"
    [ -n "$SPEC_MAXTIME" ] || SPEC_MAXTIME="$MAX_TIME"   # unlisted host = a root probe
}

# Does this reply come from the service we are trying to reach?
answer_ok() { # $1 = host, $2 = code, $3 = content_type, $4 = size -> 0 if genuine
    probe_spec "$1"
    case ",$SPEC_STATUS," in *",$2,"*) ;; *) return 1 ;; esac
    if [ -n "$SPEC_CTYPE" ]; then
        case "$3" in "$SPEC_CTYPE"*) ;; *) return 1 ;; esac
    fi
    [ "${4:-0}" -ge "$MIN_BODY" ]
}

# Print "HTTPCODE|CONTENT_TYPE|SIZE|TIME_TOTAL" for a host via one IP
# (direct, proxy ignored) into PROBE_OUT, and return CURL's own exit status.
# The exit status is the point: a transfer that --max-time cut off still prints
# http_code=200 with a partial body, so the fields alone cannot tell "answered"
# from "stalled for the whole budget" (see REQUIRE_COMPLETE in CONFIG for the
# measurements). No pipe is involved here (-o /dev/null), so the status is exact.
probe() { # $1 = host, $2 = ip -> sets PROBE_OUT, returns curl's exit status
    local host="$1" ip="$2"
    PROBE_OUT=""; PROBE_RC="$CURL_EXIT_OK"
    probe_spec "$host"
    PROBE_OUT="$(curl -s -o /dev/null --noproxy '*' \
        --connect-timeout "$CONNECT_TIMEOUT" --max-time "$SPEC_MAXTIME" \
        --resolve "${host}:${HTTPS_PORT}:${ip}" "https://${host}${SPEC_PATH}" \
        -w '%{http_code}|%{content_type}|%{size_download}|%{time_total}' 2>/dev/null)"
    PROBE_RC="$?"
    return "$PROBE_RC"
}

# Is a curl status "the transfer completed"? 0 always. 23 only happens for the
# bounded git read below, where head -c closes the pipe on purpose (see the
# constant). Anything else -- 28 in particular -- means it did not finish.
transfer_complete() { # $1 = curl exit status -> 0 when the transfer completed
    case "${1:-$CURL_EXIT_OK}" in
        "$CURL_EXIT_OK"|"$CURL_EXIT_WRITE_ERROR") return 0 ;;
        *) return 1 ;;
    esac
}

is_git_host() {
    case " $GIT_HOSTS " in *" $1 "*) return 0 ;; *) return 1 ;; esac
}

# Does this IP really serve the git protocol? A genuine reply starts with the
# pkt-line service advertisement ("001e# service=git-upload-pack\n") AND is served
# as application/x-git-*; an IP that does not serve git answers with something
# else entirely (a stub "OK", an error page). The length prefix is matched as four
# hex digits so a format tweak upstream cannot silently mark every IP as broken.
# The content-type test is checked here for real now -- this comment claimed it was
# checked while the code only ever grepped the body, so a proxy or middlebox that
# copies the pkt-line bytes and relabels them text/plain counted as a git edge.
#
# upload-pack (fetch) is the gate; do NOT add an anonymous receive-pack (push)
# check: GitHub answers that with 401 "No anonymous write access" on every
# healthy edge, so it would mark all candidates broken and pin nothing. A
# working upload-pack implies a working receive-pack on the same edge.
#
# Completeness (REQUIRE_COMPLETE): the reply bytes alone are not enough here
# either. The response is piped through `head -c "$GIT_PROBE_BYTES"`, a pipeline's
# status is head's, and a head-truncated capture cannot tell a complete header
# block from one where the transfer then stalled until --max-time fired. So curl's
# status is taken from PIPESTATUS[0] (the pipeline runs in the function body, not
# inside a command substitution, where it would be unreachable), the bounded read
# is kept, and the two verdicts are reported separately:
#   return 0            -> the endpoint is right AND the transfer completed
#   GIT_FIELDS_OK=1     -> the bytes were a genuine advertisement (so a rejection
#                          below is about completeness, not about the answer)
#   GIT_RC=<n>          -> curl's own status, for the caller's budget note
probe_git() { # $1 = host, $2 = ip -> 0 if the git endpoint answers correctly and
              # the transfer completed (within GIT_MAX_TIME, see REQUIRE_COMPLETE)
    local body="${TMPDIR:-/tmp}/gh-gitprobe.$$"
    GIT_RC="$CURL_EXIT_OK"; GIT_FIELDS_OK=0
    # head -c stays: the advertisement of a large repo is far bigger than the first
    # pkt-line, and downloading all of it from every candidate is not free.
    curl -s -D - --noproxy '*' \
        --connect-timeout "$CONNECT_TIMEOUT" --max-time "$GIT_MAX_TIME" \
        --resolve "${1}:${HTTPS_PORT}:${2}" \
        "https://${1}/${GIT_REPO}.git/info/refs?service=git-upload-pack" \
        2>/dev/null | head -c "$GIT_PROBE_BYTES" >"$body"
    GIT_RC="${PIPESTATUS[0]}"
    if grep -qiE 'content-type:[[:space:]]*application/x-git' "$body" \
       && grep -qE '00[0-9a-f]{2}# service=git-upload-pack' "$body"; then
        GIT_FIELDS_OK=1
    fi
    rm -f "$body"
    [ "$GIT_FIELDS_OK" = 1 ] || return 1
    if [ "$REQUIRE_COMPLETE" = 1 ] && ! transfer_complete "$GIT_RC"; then
        return 1
    fi
    return 0
}

# Median, not mean, of the successful latencies. A mean lets one lucky fast
# success hide three slow ones; the median asks "what does a typical request to
# this edge feel like". For an even count the two middle values are averaged.
median_of() {
    printf '%s\n' "$@" | sort -g | awk '{ v[NR] = $1 } END {
        if (NR == 0) { printf "0.000"; exit }
        m = int((NR + 1) / 2)
        if (NR % 2) printf "%.3f", v[m]
        else printf "%.3f", (v[m] + v[m + 1]) / 2
    }'
}

# One candidate, one result line: "<host> <ip> <ok> <median> <gitok> <cut>".
# <cut> is how many samples of THIS candidate had a genuine-looking reply but were
# rejected for not completing the transfer (curl 28 = the time budget). It exists
# only so the main flow can tell "nothing answered" apart from "answered too late"
# in one log line; it does not enter the ranking (which reads fields 1-5).
# Runs as its own process via xargs -P (see PROBE FAN-OUT below) so the fan-out is
# bounded; it re-reads the same configuration from the environment.
probe_worker() { # $1 = "<host> <ip>"
    local host="${1%% *}" ip="${1##* }" r code ctype size t crc ok=0 gitok=0 cut=0
    local -a good=()
    valid_ipv4 "$ip" || return 0
    for ((r = 0; r < PROBES; r++)); do
        probe "$host" "$ip"
        crc="$PROBE_RC"
        IFS='|' read -r code ctype size t <<<"$PROBE_OUT"
        # print-only placeholder for a reply with no status line at all; the
        # decision below is made on curl's exit status, not on this field.
        [ -n "${code:-}" ] || code=000
        if answer_ok "$host" "$code" "$ctype" "${size:-0}"; then
            if [ "$REQUIRE_COMPLETE" = 1 ] && ! transfer_complete "$crc"; then
                # The reply looked right; curl did not finish getting it. This is
                # the case the old code counted as a success at exactly the budget.
                [ "$crc" = "$CURL_EXIT_TIMEOUT" ] && cut=$((cut + 1))
                continue
            fi
            ok=$((ok + 1))
            good+=("${t:-0}")
        fi
    done
    if [ "${#good[@]}" = 0 ]; then
        t="0.000"
    else
        t="$(median_of "${good[@]}")"
    fi
    # Only worth asking the git endpoint when the IP is reachable at all;
    # an unreachable one is dropped by the ranking either way.
    if [ "$ok" -gt 0 ] && is_git_host "$host"; then
        for ((r = 0; r < GIT_PROBES; r++)); do
            if probe_git "$host" "$ip"; then
                gitok=$((gitok + 1))
            elif [ "${GIT_FIELDS_OK:-0}" = 1 ] && [ "${GIT_RC:-0}" = "$CURL_EXIT_TIMEOUT" ]; then
                # a real advertisement whose transfer stalled: same class as above
                cut=$((cut + 1))
            fi
        done
    fi
    printf '%s %s %d %s %d %d\n' "$host" "$ip" "$ok" "$t" "$gitok" "$cut"
}

# --- candidate tiers ----------------------------------------------------------
# The DoH provider list and its per-provider budget (DOH_CONNECT_TIMEOUT /
# DOH_MAX_TIME) are in the CONFIG block. What stays here is the parser, because
# that is where the wrong-answer risk actually is: a poisoned local DNS can
# redirect the DoH query itself (dns_seed() therefore pins each resolver to a
# known IP with --resolve while keeping TLS validation), and a DNS reply contains
# plenty of records that are NOT an A record for the queried name.

# Strict DNS-JSON -> IPv4 parsing. The old parser took anything matching
# "data":"<digits>", which is how raw.githubusercontent.com 13.107.42.16 -- a
# Microsoft front-door address from an unrelated record -- ended up in the learned
# pool on this box. Requirements now: Status == DNS_STATUS_NOERROR (a 2/3 reply is
# SERVFAIL or NXDOMAIN), the record must live in the Answer array (CNAME chains
# and Authority/Additional records are ignored), and the record type must be
# DNS_TYPE_A (the protocol codes are listed in the CONFIG block).
doh_answers() {
    tr '\n\r' '  ' | awk -v noerror="$DNS_STATUS_NOERROR" -v atype="$DNS_TYPE_A" '
    {
        if (!match($0, /"Status"[ \t]*:[ \t]*[0-9]+/)) next
        st = substr($0, RSTART, RLENGTH); gsub(/[^0-9]/, "", st)
        if (st + 0 != noerror) next
        if (!match($0, /"Answer"[ \t]*:[ \t]*\[[^]]*\]/)) next
        n = split(substr($0, RSTART, RLENGTH), rec, /\{/)
        for (i = 2; i <= n; i++) {
            r = rec[i]
            if (!match(r, /"[Tt][Yy][Pp][Ee]"[ \t]*:[ \t]*[0-9]+/)) continue
            ty = substr(r, RSTART, RLENGTH); gsub(/[^0-9]/, "", ty)
            if (ty + 0 != atype) continue
            if (!match(r, /"data"[ \t]*:[ \t]*"[0-9.]+"/)) continue
            v = substr(r, RSTART, RLENGTH); gsub(/[^0-9.]/, "", v)
            print v
        }
    }'
}

dns_seed() { # $1 = host -> one IPv4 per line (may be empty)
    local p name ip
    for p in $DOH_PROVIDERS; do
        name="${p%%:*}"
        ip="${p##*:}"
        curl -s --noproxy '*' --resolve "$name:${HTTPS_PORT}:$ip" \
             --connect-timeout "$DOH_CONNECT_TIMEOUT" --max-time "$DOH_MAX_TIME" \
             -H 'accept: application/dns-json' \
             "https://$name/resolve?name=$1&type=A" 2>/dev/null \
            | doh_answers
    done
}

# The local resolver, read WITHOUT the preload shim. With libpin.so loaded, getent
# returns the address we pinned ourselves (measured 2026-12-01), so it would be
# fed back as a "candidate" forever -- a feedback loop, not evidence. Up to
# DNS_MAX answers are used: an authoritative GitHub edge publishes several A
# records, i.e. the failover set the resolver already knows, and the old code
# threw all but the first away.
dns_local() { # $1 = host -> up to DNS_MAX IPv4
    env -u LD_PRELOAD getent ahostsv4 "$1" 2>/dev/null \
        | awk '!seen[$1]++ { print $1 }' | head -n "$DNS_MAX"
}

# GitHub's own published addresses. #SRC: docs.github.com/en/rest/meta/meta --
# "Lists all of GitHub's meta information" including the address ranges GitHub
# serves each service from; these are the authoritative candidates, and unlike DoH
# they come from api.github.com, which stayed reachable (200 in 0.37 s) the whole
# time github.com was failing on 2026-12-01. Fetched once per run.
META_GOT=0
META_JSON=""
meta_fetch() {
    [ "$META_GOT" = 1 ] && return 0
    META_GOT=1
    META_JSON="$(curl -s --noproxy '*' --connect-timeout "$META_CONNECT_TIMEOUT" --max-time "$MAX_TIME" \
        https://api.github.com/meta 2>/dev/null)"
}

meta_cidrs() { # stdin: /meta JSON, $1 = comma separated JSON keys -> CIDR per line
    tr '\n\r' '  ' | awk -v keys="$1" 'BEGIN { nk = split(keys, K, ",") }
    {
        doc = $0
        for (i = 1; i <= nk; i++) {
            re = "\"" K[i] "\"[ \t]*:[ \t]*\\[[^]]*\\]"
            while (match(doc, re)) {
                seg = substr(doc, RSTART, RLENGTH)
                doc = substr(doc, RSTART + RLENGTH)
                while (match(seg, /"([0-9]+\.)+[0-9]+\/[0-9]+"/)) {
                    print substr(seg, RSTART + 1, RLENGTH - 2)
                    seg = substr(seg, RSTART + RLENGTH)
                }
            }
        }
    }'
}

meta_seed() { # $1 = host -> IPv4 per line, most specific prefixes first, capped
    local keys json addr pfx o1 o2 o3 o4 span base step i x
    meta_fetch
    [ -n "$META_JSON" ] || return 0
    # web + git are the published lists for the served hosts; the top-level "api"
    # list is api.github.com's own set. Anchoring on the key names means both the
    # documented {"github":{"web":[..],"git":[..]}} shape and the flat
    # {"web":[..],"git":[..],"api":[..]} shape this endpoint returns today parse
    # the same way. The IPv4-only regex drops the IPv6 prefixes, since libpin.so
    # only handles A records.
    keys='web,git'
    [ "$1" = api.github.com ] && keys='api,web,git'
    json="$(printf '%s' "$META_JSON" | meta_cidrs "$keys")"
    [ -n "$json" ] || return 0
    # Prefixes at or longer than META_ENUM_PREFIX_MIN are enumerated in full --
    # those are the hosted addresses themselves; anything broader contributes
    # META_SAMPLE sampled addresses so that a /16 cannot evict every other tier.
    # Sorted most-specific-first so that the per-host cap keeps real hosts rather
    # than the network address of a huge block.
    # The bit arithmetic below is DERIVED from the IPv4 layout in CONFIG
    # (IPV4_PREFIX_BITS / IPV4_OCTET_BITS / IPV4_OCTET_MAX) -- it is the address
    # format, not a knob, and spelling it out keeps the literal numbers out of here.
    printf '%s\n' "$json" | sort -t/ -k2,2nr | while IFS=/ read -r addr pfx; do
        valid_ipv4 "$addr" || continue
        case "$pfx" in ''|*[!0-9]*) continue ;; esac
        [ "$pfx" -le "$IPV4_PREFIX_BITS" ] || continue
        IFS=. read -r o1 o2 o3 o4 <<<"$addr"
        span=$((1 << (IPV4_PREFIX_BITS - pfx)))
        base=$(((o1 << (IPV4_PREFIX_BITS - IPV4_OCTET_BITS)) \
              + (o2 << (IPV4_PREFIX_BITS - 2 * IPV4_OCTET_BITS)) \
              + (o3 << (IPV4_PREFIX_BITS - 3 * IPV4_OCTET_BITS)) \
              + o4))
        if [ "$pfx" -ge "$META_ENUM_PREFIX_MIN" ]; then
            cnt=$span; step=1
        else
            cnt=$META_SAMPLE; step=$((span / cnt)); [ "$step" -lt 1 ] && step=1
        fi
        i=0
        while [ "$i" -lt "$cnt" ]; do
            x=$((base + i * step))
            printf '%d.%d.%d.%d\n' \
                $(((x >> (IPV4_PREFIX_BITS - IPV4_OCTET_BITS)) & IPV4_OCTET_MAX)) \
                $(((x >> (IPV4_PREFIX_BITS - 2 * IPV4_OCTET_BITS)) & IPV4_OCTET_MAX)) \
                $(((x >> (IPV4_PREFIX_BITS - 3 * IPV4_OCTET_BITS)) & IPV4_OCTET_MAX)) \
                $((x & IPV4_OCTET_MAX))
            i=$((i + 1))
        done
    done | head -n "$META_MAX"
}

# Interleave, never concatenate. "<rank-in-tier> <tier-index> <ip>" sorted by
# (rank, tier) walks the tiers round-robin, so a full first tier can no longer
# hide every later one; the earliest occurrence of a duplicate address wins.
round_robin() { # $@ = one whitespace-separated list per tier
    local j=0 t rank ip
    for t in "$@"; do
        rank=0
        for ip in $t; do
            printf '%d %d %s\n' "$rank" "$j" "$ip"
            rank=$((rank + 1))
        done
        j=$((j + 1))
    done | sort -k1,1n -k2,2n | awk '!seen[$3]++ { print $3 }'
}

# The probe set for one host: reserve up to FRESH_MIN slots for the live tiers
# (meta / local DNS / DoH / fallback pool, themselves round-robined so the eight
# slots are not all one tier), then fill the rest of MAX_CAND in tier priority
# order, learned pool first. Without the reservation a saturated learned pool --
# 38 frozen entries on this box -- spent the entire budget on stale guesses.
pairs_for() { # $1 = host -> "<host> <ip>" lines
    local host="$1" t_learned t_meta t_dns t_doh t_pool fresh all ip seen=" " n=0
    t_learned="$(filter_ipv4 "${LEARNED[$host]:-}")"
    t_meta="$(filter_ipv4 "$(meta_seed "$host")")"
    t_dns="$(filter_ipv4 "$(dns_local "$host")")"
    t_doh="$(filter_ipv4 "$(dns_seed "$host")")"
    t_pool="$(filter_ipv4 "$(candidates_for "$host")")"
    fresh="$(round_robin "$t_meta" "$t_dns" "$t_doh" "$t_pool")"
    all="$(round_robin "$t_learned" "$t_meta" "$t_dns" "$t_doh" "$t_pool")"
    for ip in $(printf '%s\n' "$fresh" | head -n "$FRESH_MIN"); do
        case "$seen" in *" $ip "*) continue ;; esac
        seen="$seen$ip "
        printf '%s %s\n' "$host" "$ip"
        n=$((n + 1))
    done
    for ip in $all; do
        [ "$n" -ge "$MAX_CAND" ] && break
        case "$seen" in *" $ip "*) continue ;; esac
        seen="$seen$ip "
        printf '%s %s\n' "$host" "$ip"
        n=$((n + 1))
    done
}

# -----------------------------------------------------------------------------
# Worker mode: one bounded probe job per process (see the xargs fan-out below).
# Everything above is configuration + helpers only, so this exits before any of
# the main flow (log rotation, file loading, pin writing) happens.
if [ "${1:-}" = "--probe-worker" ]; then
    probe_worker "${2:-}"
    exit 0
fi

# --- single instance ----------------------------------------------------------
# cron + daemon + `ghr` retry + a manual fix-now can all start a selection at the
# same moment. Two runs reading OLD_PINS/learned pool at their start and then each
# `mv`-ing the pin file means the later one silently throws away the other's
# results, and on this link a full pass costs 222-353s (a cheap --revalidate pass
# 69-104s), so overlapping runs also double
# the congestion that the ranking is trying to measure.
# A run that finds the lock busy is NOT a failure: the run that holds the lock is
# doing the same work, so this path exits 0 on purpose. An interactive caller
# cannot distinguish "selected" from "skipped" by the exit code, so both branches
# also print LOCK_BUSY_TOKEN (see CONFIG) -- fix-now.sh and ghr grep for it and
# tell the user plainly that no re-selection happened.
# Interactive entry points set GITHUB_ROAD_LOCK_WAIT=<seconds> so that the caller
# really gets a fresh pin file; cron/daemon keep the default 0 = skip when busy
# (a scheduler must never pile up runs).
# LOCK_DIR / LOCK_FILE / LOCK_WAIT come from the CONFIG block (they used to be
# re-derived here, which is where the pin-file default got duplicated).
mkdir -p "$LOCK_DIR" 2>/dev/null || true
exec 9>>"$LOCK_FILE" 2>/dev/null || { log "note: cannot open lock $LOCK_FILE"; }
if [ "$LOCK_WAIT" -gt 0 ] 2>/dev/null; then
    flock -w "$LOCK_WAIT" 9 2>/dev/null || {
        log "${LOCK_BUSY_TOKEN} note: another selection is running; waited ${LOCK_WAIT}s and continued without re-selecting"
        say "[!!] ${LOCK_BUSY_TOKEN}: 另一个择优进程正在运行（已等 ${LOCK_WAIT}s）：本次不重复探测"
        exit 0
    }
elif ! flock -n 9 2>/dev/null; then
    log "${LOCK_BUSY_TOKEN} skip: another selection is already running (lock: $LOCK_FILE)"
    say "[!!] ${LOCK_BUSY_TOKEN}: 另一个择优进程正在运行：本次跳过（不重复探测，避免互相干扰结果）"
    exit 0
fi



# =============================================================================
# PASS HELPERS -- bookkeeping every pass uses. They own no pass state: OLD_PINS /
# PICKED / USABLE / HS_* are globals that run_pass() resets. Keeping the
# definitions OUT of run_pass() is what lets the escalated full pass call the same
# code instead of a copy of it -- "same pipeline, same ranking" has to be true by
# construction, not by comment.
# =============================================================================


# Nothing reached MIN_OK for this host: keep the previous pins, but remember when
# the trouble ACTUALLY started. The old code re-stamped "# stale since <now>" on
# every run, so the outage duration could never be read back, and stale pins
# stayed in the file forever.
keep_previous_pins() { # $1 = host -> 0 if pins were written, 1 if the host is unpinned
    local host="$1" first age old nip=0
    first="${HS_FIRST_STALE[$host]:-}"
    if [ -z "$first" ]; then
        first="$NOW"
        HS_FIRST_STALE[$host]="$first"
        STATE_DIRTY=1
        log "stale-begin $host: first round with no address reaching MIN_OK=$MIN_OK"
    fi
    age=$((NOW - first))
    if [ "$age" -ge "$((STALE_TTL_DAYS * SECS_PER_DAY))" ]; then
        unset "HS_FIRST_STALE[$host]"
        say "[!!] $host: no usable IP for $((age / SECS_PER_DAY))d >= GITHUB_ROAD_STALE_TTL_DAYS=${STALE_TTL_DAYS}d - pins dropped (fallback to DNS)"
        log "stale-expired $host: unverified for $((age / SECS_PER_DAY))d, dropped the stale pins"
        return 1
    fi
    old="${OLD_PINS[$host]:-}"
    if [ -z "$old" ]; then
        say "[!!] $host: no usable IP - no pin (fallback to DNS)"
        log "fail $host: no usable IP, no previous pins, DNS fallback"
        return 1
    fi
    printf '# stale since %s (age %dh): no IP reached MIN_OK=%s, keeping previous pins\n' \
        "$(fmt_ts "$first")" $((age / SECS_PER_HOUR)) "$MIN_OK" >>"$PIN_TMP"
    for ip in $old; do
        [ "$nip" -ge "$PIN_COUNT" ] && break
        printf '%s %s\n' "$host" "$ip" >>"$PIN_TMP"
        nip=$((nip + 1))
    done
    PICKED[$host]="$(printf '%s\n' $old | head -n "$PIN_COUNT" | awk '{printf "%s ", $1}')"
    say "[!!] $host: no verified IP - keeping last-known-good pins (STALE since $(fmt_ts "$first"), age $((age / SECS_PER_HOUR))h)"
    log "stale $host: kept previous pins: ${PICKED[$host]}(stale for $((age / SECS_PER_HOUR))h)"
    return 0
}

# Give-up bookkeeping: a host that produced no usable answer at all for
# GIVEUP_AFTER consecutive rounds stops burning a full candidate budget
# (gist.github.com failed 43/43 rounds since October on this box).
# That counter is about the FULL candidate budget, which is why the pass modes are
# treated differently: a cheap pass probes pins + at most REVALIDATE_EXTRA by
# design, so "nothing answered in that tiny set" is NOT the evidence this counter
# was written for and does not increment it; escalation guarantees a required host
# still gets a full pass the moment a cheap pass comes up empty. A verified answer
# DOES reset the counter in either mode -- that direction is strong evidence
# either way.
count_round() { # $1 = host, $2 = best ok count seen for it this round
    local host="$1" best="$2" n u
    if [ "$best" = 0 ] && [ "${PASS_MODE:-full}" != full ]; then
        return 0
    fi
    if [ "$best" = 0 ]; then
        n=$(( ${HS_FAIL_ROUNDS[$host]:-0} + 1 ))
        HS_FAIL_ROUNDS[$host]=$n
        STATE_DIRTY=1
        if [ "$n" -ge "$GIVEUP_AFTER" ]; then
            u=$((NOW + GIVEUP_DAYS * SECS_PER_DAY))
            HS_SKIP_UNTIL[$host]="$u"
            HS_SKIP_LOGGED[$host]="$u"
            unset "HS_FAIL_ROUNDS[$host]"
            say "[!!] $host: $n consecutive all-failed rounds - not probing until $(fmt_ts "$u")"
            log "giveup $host: $n rounds >= GITHUB_ROAD_GIVEUP_AFTER without a usable answer, pausing probes for ${GIVEUP_DAYS}d"
        fi
    elif [ -n "${HS_FAIL_ROUNDS[$host]:-}" ]; then
        HS_FAIL_ROUNDS[$host]=0
        STATE_DIRTY=1
    fi
}

# The candidate set for --revalidate: it replaces the tier interleave of
# pairs_for() and nothing else.

revalidate_pairs() { # $1 = host -> "<host> <ip>" lines
    local host="$1" ip seen=" " alts
    # 1. every address the pin file hands to clients for this host right now,
    #    INCLUDING the stale-marked ones (a "# stale since" line is a comment; the
    #    addresses under it are still what libpin.so and git are being given, so
    #    they are precisely what has to be re-checked). Pin-file order is kept:
    #    the ranking gives an incumbent PIN_HYSTERESIS, and an address that still
    #    answers must not be displaced by an equally-good newcomer.
    for ip in ${OLD_PINS[$host]:-}; do
        valid_ipv4 "$ip" || continue
        case "$seen" in *" $ip "*) continue ;; esac
        seen="$seen$ip "
        printf '%s %s\n' "$host" "$ip"
    done
    # 2. at most REVALIDATE_EXTRA alternates from the learned pool, ordered by
    #    last_ok (most recently verified first). #SRC: the 16:17 flap killed all
    #    THREE pinned github.com addresses at once, so the alternates have to be
    #    enough to replace a whole PIN_COUNT set; REVALIDATE_EXTRA (4) is one more
    #    than PIN_COUNT (3) for exactly that reason, and no more, or the cheap
    #    pass stops being cheap. An address already being re-checked is not counted
    #    again.
    alts="$(for ip in ${LEARNED[$host]:-}; do
                valid_ipv4 "$ip" || continue
                printf '%s %s\n' "${LEARNED_TS["$host $ip"]:-0}" "$ip"
            done | sort -k1,1nr \
              | awk -v inuse="$seen" '
                    BEGIN { n = split(inuse, a, " "); for (i = 1; i <= n; i++) skip[a[i]] = 1 }
                    !($2 in skip) { print $2 }' \
              | head -n "$REVALIDATE_EXTRA")"
    for ip in $alts; do
        case "$seen" in *" $ip "*) continue ;; esac
        seen="$seen$ip "
        printf '%s %s\n' "$host" "$ip"
    done
}

# =============================================================================
# RUN MODE -- one selection pass, either the expensive complete one or the cheap
# revalidation. Both share the pipeline, the ranking, the pin format, the lock and
# the exit-code semantics; ONLY the candidate set differs.
#
# Why a cheap mode exists (all measured on this box, 2026-12-01, read back from
# the log -- so the cost model below is not a guess):
#   16:17  a full pass pins github.com -> 140.82.114.4 140.82.112.3 140.82.112.4,
#          every one "best 5/5"; that run cost 301s ("run wall 301s").
#   16:21  another full pass -- 253s, 97 candidate probes -- ends with the line
#          "FAIL github.com: no usable pin this run".
#   ~16:25 those same three addresses fail a git-endpoint probe:
#          "curl: (28) Connection timed out".
#   16:27  TCP is fine again: "Connected to github.com (140.82.114.4) port 443",
#          and then NO BYTES for 90 s.
# So the blockage flaps on a MINUTES scale (~8 min from "best 5/5" to "all three
# dead"), a client can sit 90s per attempt on an address that only completes the
# handshake, and a full round costs 253-301s. Re-probing EVERYTHING often enough
# to see a flap is unaffordable; re-checking the addresses clients are ACTUALLY
# using is cheap. That is --revalidate: no api.github.com/meta, no DoH, no fresh
# DNS tier -- those tiers exist to DISCOVER an address, and discovery was not the
# failure here (the 16:17 pins were fresh and still went bad in 8 minutes).
# Discovery still happens, just at its own cadence: the daemon's full ticks and
# the escalation below.
# =============================================================================
MODE="full"
case "${1:-}" in
    --revalidate) MODE="revalidate" ;;
    '')           : ;;
    *)            log "note: unknown argument '$1' -- running a full selection" ;;
esac

# --- process-level state: loaded ONCE, even when this process runs two passes ---
# Host state and the learned pool are process bookkeeping, not pass output:
# re-reading them for an escalated pass would re-log the pool trimming and append
# the same addresses twice to LEARNED. The PIN FILE, by contrast, is re-read by
# every pass (inside run_pass), because the first pass may have changed it and the
# second pass must not fight its own first half over hysteresis.
rotate_log
load_host_state
load_learned

# Per-pass output tables. Declared here so they exist as globals; run_pass()
# empties them at the top of every pass.
declare -A OLD_PINS=() PICKED=() USABLE=() RESOLVE_ENTRY=() SKIP=()
PASS_NUM=0

# One selection pass. Everything a pass DECIDES is reset here; the lock is NOT
# taken here -- this process already holds it, so an escalated pass costs no
# second lock and two passes can never overlap each other or double the
# congestion the ranking is trying to measure.
run_pass() { # $1 = full | revalidate
    PASS_MODE="$1"
    PASS_NUM=$((PASS_NUM + 1))
    PASS_START="$(date +%s)"
    unset OLD_PINS PICKED USABLE RESOLVE_ENTRY SKIP
    declare -gA OLD_PINS PICKED USABLE RESOLVE_ENTRY SKIP

    log "select-github-ip start (pid $$, pass $PASS_NUM, mode: $PASS_MODE)"
    say "[-] selecting GitHub IPs (mode: $PASS_MODE, hosts: $HOSTS, probes/IP: $PROBES, git probes/IP: $GIT_PROBES, min-ok: $MIN_OK, pin-count: $PIN_COUNT)"


    # Last-known-good pins from the previous run: kept when a host has no reachable
    # IP this time (marked stale in the pin file) instead of falling back to DNS.
    # Read from disk at the START of every pass: after an escalation the first pass
    # has already rewritten the file, and the full pass must judge hysteresis
    # against the pins that are actually live now, not against the ones from before
    # the cheap pass. (No `declare` here: bash `declare` inside a function is
    # function-local, and this table is the pass state that run_pass() resets and
    # the helpers below read -- declaring it again would silently make a second one.)
    if [ -f "$PIN_FILE" ]; then
        while read -r old_host old_ip _; do
            case "$old_host" in ''|\#*) continue ;; esac
            valid_ipv4 "$old_ip" || continue
            OLD_PINS[$old_host]="${OLD_PINS[$old_host]:-}$old_ip "
        done <"$PIN_FILE"
    fi

    # Build the (host ip) work list. full mode interleaves every tier and honours
    # the FRESH_MIN reservation; revalidate mode uses only what is in use now plus
    # the bounded alternates -- that IS the whole difference between the modes.
    PAIRS=""
    PASS_PIN_CAND=0
    for host in $HOSTS; do
        [ -n "${HOST_ALIAS[$host]:-}" ] && continue   # inherits another host's IPs
        if skipped_host "$host"; then
            SKIP[$host]=1
            say "[--] $host: skipped this run (give-up window, see GITHUB_ROAD_GIVEUP_AFTER)"
            continue
        fi
        if [ "$PASS_MODE" = revalidate ]; then
            cand="$(revalidate_pairs "$host")"
            PAIRS="${PAIRS}${cand}"$'\n'
            # Counted from the set actually emitted, never from the config values:
            # duplicates and invalid addresses make the two differ.
            PASS_PIN_CAND=$((PASS_PIN_CAND + $(printf '%s\n' "$cand" | awk -v pl="${OLD_PINS[$host]:-}" '
                BEGIN { n = split(pl, a, " "); for (i = 1; i <= n; i++) pin[a[i]] = 1 }
                $2 in pin { c++ } END { print c + 0 }')))
        else
            PAIRS="${PAIRS}$(pairs_for "$host")"$'\n'
        fi
    done
    CAND_TOTAL="$(printf '%s\n' "$PAIRS" | grep -c '[^[:space:]]' || true)"
    if [ "$PASS_MODE" = revalidate ]; then
        # The candidate count is logged BEFORE the probes, not only in the wall
        # line: if a cheap pass ever turns out slow, the first question is whether
        # it probed the set it was supposed to probe.
        log "revalidate: candidates = ${PASS_PIN_CAND} addresses currently in the pin file + $((CAND_TOTAL - PASS_PIN_CAND)) learned-pool alternates (cap GITHUB_ROAD_REVALIDATE_EXTRA=${REVALIDATE_EXTRA}/host); tiers used: pin file + learned pool ONLY -- no api.github.com/meta, no DoH, no local DNS"
        say "[-] revalidate: ${CAND_TOTAL} candidates (${PASS_PIN_CAND} current pins + $((CAND_TOTAL - PASS_PIN_CAND)) alternates, no discovery tiers)"
    fi


    RESULTS="$(mktemp "${TMPDIR:-/tmp}/gh-road.XXXXXX")"
    PIN_DIR="$(dirname "$PIN_FILE")"
    mkdir -p "$PIN_DIR" 2>/dev/null || { say "[!!] cannot create pin directory: $PIN_DIR"; exit 1; }
    PIN_TMP="$(mktemp "$PIN_DIR/.gh-pin.XXXXXX")" || { say "[!!] cannot create temp file in $PIN_DIR"; exit 1; }
    trap 'rm -f "$RESULTS" "$PIN_TMP" "${PIN_TMP}.final"' EXIT

    # PROBE FAN-OUT: bounded with xargs -P (GNU xargs, i.e. Linux, like the rest of
    # this skill). Unbounded subshells were what made a run take 71 s (58-98 s in the
    # log): up to 6 hosts x 16 candidates x 7 requests were in flight at once.
    if [ "$CAND_TOTAL" != 0 ]; then
        printf '%s\n' "$PAIRS" | xargs -P "$PARALLEL" -d '\n' -I '{}' \
            bash "${BASH_SOURCE[0]}" --probe-worker '{}' >>"$RESULTS"
    fi
    wait


    # Report and write the pins per host (same code as the full mode).
    for host in $HOSTS; do
        if is_git_host "$host"; then need_git=1; else need_git=0; fi

        # A host inside its give-up window is not probed at all this round, so its
        # probe counters are not touched; its previous pins still age out normally.
        if [ -n "${SKIP[$host]:-}" ]; then
            say "[--] $host: not probed this run (give-up window)"
            keep_previous_pins "$host" || true
            continue
        fi

        # Hosts that cannot be probed on their own inherit a validated edge.
        alias_for="${HOST_ALIAS[$host]:-}"
        if [ -n "$alias_for" ]; then
            if [ -n "${PICKED[$alias_for]:-}" ]; then
                for ip in $(printf '%s\n' ${PICKED[$alias_for]} | head -n "$PIN_COUNT"); do
                    printf '%s %s\n' "$host" "$ip" >>"$PIN_TMP"
                done
                PICKED[$host]="$(printf '%s\n' ${PICKED[$alias_for]} | head -n "$PIN_COUNT" | awk '{printf "%s ", $1}')"
                RESOLVE_ENTRY[$host]="${host}:${HTTPS_PORT}:$(printf '%s\n' ${PICKED[$host]} | awk '{printf "%s%s", (NR > 1 ? "," : ""), $1}')"
                USABLE[$host]="${USABLE[$alias_for]:-}"
                say "[OK] $host -> reusing the ${alias_for} edge: ${PICKED[$alias_for]}"
                log "pick $host -> ${PICKED[$host]}(aliased from $alias_for)"
            else
                say "[!!] $host: no usable $alias_for IP this run - no pin (fallback to DNS)"
                log "fail $host: nothing to alias from $alias_for, DNS fallback"
            fi
            continue
        fi

        while read -r h ip ok med gitok cut; do
            [ "$h" = "$host" ] || continue
            cut_note=""
            if [ "${cut:-0}" != 0 ]; then
                cut_note=" [${cut} sample(s) answered but were cut off by the time budget, not counted]"
            fi
            if [ "$need_git" = 1 ]; then
                say "      $host $ip -> served x${ok}/${PROBES} (median ${med}s) git x${gitok}/${GIT_PROBES}${cut_note}"
            else
                say "      $host $ip -> served x${ok}/${PROBES} (median ${med}s)${cut_note}"
            fi
        done <"$RESULTS"

        # The one distinction a human needs when this box starts pinning nothing:
        # did the edges not answer, or did they answer only after burning the whole
        # budget? Same candidates, opposite diagnosis and opposite fix. One line per
        # host per pass with the budgets named rather than implied; the per-candidate
        # counts are in the lines above.
        budget_cut="$(awk -v h="$host" '$1 == h && $6 + 0 > 0' "$RESULTS" | wc -l)"
        if [ "$budget_cut" != 0 ]; then
            say "[!!] $host: $budget_cut candidate(s) answered but consumed the full time budget - treated as unusable"
            log "note $host: $budget_cut candidate(s) answered but consumed the full time budget (curl exit ${CURL_EXIT_TIMEOUT}; budgets MAX_TIME=${MAX_TIME}s / GIT_MAX_TIME=${GIT_MAX_TIME}s) -> treated as unusable (GITHUB_ROAD_REQUIRE_COMPLETE_TRANSFER=${REQUIRE_COMPLETE})"
        fi

        best_ok="$(awk -v h="$host" '$1 == h && $3 + 0 > m { m = $3 + 0 } END { print m + 0 }' "$RESULTS")"
        count_round "$host" "$best_ok"

        # ranked: <key1> <eff_ok> <median> <raw_ok> <ip>
        #   key1    on a git host the git-endpoint score, so an address that only
        #           looks healthy on the web root can never outrank one that git
        #           actually works with, however fast it is; elsewhere the success count
        #   eff_ok  measured successes + GITHUB_ROAD_PIN_HYSTERESIS for an address that
        #           is pinned right now: the incumbent keeps first place on an exact
        #           tie instead of the chosen edge flipping on sampling noise (the log
        #           showed a different "best" IP on every single run)
        #   median  median of the successful latencies, ascending -- a mean lets one
        #           lucky fast sample hide three slow ones
        #   raw_ok  the unadjusted count; MIN_OK is compared against THIS, so being
        #           pinned before can never make an unverified address a primary
        ranked="$(awk -v h="$host" -v git="$need_git" -v cur="${OLD_PINS[$host]:-}" -v hy="$PIN_HYSTERESIS" '
            $1 != h { next }
            {
                ok = $3 + 0; med = $4 + 0; gitok = $5 + 0; ip = $2
                bonus = (index(" " cur " ", " " ip " ") ? hy : 0)
                printf "%d %d %.3f %d %s\n", (git ? gitok : ok), ok + bonus, med, ok, ip
            }' "$RESULTS" | sort -k1,1nr -k2,2nr -k3,3n -k4,4nr -k5,5)"

        # A PRIMARY pin needs MIN_OK successes. Anything weaker is only a backup, and
        # only after the primaries; if nothing is strong enough the previous pins are
        # kept instead -- an unverified address must never replace a working pin set.
        prim="$(printf '%s\n' "$ranked" | awk -v m="$MIN_OK" '$4 >= m')"
        if [ -z "$prim" ]; then
            keep_previous_pins "$host" || true
            continue
        fi
        prim_kept="$(printf '%s\n' "$prim" | head -n "$PIN_COUNT")"
        nprim="$(printf '%s\n' "$prim" | grep -c '[^[:space:]]')"
        nb=0
        backups=""
        if [ "$nprim" -lt "$PIN_COUNT" ]; then
            # backups are addresses that DID answer but with weaker evidence than
            # MIN_OK; a 0/5 address is not a failover candidate, it is dead.
            backups="$(printf '%s\n' "$ranked" | awk -v m="$MIN_OK" '$4 >= 1 && $4 < m' | head -n $((PIN_COUNT - nprim)))"
            [ -n "$backups" ] && nb="$(printf '%s\n' "$backups" | grep -c '[^[:space:]]')"
        fi
        chosen="$( { printf '%s\n' "$prim_kept"
                     [ -n "$backups" ] && printf '%s\n' "$backups"; } | grep '[^[:space:]]' )"

        # This host answers again: forget the outage clock.
        if [ -n "${HS_FIRST_STALE[$host]:-}" ]; then
            log "recovered $host: verified again after $(( (NOW - HS_FIRST_STALE[$host]) / SECS_PER_HOUR ))h of staleness"
            unset "HS_FIRST_STALE[$host]"
            STATE_DIRTY=1
        fi

        {
            printf '%s\n' "$chosen" | while read -r k1 eok med rawok ip; do
                [ -n "$ip" ] && printf '%s %s\n' "$host" "$ip" >>"$PIN_TMP"
            done
        }
        PICKED[$host]="$(printf '%s\n' "$chosen" | awk '{printf "%s ", $5}')"
        RESOLVE_ENTRY[$host]="${host}:${HTTPS_PORT}:$(printf '%s\n' "$chosen" | awk '{printf "%s%s", (NR > 1 ? "," : ""), $5}')"
        USABLE[$host]=1
        read -r k1 eok pmed pok pip <<<"$(printf '%s\n' "$chosen" | head -n 1)"
        nkept="$(printf '%s\n' "$chosen" | grep -c '[^[:space:]]')"
        backup_note=""
        [ "$nb" -gt 0 ] && backup_note=" (plus $nb unverified backup)"
        if [ "$need_git" = 1 ]; then
            say "[OK] $host -> ${nkept} pinned, best-first: ${PICKED[$host]}[best ${pok}/${PROBES} ok, median ${pmed}s, git ${k1}/${GIT_PROBES}]${backup_note}"
        else
            say "[OK] $host -> ${nkept} pinned, best-first: ${PICKED[$host]}[best ${pok}/${PROBES} ok, median ${pmed}s]${backup_note}"
        fi
        log "pick $host -> ${PICKED[$host]}(best ${pok}/${PROBES}, median ${pmed}s, primaries written $((nkept - nb))/${nprim} eligible, backups $nb)"

        # Only addresses that reached MIN_OK are worth remembering as verified.
        merge_learned "$host" "$(printf '%s\n' "$prim" | awk '{print $5}' | tr '\n' ' ')"

        if [ "$need_git" = 1 ]; then
            # NOTE the columns here are the RAW probe results (host ip ok median
            # gitok), not the ranked table: $3 is the success count, $5 the git score.
            git_good="$(awk -v h="$host" '$1 == h && $3 >= 1 && $5 >= 1' "$RESULTS" | wc -l)"
            git_bad="$(awk -v h="$host" '$1 == h && $3 >= 1 && $5 == 0' "$RESULTS" | wc -l)"
            if [ "$git_good" = 0 ]; then
                say "[!!] $host: none of the ${git_bad} reachable IP(s) serves the git protocol"
                say "     pinned for curl/API only; git clone/push will still fail - needs a proxy"
                log "warn $host: no IP serves the git protocol (HTTP-only pins), git will fail"
            elif [ "$git_bad" != 0 ]; then
                say "      $host: $git_bad reachable IP(s) demoted - they answer the web root but not git"
                log "note $host: demoted $git_bad non-git IP(s), $git_good usable"
            fi
        fi
    done
    {
        printf '# managed by github-road-linux; regenerated by select-github-ip.sh\n'
        printf '# format: <hostname> <ip>   -- consumed by libpin.so (LD_PRELOAD, in order)\n'
        printf '# up to GITHUB_ROAD_PIN_COUNT=%s addresses per host, best first: the first is what\n' "$PIN_COUNT"
        printf '# git talks to, the rest are the client failover list (1 address = no failover)\n'
        cat "$PIN_TMP"
    } >"${PIN_TMP}.final"
    if ! mv -f "${PIN_TMP}.final" "$PIN_FILE"; then
        say "[!!] failed to update pin file: $PIN_FILE"
        log "error: failed to replace pin file $PIN_FILE"
        exit 1
    fi
    say "[-] pin file updated: $PIN_FILE"
    log "wrote pin file $PIN_FILE ($(grep -vc '^#' "$PIN_FILE" 2>/dev/null || echo 0) entries)"

    # Persist what this run verified, so an address discovered through DoH or
    # api.github.com/meta is not lost the day those stop answering. Best effort: the
    # pin file above is the critical output.
    write_learned
    write_host_state

    # Wall time for every pass: "is it slow?" must be answerable from the log
    # alone. Baseline for comparison: a full pass measured 253s and 301s at 97
    # candidate probes (2026-12-01). A full pass -- including one reached by
    # escalation -- logs the IDENTICAL "run wall" line so old and new logs stay
    # comparable; only a cheap pass gets a prefix, which is what makes the two
    # modes separable in one file.
    local tag=""
    [ "$PASS_MODE" = revalidate ] && tag="revalidate: "
    PASS_ELAPSED=$(( $(date +%s) - PASS_START ))
    log "${tag}run wall ${PASS_ELAPSED}s (candidates probed: $CAND_TOTAL, parallel: $PARALLEL, hosts: $(printf '%s' "$HOSTS" | wc -w), required: $REQUIRED_HOSTS)"
    say "[-] pass $PASS_NUM ($PASS_MODE): ${PASS_ELAPSED}s wall time, ${CAND_TOTAL} candidates probed"
    rm -f "$RESULTS" "$PIN_TMP" "${PIN_TMP}.final"
    return 0
}

# --- pass 1 -------------------------------------------------------------------
run_pass "$MODE"

# --- escalation: a cheap check must never become a way to freeze a bad pin -----
# A revalidation can fail for two different reasons and the cheap pass cannot tell
# them apart: either the pinned set really is dead, or the ALTERNATE list is
# itself stale (the learned pool is only 3 days of memory, LEARN_TTL_DAYS). Both
# need the discovery tiers, so a required host left without a verified address
# triggers a full selection in this same process, right now -- the host that
# prompted this is exactly the one whose pin must not be allowed to sit there
# unverified until the next full tick. No second lock is taken, so this cannot
# overlap the pass that just finished.
# Hosts in a give-up window are not escalated: a full pass would skip them too
# (skipped_host), so escalating would only burn 250s of probes for nothing.
ESCALATED=""
if [ "$MODE" = revalidate ]; then
    MISSING=""
    for ehost in $REQUIRED_HOSTS; do
        case " $HOSTS " in *" $ehost "*) ;; *) continue ;; esac
        [ -n "${SKIP[$ehost]:-}" ] && continue
        [ -n "${USABLE[$ehost]:-}" ] && continue
        MISSING="$MISSING $ehost"
    done
    if [ -n "$MISSING" ]; then
        for ehost in $MISSING; do
            log "escalate: revalidation exhausted for $ehost (the pin-file set plus ${REVALIDATE_EXTRA} alternates produced nothing at MIN_OK=$MIN_OK) -> running a full selection now"
            say "[!!] escalate: $ehost revalidation exhausted -> full selection now (same process)"
        done
        log "escalate: full selection follows in this process (same lock held, no second acquire)"
        ESCALATED=1
        run_pass full
    fi
fi


# --- git-only pinning as a second output --------------------------------------
# http.curloptResolve is the documented way to put CURLOPT_RESOLVE into git config
# (git help config, added in git 2.37). It reaches git from ANY shell, while the
# LD_PRELOAD hook only reaches the shells that sourced gh-road-env.sh, so this is
# on by default. Entries are replaced per host (value pattern "^-?<host>:443") so
# one host's update can never clobber another host's entry, and "-<host>:443" is
# the documented form for REMOVING a host's entry. Everything we set is listed in
# GITHUB_ROAD_GIT_RESOLVE_LIST so uninstall can undo exactly these entries.
# Entries are only set for hosts whose addresses were VERIFIED this run. A host
# kept on stale pins is deliberately NOT mirrored into git config: the pin file is
# a soft fallback for the shim, while http.curloptResolve is a hard commitment that
# applies to git in every shell, and an unverified address must not become that
# (GITHUB_ROAD_MIN_OK exists exactly because a 1/5 pin was dead two hours later).
# It runs ONCE per process, after the last pass -- with --revalidate plus an
# escalation there are two passes, and the git config must reflect the final
# decision, not the cheap one that triggered the escalation.
GIT_RESOLVE_KEY='http.curloptResolve'

git_ver_ok() { # -> 0 when git exists and is >= GIT_RESOLVE_MIN_VER (2.37)
    local v maj min rest
    command -v git >/dev/null 2>&1 || return 1
    v="$(git --version 2>/dev/null | awk '{print $3}')"
    case "$v" in ''|*[!0-9.]*) return 1 ;; esac
    maj="${v%%.*}"; rest="${v#*.}"; min="${rest%%.*}"
    maj="$(num "$maj")"; min="$(num "$min")"
    [ -n "$maj" ] && [ -n "$min" ] || return 1
    [ $((maj * GIT_VER_MINOR_SCALE + min)) -ge "$GIT_RESOLVE_MIN_VER" ]
}

# What is in git config now, as far as this file remembers (the list file is
# written from the same code path, so it is the diff base; it is never a surprise
# to the user because we only ever touch entries for the hosts we manage).
previous_resolve_entries() {
    [ -f "$GIT_RESOLVE_LIST" ] || return 0
    grep -v '^#' "$GIT_RESOLVE_LIST" 2>/dev/null | grep '[^[:space:]]' | sort -u
    return 0
}

write_git_resolve() {
    if [ "$GIT_RESOLVE" != 1 ]; then
        say "[--] git ${GIT_RESOLVE_KEY}: skipped (GITHUB_ROAD_GIT_RESOLVE=0)"
        return 0
    fi
    if ! git_ver_ok; then
        say "[!!] git ${GIT_RESOLVE_KEY}: skipped (git missing or older than 2.37)"
        log "skip git-resolve: git missing or < 2.37 (http.curloptResolve needs 2.37)"
        return 0
    fi
    local old new h ent applied=0 cleared=0 fails=0 tmp
    old="$(previous_resolve_entries)"
    new=""
    for h in $HOSTS; do
        [ -n "${RESOLVE_ENTRY[$h]:-}" ] && new="${new}${RESOLVE_ENTRY[$h]}"$'\n'
    done
    # a host we used to pin but have no address for now gets the documented
    # "-<host>:443" removal entry instead of being left pointing at a dead edge
    for h in $(printf '%s\n' "$old" | sed -e 's/^-//' | awk -F: 'NF {print $1}' | sort -u); do
        [ -n "${RESOLVE_ENTRY[$h]:-}" ] || new="${new}-${h}:${HTTPS_PORT}"$'\n'
    done
    new="$(printf '%s' "$new" | grep '[^[:space:]]' | sort -u)"
    if [ "$old" = "$new" ]; then
        say "      git ${GIT_RESOLVE_KEY}: unchanged ($(printf '%s\n' "$new" | grep -c '[^[:space:]]') entries)"
        return 0
    fi
    while IFS= read -r ent; do
        [ -n "$ent" ] || continue
        h="$(printf '%s' "${ent#-}" | awk -F: '{print $1}')"
        if git config --global --replace-all "$GIT_RESOLVE_KEY" "$ent" "^-?${h}:${HTTPS_PORT}" 2>/dev/null; then
            if [ "${ent#-}" = "$ent" ]; then
                applied=$((applied + 1))
                say "      git ${GIT_RESOLVE_KEY} -> $ent"
                log "git-resolve set $ent"
            else
                cleared=$((cleared + 1))
                say "      git ${GIT_RESOLVE_KEY} -> $ent (pin removed)"
                log "git-resolve cleared $ent"
            fi
        else
            fails=$((fails + 1))
            say "[!!] git ${GIT_RESOLVE_KEY}: failed to set $ent"
            log "error git-resolve: git config failed for $ent"
        fi
    done <<EOF
$new
EOF
    # Record exactly what was set, so uninstall can undo it without guessing.
    if mkdir -p "$(dirname "$GIT_RESOLVE_LIST")" 2>/dev/null; then
        tmp="$(mktemp "$(dirname "$GIT_RESOLVE_LIST")/.gh-resolve.XXXXXX" 2>/dev/null)" || tmp=""
        if [ -n "$tmp" ]; then
            {
                printf '# git config entries written by select-github-ip.sh\n'
                printf '# key: %s   one entry per line, exactly as set; a leading - clears a host\n' "$GIT_RESOLVE_KEY"
                printf '# delete this file (or run uninstall.sh) to undo the pinning\n'
                printf '%s\n' "$new" | grep '[^[:space:]]'
            } >"$tmp" 2>/dev/null && mv -f "$tmp" "$GIT_RESOLVE_LIST" \
                || { say "[!!] cannot write $GIT_RESOLVE_LIST"; rm -f "$tmp"; }
        fi
    fi
    log "git-resolve: $applied set, $cleared cleared, $fails failed -> $GIT_RESOLVE_LIST"
    return 0
}
write_git_resolve

# --- health -------------------------------------------------------------------
# A required host with no usable pin is the one outcome the caller MUST be able to
# notice: fix-now.sh and the cron entry have nothing else to look at. Everything
# else (a soft host failing, a demoted non-git edge) stays exit 0.
HEALTH_RC=0
for host in $HOSTS; do
    case " $REQUIRED_HOSTS " in *" $host "*) ;; *) continue ;; esac
    [ -n "${USABLE[$host]:-}" ] && continue
    HEALTH_RC=1
    say "[FAIL] $host: required host ended this run without a usable pin"
    log "FAIL $host: no usable pin this run (GITHUB_ROAD_REQUIRED_HOSTS)"
done

# The whole process, for the case where a cheap pass escalated: two passes, one
# lock. Per-pass costs are in the "run wall" lines above; this line only ties them
# together so a reader never mistakes an escalated pair for two separate runs.
ELAPSED=$(( $(date +%s) - START_WALL ))
log "select-github-ip end (pid $$, mode: $MODE, passes: $PASS_NUM, escalated: ${ESCALATED:-no}, total wall ${ELAPSED}s, exit $HEALTH_RC)"
say "[-] done: ${ELAPSED}s wall time, ${PASS_NUM} pass(es), exit $HEALTH_RC"
exit "$HEALTH_RC"
