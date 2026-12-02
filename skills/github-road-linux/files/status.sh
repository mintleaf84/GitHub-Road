#!/bin/sh
# status.sh -- 一屏看清「GitHub-Road 到底有没有在自愈」。
#
# 只读：不启动任何东西、不写任何文件、不改任何配置（可以放心在别的脚本里跑）。
# 输出是稳定的 [section] key=value 行，方便机器判断；每行问题后面跟一条修法。
# 退出码：0 = 调度器在跑且 pin 不旧；1 = 调度器不在，或 pin 比 STALE_FACTOR×周期还旧。
#
#SRC: 本机实测（2026-12-01）：daemon 在 2026-10-30 05:52 无声死掉、lock 里留着死 pid
#      14063，日志空窗 32 天没人发现 → 必须有「调度器是否在跑 / 上次心跳」这一段。
#
# 环境变量（每一项的默认值、单位和出处都写在下面的 CONFIG 块里，这里只列名字）：
#   GITHUB_ROAD_PIN                    pin 文件路径（默认 ~/.hermes/github-pin）
#   GITHUB_ROAD_LOG                    日志路径（默认 ~/.hermes/github-road.log）
#   GITHUB_ROAD_SO                     libpin.so 路径（默认同目录 libpin.so）
#   GITHUB_ROAD_DAEMON_LOCK            daemon 的 lock 路径（与 github-road-daemon.sh /
#                                      ensure-running.sh 同一个变量）
#   GITHUB_ROAD_GIT_RESOLVE_LIST       select 写下的 git 固定项清单（与 select/uninstall 同名）
#   GITHUB_ROAD_INTERVAL               周期兜底值，s（只有 lock 里没有周期时才用，默认 900 s）
#   GITHUB_ROAD_STATUS_STALE_FACTOR    判旧倍数：超过 N×周期 就报警（默认 2）
#   GITHUB_ROAD_STATUS_LOG_WINDOW      统计日志时读最后多少行（默认 200 行）
#   GITHUB_ROAD_STATUS_LOG_PREVIEW     直接打印最后几行日志（默认 5 行）
#   GITHUB_ROAD_STATUS_MIN_DEPTH       每台主机少于几个 IP 就警告「无失败转移」（默认 2）
# 固定值（不可调，见 CONFIG 下半段）：AGE_SENTINEL = ps -o etimes= 在本机失败时返回的
#   哨兵数（2^32-1）。用它判断 ps 给的年龄是否可信；不可信就改用 pid 文件 mtime 或日志
#   心跳，并把所用来源标在 age-src= 里。
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"

