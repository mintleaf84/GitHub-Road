/*
 * libpin.c -- LD_PRELOAD getaddrinfo()/gethostbyname*() shim
 *             (non-root alternative to /etc/hosts)
 *
 * Linux port of the "GitHub-Road" hosts-pinning idea. On a machine where the
 * user has no root (cannot edit /etc/hosts), we still need to force specific
 * hostnames (e.g. github.com) to chosen IPs. This shim interposes the libc
 * resolver entry points and, for any hostname listed in the pin file, returns
 * the pinned IP(s) *first*, ahead of the real resolver answer.
 *
 * Both resolver families are interposed because real programs split across
 * them: curl/git/libcurl use getaddrinfo(), while older tools and utilities
 * like `getent hosts` go through gethostbyname()/gethostbyname2() (plus their
 * _r reentrant variants used by threaded programs).
 *
 * Multiple IPs per host are supported: they are returned as one linked list,
 * so the client (curl / git / anything using libcurl or getaddrinfo)
 * automatically fails over to the next IP when one is reset or blackholed --
 * essential on flaky, intermittently-blocked links. The legacy gethostbyname
 * family can only express one hostent per call, but its h_addr_list carries
 * the same ordered list, so both families behave the same way here.
 *
 * APPEND, do NOT replace (this is the whole point of the current revision):
 * #SRC: measured on this box 2026-12-01 -- one pinned, then dead IP for
 *       github.com made every client fail hard (curl -> HTTP 000, git
 *       ls-remote -> "Failed to connect to github.com port 443 after 31 s"),
 *       while plain DNS for the same name returned a *different* address that
 *       worked 25 minutes later. The old shim replaced the DNS answer with the
 *       pinned list, so a dead pin left the application with no fallback at
 *       all: strictly worse than not loading the shim.
 * #SRC: also measured 2026-12-01 -- pinning TWO addresses ([dead, working])
 *       made the same client succeed through automatic failover, i.e. order
 *       matters. Hence: pinned addresses first, in pin-file order, and the
 *       real resolver answer behind them (an entry that repeats an address we
 *       already put in front, for the same socket kind, is dropped, so a
 *       pinned address is not offered twice), and if the real lookup fails, the
 *       pinned list alone is the answer, exactly as before.
 *
 * Not covered (documented in SKILL.md): statically linked programs that do
 * their own DNS (Go with the pure-Go resolver, dig/nslookup, etc.) never call
 * libc, and tools resolving via res_query() bypass these entry points too.
 *
 * The pin file is cached but re-read as soon as it changes, so IP changes from
 * the auto-heal cron job take effect in already-running processes, with no
 * reload (see the cache block below for the invalidation rule).
 *
 * Pin file format (whitespace separated, '#' comments allowed; order matters,
 * first line per host is tried first; an address inet_pton() rejects is
 * skipped):
 *     github.com      140.82.112.4
 *     github.com      20.205.243.169
 *     api.github.com  20.205.243.168
 *
 * Pin file location (override with env GITHUB_ROAD_PIN):
 *     $HOME/.hermes/github-pin
 *
 * Diagnostics: GITHUB_ROAD_DEBUG=1 prints exactly one line per resolution to
 * stderr (host, pinned count, appended count). Off by default.
 *
 * Build (same invocation install.sh uses):
 *     gcc -shared -fPIC -O2 -Wall -o libpin.so libpin.c -ldl
 *
 * Use:
 *     LD_PRELOAD=/path/to/libpin.so git push ...
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <dlfcn.h>
#include <errno.h>
#include <netdb.h>
#include <netinet/in.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>

#ifndef GITHUB_ROAD_PIN_REL
#define GITHUB_ROAD_PIN_REL ".hermes/github-pin"
#endif
/* Per-host cap, unchanged from the original.
 * #SRC: dimless: safety bound only -- the shipped selector writes at most
 *       GITHUB_ROAD_PIN_COUNT=3 addresses per host (select-github-ip.sh:146). */
