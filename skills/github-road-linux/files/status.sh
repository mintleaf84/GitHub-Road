#!/bin/sh
# status.sh -- 一屏看清「GitHub-Road 到底有没有在自愈」。
#
# 只读：不启动任何东西、不写任何文件、不改任何配置（可以放心在别的脚本里跑）。
# 输出是稳定的 [section] key=value 行，方便机器判断；每行问题后面跟一条修法。
# 退出码：0 = 调度器在跑且 pin 不旧；1 = 调度器不在，或 pin 比 STALE_FACTOR×周期还旧。
# 「调度器」有两种，两种都算：常驻 daemon（pidfile + 日志心跳），或 crontab 两档日程
# （marker 块 + 块里的脚本就是本目录 + 日志窗口里有近期轮次）。哪一档都不成立才报
# NO SCHEDULER，并且要指出缺的是哪一条。所有周期都带来源（src=…），不打印猜出来的阈值。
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
# 周期的**唯一主人是 github-road-daemon.sh 的 CONFIG**（「周期默认只有一个主人」）。
# 这里以前写死 900：那份默认已改成「便宜复核 300s / 完整择优每 6 tick」，于是本文件的
# 判旧阈值停在上一代 —— 本机 2026-12-03 实测：cron 每 300s 跑一次，而 pin 年龄 25 分钟
# 仍被判「不旧」。现在按名字去那份 CONFIG 里取；取不到就明确说取不到并退回 900，
# 而不是假装知道。来源记在 INTERVAL_SRC，输出里会打印（与 age-src= 同一套做法）。
DAEMON_SH="$HERE/github-road-daemon.sh"
# 从 daemon 的 CONFIG 行（INTERVAL="${GITHUB_ROAD_INTERVAL:-300}"）里取那个默认数。
# 认的是「变量名 + :-默认」这个形状，不认具体数字，也不复制它。
daemon_default_interval() {
    [ -f "$DAEMON_SH" ] || return 1
    sed -n 's/^INTERVAL="\${GITHUB_ROAD_INTERVAL:-\([0-9]*\)}".*/\1/p' "$DAEMON_SH" | head -n 1
}
DAEMON_INTERVAL_DEFAULT="$(daemon_default_interval || true)"
case "$DAEMON_INTERVAL_DEFAULT" in ''|*[!0-9]*) DAEMON_INTERVAL_DEFAULT="" ;; esac
INTERVAL_FALLBACK="${GITHUB_ROAD_INTERVAL:-${DAEMON_INTERVAL_DEFAULT:-900}}"   # s
# dimless: 这个 900 只在「daemon 的 CONFIG 读不到」时兜底，读到了就用它，见上面 #SRC。
INTERVAL_SRC="env:GITHUB_ROAD_INTERVAL"
[ -n "${GITHUB_ROAD_INTERVAL:-}" ] || INTERVAL_SRC="${DAEMON_INTERVAL_DEFAULT:+github-road-daemon.sh:CONFIG}${DAEMON_INTERVAL_DEFAULT:-+fallback-900}"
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
        [ -n "$iv" ] && { INTERVAL="$iv"; INTERVAL_SRC="lock:ensure-running"; }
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