# ============================================================================
# CONFIG —— 本脚本所有可调参数都在这一块：单位（s = 秒，n = 行数/个数）、
# #SRC: 出处，以及可覆盖它的环境变量名。status.sh 只读，所以这里没有任何写操作。
# ============================================================================
PIN_FILE="${GITHUB_ROAD_PIN:-$HOME/.hermes/github-pin}"
LOG_FILE="${GITHUB_ROAD_LOG:-$HOME/.hermes/github-road.log}"
LOCK="${GITHUB_ROAD_DAEMON_LOCK:-$HOME/.hermes/.github-road-daemon.lock}"
# 与 select-github-ip.sh 写清单、uninstall.sh 撤清单用的是同一个变量名和同一个默认路径，
# 否则「一致性检查」比对的就不是同一份文件。
RESOLVE_LIST="${GITHUB_ROAD_GIT_RESOLVE_LIST:-$HOME/.hermes/github-road-git-resolve.list}"
SO="${GITHUB_ROAD_SO:-$HERE/libpin.so}"
#SRC: 900s 与 github-road-daemon.sh 的默认周期一致（封锁分钟级抖动、单轮 71s）。
#      这里只是「lock 里没有周期可读时」的兜底显示值；真实周期优先取 lock。
INTERVAL_FALLBACK="${GITHUB_ROAD_INTERVAL:-900}"       # s
#SRC: 2×周期 的判旧口径：允许漏一轮（单轮择优实测 71s，机器忙时会拖慢），不允许漏两轮。
STALE_FACTOR="${GITHUB_ROAD_STATUS_STALE_FACTOR:-2}"   # n ×周期
#SRC: 日志窗口 200 行：实测每轮 select 在日志里约 10 行（347 行 / 44 轮 ≈ 8 行），
#      200 行 ≈ 最近 ~20 轮 ≈ 900s 周期下约 5 小时的自愈历史。
LOG_WINDOW="${GITHUB_ROAD_STATUS_LOG_WINDOW:-200}"     # n 行
LOG_PREVIEW="${GITHUB_ROAD_STATUS_LOG_PREVIEW:-5}"     # n 行：只用于「把最后几行原样贴出来」
#SRC: 实测（2026-12-01）：pin 里两个 IP 时 curl/git 会自动失败转移到第二个，只有一个 IP 时
#      直接失败 —— 所以「深度 < 2」必须报警，这正是 pin 保住会话的方式。
MIN_DEPTH="${GITHUB_ROAD_STATUS_MIN_DEPTH:-2}"         # n 个 IP/主机
# ---------------------------------------------------------------------------
# 固定值（不是可调参数，改了就没有意义）：
# ---------------------------------------------------------------------------
#SRC: 本机实测（2026-12-01）：这个容器里 procps 读不到 boot time，`ps -o etimes=` 对
#      **任何** pid 都返回 4294967295 = (unsigned)-1 = 2^32-1；/proc/uptime 与
#      /proc/<pid>/stat 的 start 字段也互相矛盾（proxy.sh 因此干脆不打印 age）。
#      所以 ps 给的运行时长必须先过这道合理性检查，不能直接当事实打印。
#      取 2^32-1 作哨兵：凡空值、非纯数字，或 >= 这个数（= 2^31 量级，一条命令不可能
#      跑 68 年）都判为「不可信」，改从 pid 文件 mtime / 日志心跳推。
AGE_SENTINEL=4294967295                                # s，2^32-1：ps 失败时的哨兵值

BAD=0
say() { printf '%s\n' "$*"; }
now() { date +%s; }
mtime() { stat -c %Y "$1" 2>/dev/null || date -r "$1" +%s 2>/dev/null || printf '0'; }

# ---- 1. 调度器：daemon pid / 运行时长 / 最后一次心跳 -------------------------------
# ensure-running.sh --check 只读不启动。
ENS_OUT="$(sh "$HERE/ensure-running.sh" --check 2>&1)"
DAEMON_PID=""
INTERVAL="$INTERVAL_FALLBACK"
case "$ENS_OUT" in
    *"ok running pid="*)
        DAEMON_PID="$(printf '%s' "$ENS_OUT" | sed -n 's/.*pid=\([0-9]*\).*/\1/p')"
        iv="$(printf '%s' "$ENS_OUT" | sed -n 's/.*interval=\([0-9]*\).*/\1/p')"
        [ -n "$iv" ] && INTERVAL="$iv"
        ;;
esac

# 两档节奏（github-road-daemon.sh 的设计）：INTERVAL 是**便宜复核**的周期，完整择优每
# FULL_EVERY 个 tick 一次。周期从 ensure-running 的输出取（它就是从 lock 读的），
# full_every 只有 daemon 自己知道 -> 直接读 lock 的第 4 字段（旧版本只有 3 个字段，
# 读不到就如实说「旧版本」，不猜一个数）。
# 这里只**显示**完整择优的节奏，不参与判旧：判旧用的是便宜复核的周期（每个 tick 都会
# 重写 pin 文件，所以 pin 年龄的正确上界就是「便宜周期 + 一轮耗时」，与完整周期无关）。
#SRC: 「真实一轮还要加上探测耗时」不是修辞：本机日志 2026-12-01 同一 daemon 的四轮完整
#      择优 run wall = 222s / 253s / 268s / 353s（97 个候选），便宜复核一轮 = 97s
#      （28 个候选）。所以名义周期 1800s 的实际节奏是 1800s + 一轮耗时，显示时必须说明。
FULL_EVERY=""
if [ -f "$LOCK" ]; then
    FULL_EVERY="$(awk 'NR==1 { print $4 }' "$LOCK" 2>/dev/null)"
    case "$FULL_EVERY" in ''|*[!0-9]*) FULL_EVERY="" ;; esac