#define MAX_PINS 32
/* Widest path buffer, unchanged from the original collect_pins().
 * #SRC: dimless: PATH_MAX-class copy buffer for the pin file path. */
#define PIN_PATH_MAX 4096
/* Address-identity key size: family + raw address bytes.
 * #SRC: dimless: == sizeof(struct in6_addr), the widest family we compare. */
#define ADDR_KEY_MAX 16
/* h_addr_list capacity for the legacy family.
 * #SRC: dimless: MAX_PINS pinned + at most MAX_PINS real addresses; anything
 *       past that is simply not reported (a resolver never returns that many
 *       A records for one name in practice). */
#define MAX_HE_LIST (2 * MAX_PINS)

typedef int (*getaddrinfo_fn)(const char *, const char *,
                              const struct addrinfo *, struct addrinfo **);
typedef void (*freeaddrinfo_fn)(struct addrinfo *);
typedef struct hostent *(*ghbn_fn)(const char *);
typedef struct hostent *(*ghbn2_fn)(const char *, int);
typedef int (*ghbn_r_fn)(const char *, struct hostent *, char *, size_t,
                         struct hostent **, int *);
typedef int (*ghbn2_r_fn)(const char *, int, struct hostent *, char *, size_t,
                          struct hostent **, int *);

static getaddrinfo_fn real_ga(void) {
    static getaddrinfo_fn real = NULL;
    if (!real)
        real = (getaddrinfo_fn)dlsym(RTLD_NEXT, "getaddrinfo");
    return real;
}
/* The real freeaddrinfo(), so every node is released by the allocator that made
 * it (see the lifetime rules above the getaddrinfo() shim). */
static freeaddrinfo_fn real_fai(void) {
    static freeaddrinfo_fn real = NULL;
    if (!real)
        real = (freeaddrinfo_fn)dlsym(RTLD_NEXT, "freeaddrinfo");
    return real;
}
static ghbn_fn real_ghbn(void) {
    static ghbn_fn real = NULL;
    if (!real)
        real = (ghbn_fn)dlsym(RTLD_NEXT, "gethostbyname");
    return real;
}
static ghbn2_fn real_ghbn2(void) {
    static ghbn2_fn real = NULL;
    if (!real)
        real = (ghbn2_fn)dlsym(RTLD_NEXT, "gethostbyname2");
    return real;
}
static ghbn_r_fn real_ghbn_r(void) {
    static ghbn_r_fn real = NULL;
    if (!real)
        real = (ghbn_r_fn)dlsym(RTLD_NEXT, "gethostbyname_r");
    return real;
}
static ghbn2_r_fn real_ghbn2_r(void) {
    static ghbn2_r_fn real = NULL;
    if (!real)
        real = (ghbn2_r_fn)dlsym(RTLD_NEXT, "gethostbyname2_r");
    return real;
}

/* One line per resolution, stderr, only when GITHUB_ROAD_DEBUG is set to
 * anything but "0". Nothing else is ever printed -- a shim that chatters on
 * stderr corrupts the output of the tools it wraps.
 * #SRC: requested by the user 2026-12-01 to make "did the shim fire, and what
 *       did it add?" answerable without a debugger. */
static void dbg_line(const char *host, int pinned, int appended) {
    const char *d = getenv("GITHUB_ROAD_DEBUG");

    if (!d || !*d || strcmp(d, "0") == 0)
        return;
    fprintf(stderr, "libpin: host=%s pinned=%d appended=%d\n",
            host && *host ? host : "-", pinned, appended);
}