# ---- 1b. cron 这一路的证据：安装块 + 块指向本目录 + 日志里的近期轮次 ----------------
#SRC: 本机实测（2026-12-03）：install.sh 检测到 crond 时**故意不起 daemon**（它自己说
#      「这种机器上不需要常驻 daemon」），而这一段过去只测 daemon pidfile —— 于是在 cron
#      明明在跑（日志里 02:33:01 有完整一轮 mode=full）的机器上照样打 NO SCHEDULER 并
#      exit 1，括号里还印一句与实际计数无关的固定话。判据必须与 install.sh 的决策一致：
#      (1) crontab 里有本安装的 marker 块；(2) 块里跑的脚本就是本目录 —— 换过安装路径时
#      旧块不算证据（本机今天就同时存在两份安装）；(3) 日志窗口里有近期轮次。
#      三者缺一才叫没有调度器，并且要说清缺的是哪一样。
CRON_MARKER='# >>> github-road-linux >>>'      # 与 install.sh / uninstall.sh 同一个字符串
cron_block() {
    command -v crontab >/dev/null 2>&1 || return 0
    crontab -l 2>/dev/null | awk -v b="$CRON_MARKER" '
        $0 == b { inb = 1; next }
        inb && /<<< github-road-linux <<</ { exit }
        inb { print }'
}
# 便宜复核那一行的调度字段 -> 周期（分钟）。只认两种写法：*/N 与逗号分钟表（如 3,33）。
# 解析不出来就返回空，调用方必须明说「周期推不出来」，不能拿猜的数当阈值。
cron_cheap_minutes() {
    cron_block | grep -- '--revalidate' | head -n 1 | awk '{
        f = $1
        if (f ~ /^\*\/[0-9]+$/)            { print substr(f, 3) + 0 }
        else if (f ~ /^[0-9]+(,[0-9]+)+$/) { n = split(f, m, ","); if (n >= 2) { d = m[2] - m[1]; print (d > 0 ? d : int(60 / n)) } }
    }'
}
# 最近一轮择优（start 或 end 都算：start 还能抓到「跑起来了但挂住」那种）。
last_round_line() { grep -a 'select-github-ip ' "$LOG_FILE" 2>/dev/null | tail -n 1; }
# 日志行前缀是 "<date> <time>"，转成 epoch；转不动就返回空（不猜时间）。
line_epoch() { date -d "$(printf '%s' "${1:-}" | awk '{ print $1 " " $2 }')" +%s 2>/dev/null || true; }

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
    # 没有 daemon 不等于没有调度器：先查 cron 这一路（判据与出处见上面 #SRC）。
    CRON_LINES="$(cron_block)"
    CRON_BLOCK_DIR=""
    if [ -n "$CRON_LINES" ]; then
        CRON_BLOCK_DIR="$(printf '%s\n' "$CRON_LINES" | grep -o "[^'\"]*select-github-ip\.sh" | head -n 1)"
    fi
    if [ -n "$CRON_LINES" ] && printf '%s\n' "$CRON_LINES" | grep -qF "$HERE/select-github-ip.sh"; then
        mins="$(cron_cheap_minutes)"
        case "$mins" in ''|*[!0-9]*) mins="" ;; esac
        if [ -n "$mins" ]; then
            INTERVAL=$(( mins * 60 )); INTERVAL_SRC="crontab:调度字段(${mins}m)"
        else
            INTERVAL_SRC="$INTERVAL_SRC + crontab 字段解析不出周期"
        fi
        rl="$(last_round_line)"
        ra="$(line_epoch "$rl")"
        case "$ra" in ''|*[!0-9]*) ra="" ;; esac
        [ -n "$ra" ] && ra=$(( $(now) - ra ))
        if [ -z "$rl" ]; then
            say "[scheduler] !! cron 装着（每 ${INTERVAL}s 一档，src=${INTERVAL_SRC}），但日志窗口里没有一轮择优 -> 调度器没在干活"
            say "[scheduler]   修法: 先确认 crond 在跑（service crond status / systemctl status crond），再 bash $HERE/fix-now.sh 手工跑一轮"
            BAD=1
        elif [ -z "$ra" ]; then
            say "[scheduler] !! 日志里最近一轮的时间戳读不出（不猜）: $rl"
            BAD=1
        elif [ "$ra" -le $(( STALE_FACTOR * INTERVAL )) ]; then
            say "[scheduler] OK via cron — crontab 块指向本目录（$HERE），不需要常驻 daemon"
            say "[scheduler]   便宜复核周期 ${INTERVAL}s(src=${INTERVAL_SRC})；距上一轮 ${ra}s（阈值 ${STALE_FACTOR}×${INTERVAL}s）"
            say "[scheduler]   最近一轮: $(printf '%s' "$rl" | cut -c1-110)"
        else
            say "[scheduler] !! crontab 装着但没在跑：最近一轮距今 ${ra}s（阈值 ${STALE_FACTOR}×${INTERVAL}s，src=${INTERVAL_SRC}）"
            say "[scheduler]   修法: 确认 crond 在跑（service crond status），再 bash $HERE/fix-now.sh 手工跑一轮，看是不是 cron 条目没被触发"
            BAD=1
        fi
    elif [ -n "$CRON_LINES" ]; then
        say "[scheduler] !! crontab 里有 github-road 块，但它跑的是 $CRON_BLOCK_DIR —— 不是本目录（$HERE）"
        say "[scheduler]   旧安装留下的块不能证明本安装活着 -> 修法: bash $HERE/uninstall.sh 清掉，再 bash $HERE/install.sh"
        BAD=1
    else
        say "[scheduler] NO SCHEDULER — 没有 daemon，crontab 里也没有本安装的块（marker: $CRON_MARKER）"
        say "[scheduler]   修法: bash $HERE/install.sh（有 crond 就走 cron 两档），或 sh $HERE/ensure-running.sh（起 daemon）"
        BAD=1
    fi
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