fi
FULL_PERIOD=""
[ -n "$FULL_EVERY" ] && FULL_PERIOD=$(( INTERVAL * FULL_EVERY ))   # s，名义值：真实值还要加上一轮耗时

# 日志里最后一条 [daemon] alive 心跳（daemon 每轮都会写 t=<epoch>）。
heartbeat_line() { grep -a '\[daemon\] alive' "$LOG_FILE" 2>/dev/null | tail -n 1; }

# daemon 的年龄：按可信度从高到低取第一个能用的来源，并把来源标出来。
# 绝不把不可信的数当年龄打印（见 CONFIG 的 AGE_SENTINEL）。
#   ps-etimes      真年龄，但本机 procps 读不到 boot time -> 直接判不可信
#   pidfile-mtime 真年龄的近似：lock 文件是 daemon 启动时 exec 9>> 打开的，mtime 就是它开始跑的时刻
#   heartbeat-age 不是年龄，是「距上次心跳」：只能当**下界**，所以标得很清楚
daemon_age() {   # 全局: DAEMON_AGE DAEMON_AGE_SRC
    DAEMON_AGE=""; DAEMON_AGE_SRC="unknown"
    a="$(ps -o etimes= -p "$DAEMON_PID" 2>/dev/null | tr -d ' ')"
    case "$a" in
        ''|*[!0-9]*) : ;;                       # 空 / 不是纯数字 = 不可信
        *) if [ "$a" -lt "$AGE_SENTINEL" ] 2>/dev/null; then
               DAEMON_AGE="$a"; DAEMON_AGE_SRC="ps-etimes"; return
           fi ;;
    esac
    if [ -f "$LOCK" ]; then
        lm="$(mtime "$LOCK")"
        case "$lm" in
            ''|*[!0-9]*) : ;;
            0) : ;;                             # mtime 读不到时 mtime() 给 0
            *) DAEMON_AGE=$(( $(now) - lm )); DAEMON_AGE_SRC="pidfile-mtime"; return ;;
        esac
    fi
    hbt="$(printf '%s' "$(heartbeat_line)" | sed -n 's/.*t=\([0-9]*\).*/\1/p')"
    [ -n "$hbt" ] && { DAEMON_AGE=$(( $(now) - hbt )); DAEMON_AGE_SRC="heartbeat-age(>=)"; }
}

say '[scheduler] ---'
if [ -n "$DAEMON_PID" ]; then
    daemon_age
    say "[scheduler] OK daemon pid=$DAEMON_PID age=${DAEMON_AGE:-unknown}s(age-src=${DAEMON_AGE_SRC}) interval=${INTERVAL}s(revalidate tick)"
    if [ -n "$FULL_PERIOD" ]; then
        say "[scheduler]   full selection every ${FULL_EVERY} ticks ~= ${FULL_PERIOD}s（名义值；真实一轮还要加上探测耗时，见本机日志的 run wall）"
    else
        say "[scheduler]   (lock 里没有 full_every 字段 = 这个 daemon 跑的是旧版本，没有两档节奏)"
    fi
    if [ -f "$LOG_FILE" ]; then
        hb="$(heartbeat_line)"
        if [ -n "$hb" ]; then
            say "[scheduler] last-heartbeat: $hb"
            hbt="$(printf '%s' "$hb" | sed -n 's/.*t=\([0-9]*\).*/\1/p')"
            if [ -n "$hbt" ]; then
                hb_age=$(( $(now) - hbt ))
                # 心跳超过 STALE_FACTOR×周期 = 循环卡住了（select 挂死、睡眠没返回）
                if [ "$hb_age" -gt $(( STALE_FACTOR * INTERVAL )) ]; then
                    say "[scheduler] !! 心跳已 ${hb_age}s 没更新（阈值 ${STALE_FACTOR}×${INTERVAL}s）-> 修法: kill -TERM $DAEMON_PID 然后 sh $HERE/ensure-running.sh"
                    BAD=1
                fi
            fi
        else
            say "[scheduler] !! 日志里没有 heartbeat（这个 daemon 跑的是旧版本代码）-> 修法: kill -TERM $DAEMON_PID 然后 sh $HERE/ensure-running.sh"
        fi
    else
        say "[scheduler] !! 日志文件不存在: $LOG_FILE"
    fi