/* --- pin file: parse once per change, keep a cache --------------------------
 * #SRC: the previous version opened and re-parsed the file on EVERY resolution
 *       call (libpin.c:100-133 as measured 2026-12-01) -- file I/O on the hot
 *       path of every connection of every process that loads the shim.
 * #SRC: it must still notice edits: the selector rewrites the file once per
 *       GITHUB_ROAD_INTERVAL (github-road-daemon.sh:23, default 900 s = about
 *       15 minutes), and an already-running process must pick that up.
 *
 * Invalidation = (path, st_ino, st_mtime, st_size) all unchanged -> reuse.
 * #SRC: measured on this box 2026-12-01: `printf > pin` keeps st_ino but moves
 *       st_mtime by nanoseconds (stat -c %.9Y changed within 8 ms), and the
 *       selector writes a temp file and renames it, which changes st_ino
 *       (select-github-ip.sh:955-966). So st_mtime (seconds AND nanoseconds)
 *       plus st_size are compared; second granularity is not assumed.
 *
 * Thread safety: g_cache_mtx guards the cache. collect_pins() copies the answer
 * into the caller's own array and unlocks BEFORE the caller resolves anything,
 * so the lock is never held across getaddrinfo()/gethostbyname(). */
typedef struct {
    char host[256]; /* widths match the sscanf widths in cache_fill() */
    char ip[64];
} pin_entry_t;

static pthread_mutex_t     g_cache_mtx = PTHREAD_MUTEX_INITIALIZER;
static pin_entry_t        *g_cache_entries;
static int                 g_cache_n, g_cache_cap;
static char                g_cache_path[PIN_PATH_MAX];
static ino_t               g_cache_ino;
static off_t               g_cache_size;
static time_t              g_cache_mtime, g_cache_mtime_ns;

/* Resolve the pin file location. Unchanged semantics: GITHUB_ROAD_PIN wins,
 * otherwise $HOME/GITHUB_ROAD_PIN_REL; 0 = no pin file is configured. */
static int pin_file_path(char *out, size_t outsz) {
    const char *env = getenv("GITHUB_ROAD_PIN");

    if (env && *env) {
        snprintf(out, outsz, "%s", env);
        return 1;
    }
    {
        const char *home = getenv("HOME");
        if (!home || !*home)
            return 0;
        snprintf(out, outsz, "%s/%s", home, GITHUB_ROAD_PIN_REL);
        return 1;
    }
}

/* Re-parse the whole file into the cache. Caller holds g_cache_mtx. The format
 * is bit-for-bit the old one: '#' comments, blank/whitespace-only lines and any
 * line where inet_pton() rejects the address are skipped. */
static void cache_fill_locked(const char *path) {
    FILE *f = fopen(path, "r");
    char  line[1024];

    g_cache_n = 0;
    if (!f)
        return;
    while (fgets(line, sizeof(line), f)) {
        char h[256], ip[64];
        char *p = line;
        pin_entry_t *slot;

        while (*p == ' ' || *p == '\t')
            p++;
        if (*p == '#' || *p == '\n' || *p == '\0')
            continue;
        if (sscanf(p, "%255s %63s", h, ip) != 2 ||
            inet_pton(AF_INET, ip, &(struct in_addr){0}) != 1)
            continue;

        if (g_cache_n == g_cache_cap) {
            /* Grow geometrically; the first capacity is the old per-host cap,
             * i.e. the file never needs more than one realloc for real pin
             * files (3 hosts x 3 addresses). */
            int newcap = g_cache_cap ? g_cache_cap * 2 : MAX_PINS;
            pin_entry_t *grown = realloc(g_cache_entries,
                                         (size_t)newcap * sizeof(*grown));
            if (!grown)
                break;
            g_cache_entries = grown;
            g_cache_cap = newcap;
        }
        slot = &g_cache_entries[g_cache_n++];
        snprintf(slot->host, sizeof(slot->host), "%s", h);
        snprintf(slot->ip, sizeof(slot->ip), "%s", ip);
    }
    fclose(f);
}

/* Every pinned IPv4 for host, in file order, copied into the caller's array.
 * Returns the count. */
static int collect_pins(const char *host, char out[][64], int max) {
    char path[PIN_PATH_MAX];
    struct stat st;
    int n = 0, i;

    if (!host || !*host || max <= 0)
        return 0;
    if (!pin_file_path(path, sizeof(path)))
        return 0;

    pthread_mutex_lock(&g_cache_mtx);
    if (strcmp(path, g_cache_path) != 0 || stat(path, &st) != 0 ||
        st.st_ino != g_cache_ino || st.st_size != g_cache_size ||
        st.st_mtim.tv_sec != g_cache_mtime ||
        st.st_mtim.tv_nsec != (long)g_cache_mtime_ns) {
        cache_fill_locked(path);
        if (stat(path, &st) == 0) {
            snprintf(g_cache_path, sizeof(g_cache_path), "%s", path);
            g_cache_ino = st.st_ino;
            g_cache_size = st.st_size;
            g_cache_mtime = st.st_mtim.tv_sec;
            g_cache_mtime_ns = st.st_mtim.tv_nsec;
        } else {
            /* No file: zero pins, and remember that so a missing file is not
             * stat()ed and re-parsed on every single lookup. */
            g_cache_path[0] = '\0';
            g_cache_ino = 0;
            g_cache_size = 0;
            g_cache_mtime = 0;
            g_cache_mtime_ns = 0;
        }
    }
    for (i = 0; i < g_cache_n && n < max; i++)
        if (strcasecmp(g_cache_entries[i].host, host) == 0)
            snprintf(out[n++], 64, "%s", g_cache_entries[i].ip);
    pthread_mutex_unlock(&g_cache_mtx);
    return n;
}

/* --- address identity, used for de-duplication -----------------------------
 * #SRC: dimless: two addrinfo entries of the same family holding the same
 *       numeric address are the same destination whatever the port or
 *       socktype, which is exactly the condition under which a client would
 *       connect twice to the same place. */
static int addr_key_of(const struct addrinfo *ai, unsigned char *key) {
    if (!ai || !ai->ai_addr)
        return 0;
    switch (ai->ai_addr->sa_family) {
    case AF_INET:
        memcpy(key, &((const struct sockaddr_in *)ai->ai_addr)->sin_addr,
               sizeof(struct in_addr));
        return (int)sizeof(struct in_addr);
    case AF_INET6:
        memcpy(key, &((const struct sockaddr_in6 *)ai->ai_addr)->sin6_addr,
               sizeof(struct in6_addr));
        return (int)sizeof(struct in6_addr);
    default:
        return 0;
    }
}

/* Is this exact address already in the chain? Used only for the debug counts,
 * which are about addresses, not about how many socktypes they were asked for. */
static int chain_has_addr(const struct addrinfo *head, const unsigned char *key,
                          int klen) {
    const struct addrinfo *p;
    unsigned char k[ADDR_KEY_MAX];

    if (klen <= 0 || klen > ADDR_KEY_MAX)
        return 0;
    for (p = head; p; p = p->ai_next) {
        int kl = addr_key_of(p, k);
        if (kl == klen && memcmp(k, key, (size_t)klen) == 0)
            return 1;
    }
    return 0;
}

/* What we actually drop a duplicate on: address AND socktype AND protocol.
 * Dropping on the address alone would also remove the legitimate extra
 * SOCK_DGRAM/SOCK_RAW entries that libc returns for a client that resolves
 * without a service or a socktype hint (`getent ahostsv4`, NTP tools, ...),
 * i.e. it would change the answer for hosts we do not even pin. Same address +
 * same socket kind = the same destination offered twice = what must go away. */
static int chain_has_entry(const struct addrinfo *head, const unsigned char *key,
                          int klen, int socktype, int protocol) {
    const struct addrinfo *p;
    unsigned char k[ADDR_KEY_MAX];

    if (klen <= 0 || klen > ADDR_KEY_MAX)
        return 0;
    for (p = head; p; p = p->ai_next) {
        int kl = addr_key_of(p, k);
        if (kl == klen && memcmp(k, key, (size_t)klen) == 0 &&
            p->ai_socktype == socktype && p->ai_protocol == protocol)
            return 1;
    }
    return 0;
}