else
    say "[scheduler] NO SCHEDULER — 修法: sh $HERE/ensure-running.sh"
    say "[scheduler]   (cron 也不在跑: $(ps -e 2>/dev/null | grep -icE '[c]rond?$') 个 cron 进程；本机实测就是这样)"
    BAD=1
fi

# ---- 2. pin 文件：年龄 + 每台主机几条 + 深度 ---------------------------------------
say '[pin] ---'
if [ -f "$PIN_FILE" ]; then
    pa=$(( $(now) - $(mtime "$PIN_FILE") ))
    say "[pin] file=$PIN_FILE age=${pa}s mtime=$(date -r "$PIN_FILE" '+%Y-%m-%d %H:%M:%S' 2>/dev/null)"
    if [ "$pa" -gt $(( STALE_FACTOR * INTERVAL )) ]; then
        say "[pin] !! 已 ${pa}s 没更新（阈值 ${STALE_FACTOR}×${INTERVAL}s）-> 修法: sh $HERE/ensure-running.sh 让它重选，或 bash $HERE/fix-now.sh 立刻重选并验证"
        BAD=1
    fi
    awk '!/^#/ && NF >= 2 { c[$1]++; d[$1] = d[$1] " " $2 }
         END { for (h in c) printf "[pin] host=%s entries=%d ips=%s\n", h, c[h], d[h] }' "$PIN_FILE"
    # 深度低于 MIN_DEPTH = 没有失败转移（阈值与出处在 CONFIG）。实测：两 IP 的列表
    # curl/git 会自动试第二个，一个 IP 就直接失败 —— pin 的「深度」才是保住会话的东西。
    awk -v min_depth="$MIN_DEPTH" '!/^#/ && NF >= 2 { c[$1]++ } END { for (h in c) if (c[h] < min_depth) printf "[pin] !! %s 只有 1 个 IP（无失败转移）-> 修法: bash %s/fix-now.sh 重选\n", h, o }' o="$HERE" "$PIN_FILE"
    # stale 标记：select 会把 "# stale since ..." 写在它保护的那几行前面
    awk '/^[[:space:]]*# stale since/ { s=$0; sub(/^[[:space:]]*#[[:space:]]*stale[[:space:]]+since[[:space:]]*/,"",s); pending=1; next }
         !/^#/ && NF >= 2 { if (pending) { printf "[stale] %s 沿用的是旧 IP（自 %s）-> 该主机的 pin 不可信\n", $1, s; pending=0 } }' "$PIN_FILE"
    n_pin=$(awk '!/^#/ && NF >= 2 { n++ } END { print n + 0 }' "$PIN_FILE")
    say "[pin] total-entries=$n_pin"
else
    say "[pin] !! 不存在: $PIN_FILE -> 修法: bash $HERE/fix-now.sh（或跑 select-github-ip.sh）"
    BAD=1
fi