/* --- getaddrinfo family ----------------------------------------------------
 * Returned chain: pinned addresses first (pin-file order), then the real
 * resolver answer with any entry that repeats an already-pinned address for the
 * same socket kind removed.
 *
 * Lifetime rules (read these before touching the code):
 *   - We never allocate an addrinfo or a sockaddr ourselves. Every node in the
 *     chain we hand back comes from the real getaddrinfo() -- the pinned
 *     entries are built by resolving the pin's numeric address through it,
 *     exactly as the previous version did.
 *   - We only re-link ai_next pointers; we never copy or share a node, so a
 *     node appears in exactly one chain. glibc's freeaddrinfo() releases each
 *     node on its own (objdump of /usr/lib/aarch64-linux-gnu/libc.so.6
 *     freeaddrinfo: free(ai->ai_canonname); free(ai); per node -- disassembled
 *     here 2026-12-01), so splicing chains from separate getaddrinfo() calls
 *     is safe and one freeaddrinfo() on the head frees everything exactly
 *     once. => the caller must call freeaddrinfo() once on the returned head,
 *     as usual, and must NOT free any node itself: there is nothing to
 *     double-free.
 *   - Entries from the real answer that we drop (because their address is
 *     already in front) are unlinked and released by the real
 *     freeaddrinfo() before we return, so they can never leak into the
 *     caller's chain. */
int getaddrinfo(const char *node, const char *service,
                const struct addrinfo *hints, struct addrinfo **res) {
    getaddrinfo_fn real = real_ga();
    struct addrinfo *real_res = NULL, *head = NULL, *tail = NULL, *drop = NULL;
    char pins[MAX_PINS][64];
    int n = 0, pinned = 0, appended = 0, rc;

    if (!real)
        return EAI_SYSTEM;
    if (!res)
        return real(node, service, hints, res);

    if (node && *node)
        n = collect_pins(node, pins, MAX_PINS);

    /* Unpinned host: hand the caller's own pointer straight to the real
     * resolver -- unchanged behaviour, no re-linking, no filtering, and nothing
     * of ours in the chain. (Handing it our own local instead would leave the
     * caller with an untouched *res: measured here 2026-12-01, `getent
     * ahostsv4 localhost` then segfaults on the NULL, so this is the one place
     * where the out-parameter must not be re-pointed.) */
    if (n <= 0) {
        int app = 0;
        rc = real(node, service, hints, res);
        if (rc == 0 && res) {
            const struct addrinfo *p;
            for (p = *res; p; p = p->ai_next)
                app++;
        }
        dbg_line(node, 0, app);
        return rc;
    }

    /* Pinned host: the real answer goes into OUR local first, so we can
     * re-order it; the caller only ever sees the chain we assemble below. */
    rc = real(node, service, hints, &real_res);

    /* 1. the pinned addresses, in pin-file order. Resolving the numeric
     *    address through the real getaddrinfo() keeps hint handling (an
     *    AF_INET6-only query simply gets no AF_INET pin) and keeps the nodes
     *    libc-owned. Duplicated pins are skipped here too. */
    {
        int i;
        for (i = 0; i < n; i++) {
            struct addrinfo *ai = NULL;
            unsigned char key[ADDR_KEY_MAX];
            int klen;

            if (real(pins[i], service, hints, &ai) != 0 || !ai)
                continue;
            /* Detach-and-relink: walk the (possibly multi-entry) chain this
             * numeric lookup produced and keep only entries we have not got
             * already. `seen` is computed BEFORE linking, so the counters count
             * distinct addresses rather than socktypes. */
            while (ai) {
                struct addrinfo *next = ai->ai_next;
                int seen;

                ai->ai_next = NULL;
                klen = addr_key_of(ai, key);
                seen = klen && chain_has_addr(head, key, klen);
                if (seen && chain_has_entry(head, key, klen, ai->ai_socktype,
                                            ai->ai_protocol)) {
                    ai->ai_next = drop;
                    drop = ai;
                } else {
                    if (head)
                        tail->ai_next = ai;
                    else
                        head = ai;
                    tail = ai;
                    if (!seen)
                        pinned++;
                }
                ai = next;
            }
        }
    }

    /* 2. append the real answer behind them, dropping only entries that point
     *    at an address we already put in front for the same socket kind. */
    if (rc == 0) {
        struct addrinfo *cur = real_res;
        while (cur) {
            struct addrinfo *next = cur->ai_next;
            unsigned char key[ADDR_KEY_MAX];
            int klen = addr_key_of(cur, key);
            int seen = klen && chain_has_addr(head, key, klen);

            cur->ai_next = NULL;
            if (seen && chain_has_entry(head, key, klen, cur->ai_socktype,
                                        cur->ai_protocol)) {
                cur->ai_next = drop;
                drop = cur;
            } else {
                if (head)
                    tail->ai_next = cur;
                else
                    head = cur;
                tail = cur;
                if (!seen)
                    appended++;
            }
            cur = next;
        }
    }
    if (drop) {
        freeaddrinfo_fn fai = real_fai();
        if (fai)
            fai(drop); /* we own these detached duplicates; free them once */
    }

    dbg_line(node, pinned, appended);

    /* Every pinned entry was unusable (hints excluded AF_INET, say) and the
     * real lookup failed too: report the real error, as before. */
    if (!head) {
        if (rc == 0)
            return EAI_FAIL;
        return rc;
    }
    *res = head;
    return 0;
}

/* --- gethostbyname family --------------------------------------------------
 * Same ordering as getaddrinfo(): pinned addresses first (file order), then the
 * real answer, de-duplicated by address.
 *
 * Thread safety: the legacy API hands back a pointer to per-process storage, so
 * the old single static g_he/g_he_name (libpin.c:174-195 as measured
 * 2026-12-01) was shared by every thread -- one thread's result could be
 * rewritten under another's feet. The buffers below are thread-local, so each
 * caller only ever races with itself, which is what the API contract already
 * assumes ("the structure and its storage may be overwritten by a later call").
 * The addresses are copied into thread-local storage, so they stay valid even
 * though libc's own hostent for the real part is overwritten by the next call. */
static __thread struct hostent  tls_he;
static __thread char           *tls_aliases[1];
static __thread char           *tls_addrs[MAX_HE_LIST];
static __thread struct in_addr  tls_addr[MAX_HE_LIST];
static __thread char            tls_name[256];

/* Pinned IPv4s for node as binary addresses; returns the count. */
static int pin_addrs(const char *node, struct in_addr *out, int max) {
    char pins[MAX_PINS][64];
    int n = collect_pins(node, pins, MAX_PINS), i, k = 0;

    for (i = 0; i < n && k < max; i++)
        if (inet_pton(AF_INET, pins[i], &out[k]) == 1)
            k++;
    return k;
}

/* Append the addresses of a real hostent, skipping ones already present. */
static int append_real_addrs(const struct hostent *he, struct in_addr *out,
                             int n, int max) {
    int i, k = n;
    const char *a;

    if (!he || he->h_addrtype != AF_INET || he->h_length != (int)sizeof(struct in_addr) ||
        !he->h_addr_list)
        return n;
    for (i = 0; he->h_addr_list[i] && k < max; i++) {
        int dup = 0, j;
        a = he->h_addr_list[i];
        for (j = 0; j < k; j++)
            if (memcmp(&out[j], a, sizeof(struct in_addr)) == 0) {
                dup = 1;
                break;
            }
        if (!dup)
            memcpy(&out[k++], a, sizeof(struct in_addr));
    }
    return k;
}