# ---- 3. 最近日志 + 每台主机的成功/沿用/失败计数 -----------------------------------
say '[log] ---'
if [ -f "$LOG_FILE" ]; then
    say "[log] file=$LOG_FILE tail=$LOG_WINDOW lines"
    tail -n "$LOG_PREVIEW" "$LOG_FILE" 2>/dev/null | sed 's/^/[log]   /'
    tail -n "$LOG_WINDOW" "$LOG_FILE" 2>/dev/null |
        # 日志格式是 "<date> <time> <action> <host> …"（select 与 daemon 都这样写），
        # 所以 action 在第 3 列、host 在第 4 列；stale/fail 行的 host 带尾随冒号，要去掉
        # 否则同一主机会被统计成两个键。
        awk '$3 == "pick" { h = $4; sub(/:$/, "", h); p[h]++; seen[h] = 1 }
             $3 == "stale" { h = $4; sub(/:$/, "", h); s[h]++; seen[h] = 1 }
             $3 == "fail"  { h = $4; sub(/:$/, "", h); f[h]++; seen[h] = 1 }
             END { for (k in seen)
                       printf "[log] host=%s pick=%d stale=%d fail=%d\n", k, p[k] + 0, s[k] + 0, f[k] + 0 }' |
        sort
    rounds="$(tail -n "$LOG_WINDOW" "$LOG_FILE" 2>/dev/null | grep -c 'select-github-ip start' || true)"
    say "[log] 窗口内约 ${rounds:-0} 轮择优（${LOG_WINDOW} 行）"
else
    say "[log] 没有日志文件: $LOG_FILE"
fi

# ---- 4. git 的 http.curloptResolve 与列表文件是否一致 ------------------------------
#SRC: 第二条生效通道（不需要 shim）：`git -c http.curloptResolve="github.com:443:ip1,ip2"`
#      实测在默认解析器失败时 1s 内完成（git>=2.37，本机 2.43）；列表文件是撤销它的依据，
#      两边不一致 = 有残留固定项或列表被手改过。
say '[resolve] ---'
normalize() { tr ',' '\n' | grep -Eo '^[^[:space:]#]+:[0-9]+:[0-9.]+$' | sort -u; }
if command -v git >/dev/null 2>&1; then
    git_entries="$(git config --global --get-all http.curloptResolve 2>/dev/null | normalize)"
    say "[resolve] git config http.curloptResolve: entries=$(printf '%s\n' "$git_entries" | grep -c . )"
    printf '%s\n' "$git_entries" | grep . | sed 's/^/[resolve]   /'
    if [ ! -f "$RESOLVE_LIST" ]; then
        say "[resolve] list=missing ($RESOLVE_LIST) — 没有可撤销的记录（不是本机写的，或已 uninstall）"
    else
        # 先判断存在再读：重定向失败是 shell 自己报错，2>/dev/null 挡不住。
        list_entries="$(normalize <"$RESOLVE_LIST")"
        say "[resolve] list=$RESOLVE_LIST entries=$(printf '%s\n' "$list_entries" | grep -c .)"
        if [ "$git_entries" = "$list_entries" ]; then
            say "[resolve] match=yes（git 固定项与列表一致）"
        else
            say "[resolve] !! match=no：git 里的固定项与列表不一致（残留或手改）-> 修法: bash $HERE/uninstall.sh 撤销后再 bash $HERE/install.sh"
        fi
    fi
else
    say "[resolve] 没有 git 命令：这一项无法检查"
fi

# ---- 5. 当前 shell 里 shim 到底加载了没有 -----------------------------------------
#SRC: ~/.bashrc:5 的 `[ -z "$PS1" ] && return` 使非交互 shell（cron/CI/agent/bash -c）
#      永远不会加载 shim —— 所以这一项必须显式报出来，并用 ghr 或 .profile 修。
say '[shim] ---'
case ":${LD_PRELOAD:-}:" in
    *":$SO:"*) say "[shim] active: LD_PRELOAD 里有 $SO" ;;
    *)
        say "[shim] inactive: 当前 shell 没有加载 $SO"
        say "[shim]   修法（任选一条，都不需要 root）:"
        say "[shim]     1) 用 ghr 跑命令:  ghr git pull"
        say "[shim]     2) source $HERE/gh-road-env.sh"
        say "[shim]     3) 重跑 install.sh 并 source ~/.profile（login shell 走这条）"
        ;;
esac

# ---- 结论 -------------------------------------------------------------------------
if [ "$BAD" = 0 ]; then
    say '[status] 结论：自愈在跑，pin 不旧。'
    exit 0
fi
say '[status] 结论：有问题（见上面 !! / NO SCHEDULER 行）。'
exit 1