/* Fill the thread-local hostent from `addrs` (already in the right order).
 * One slot of tls_addrs is reserved for the NULL terminator. */
static struct hostent *fill_tls_he(const char *node, const struct in_addr *addrs,
                                   int n) {
    int i;

    if (n > MAX_HE_LIST - 1)
        n = MAX_HE_LIST - 1;
    snprintf(tls_name, sizeof(tls_name), "%s", node);
    /* The addresses are COPIED into thread-local storage: the caller keeps this
     * hostent until its next call, and the source array is the caller's stack
     * frame (and, for the real part, libc's own buffer), neither of which
     * outlives this function. */
    for (i = 0; i < n; i++) {
        tls_addr[i] = addrs[i];
        tls_addrs[i] = (char *)&tls_addr[i];
    }
    tls_addrs[n] = NULL;
    tls_aliases[0] = NULL;

    tls_he.h_name = tls_name;
    tls_he.h_aliases = tls_aliases;
    tls_he.h_addrtype = AF_INET;
    tls_he.h_length = sizeof(struct in_addr);
    tls_he.h_addr_list = tls_addrs;
    return &tls_he;
}

/* Pinned-first hostent for node, or NULL when node is not pinned (the caller
 * then falls through to the real resolver, unchanged). *pinned_out /
 * *appended_out are the counts reported on the debug line. */
static struct hostent *he_from_pins(const char *node, int af, int *pinned_out,
                                    int *appended_out) {
    struct in_addr addrs[MAX_HE_LIST];
    struct hostent *real_he;
    int n, total = MAX_HE_LIST - 1; /* one slot reserved for the NULL term. */

    if (pinned_out)
        *pinned_out = 0;
    if (appended_out)
        *appended_out = 0;
    if (!node || !*node)
        return NULL;
    n = pin_addrs(node, addrs, total);
    if (n < 1)
        return NULL;
    if (pinned_out)
        *pinned_out = n;
    /* Best effort: keep the real answer behind the pins. The old code returned
     * only the first pinned IP; measured 2026-12-01 that is the same
     * no-fallback trap the getaddrinfo path had. */
    if (af == AF_INET) {
        ghbn_fn rg = real_ghbn();
        if (rg) {
            real_he = rg(node);
            n = append_real_addrs(real_he, addrs, n, total);
        }
    }
    if (appended_out)
        *appended_out = n - *pinned_out;
    return fill_tls_he(node, addrs, n);
}

struct hostent *gethostbyname(const char *name) {
    int pinned = 0, appended = 0;
    struct hostent *he = he_from_pins(name, AF_INET, &pinned, &appended);

    if (he) {
        dbg_line(name, pinned, appended);
        return he;
    }
    dbg_line(name, 0, 0);
    return real_ghbn()(name);
}

struct hostent *gethostbyname2(const char *name, int af) {
    int pinned = 0, appended = 0;

    if (af == AF_INET) {
        struct hostent *he = he_from_pins(name, af, &pinned, &appended);
        if (he) {
            dbg_line(name, pinned, appended);
            return he;
        }
    }
    dbg_line(name, 0, 0);
    return real_ghbn2()(name, af);
}

/* Pack `n` addresses into the caller-supplied buffer of the _r API.
 * Layout: h_name string | aliases{NULL} | addr_list{n+1} | n * in_addr. */
static int fill_hostent_r(const char *node, const struct in_addr *addrs, int n,
                          struct hostent *ret, char *buf, size_t buflen,
                          struct hostent **result, int *h_errnop) {
    size_t off = 0;
    int i;

    if (h_errnop)
        *h_errnop = 0;
    *result = NULL;
    if (n <= 0)
        return ENOENT;

#define ALIGN_UP(x) (((x) + sizeof(void *) - 1) & ~(sizeof(void *) - 1))

    if (buflen < strlen(node) + 1)
        goto too_small;
    memcpy(buf, node, strlen(node) + 1);
    ret->h_name = buf;
    off = ALIGN_UP(strlen(node) + 1);

    if (buflen < off + sizeof(char *))
        goto too_small;
    ret->h_aliases = (char **)(buf + off);
    ret->h_aliases[0] = NULL;
    off += sizeof(char *);

    off = ALIGN_UP(off);
    if (buflen < off + (size_t)(n + 1) * sizeof(char *) +
                         (size_t)n * sizeof(struct in_addr))
        goto too_small;
    ret->h_addr_list = (char **)(buf + off);
    for (i = 0; i < n; i++) {
        struct in_addr *ia =
            (struct in_addr *)(buf + off + (size_t)(n + 1) * sizeof(char *) +
                               (size_t)i * sizeof(struct in_addr));
        *ia = addrs[i];
        ret->h_addr_list[i] = (char *)ia;
    }
    ret->h_addr_list[n] = NULL;
    ret->h_addrtype = AF_INET;
    ret->h_length = sizeof(struct in_addr);
    *result = ret;
    return 0;

too_small:
    if (h_errnop)
        *h_errnop = ERANGE;
    return ERANGE;
}

/* Pinned-first answer for the reentrant API. The caller's buffer is first used
 * by the real gethostbyname_r() to obtain the real answer; those addresses are
 * copied to the stack before the buffer is packed with our own layout, so no
 * pointer into the buffer is read after it is overwritten. If the merged set
 * does not fit, fall back to the pinned-only set (what the previous version
 * wrote), and only then report ERANGE. */
static int ghbn_r_pinned(const char *name, int af, struct hostent *ret,
                         char *buf, size_t buflen, struct hostent **result,
                         int *h_errnop, int *pinned_out, int *appended_out) {
    struct in_addr addrs[MAX_HE_LIST];
    struct hostent *rhe = NULL;
    int rerr = 0, n, rc, pinned;

    n = pin_addrs(name, addrs, MAX_HE_LIST);
    if (n < 1)
        return -1; /* not pinned: caller must fall through to the real API */
    pinned = n;

    if (af == AF_INET) {
        ghbn_r_fn rg = real_ghbn_r();
        if (rg) {
            int inner_err = 0;
            if (rg(name, ret, buf, buflen, &rhe, &inner_err) == 0)
                n = append_real_addrs(rhe, addrs, n, MAX_HE_LIST);
            else
                rerr = inner_err;
        }
    }
    *pinned_out = pinned;
    *appended_out = n - pinned;

    rc = fill_hostent_r(name, addrs, n, ret, buf, buflen, result, h_errnop);
    if (rc == ERANGE && pinned < n)
        rc = fill_hostent_r(name, addrs, pinned, ret, buf, buflen, result,
                            h_errnop);
    if (rc == ERANGE && rerr)
        return rerr; /* the real lookup needed a bigger buffer too */
    return rc;
}

int gethostbyname_r(const char *name, struct hostent *ret, char *buf,
                    size_t buflen, struct hostent **result, int *h_errnop) {
    int pinned = 0, appended = 0, rc = ghbn_r_pinned(name, AF_INET, ret, buf,
                                                     buflen, result, h_errnop,
                                                     &pinned, &appended);
    if (rc < 0) {
        dbg_line(name, 0, 0);
        return real_ghbn_r()(name, ret, buf, buflen, result, h_errnop);
    }
    dbg_line(name, pinned, appended);
    return rc;
}

int gethostbyname2_r(const char *name, int af, struct hostent *ret, char *buf,
                     size_t buflen, struct hostent **result, int *h_errnop) {
    int pinned = 0, appended = 0, rc = ghbn_r_pinned(name, af, ret, buf,
                                                     buflen, result, h_errnop,
                                                     &pinned, &appended);
    if (rc < 0) {
        dbg_line(name, 0, 0);
        return real_ghbn2_r()(name, af, ret, buf, buflen, result, h_errnop);
    }
    dbg_line(name, pinned, appended);
    return rc;
}
