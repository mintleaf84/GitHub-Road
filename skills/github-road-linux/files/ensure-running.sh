#!/bin/sh
# ensure-running.sh -- 幂等地保证「自愈调度器（github-road-daemon.sh）」在跑。
#
# 这是唯一一个「启动自愈」的入口：shell hook、cron、ghr、install.sh 都可以反复调它，
# 它不联网、不选 IP，只做进程检查 + 最多启动一个 daemon。
#
# 输出（机器可读，方便 status.sh / install.sh 解析；字段之间用空格分隔）：
#   ok running pid=<pid> interval=<s> interval_src=<..> script=<path> \
#            [full_every=<n> full_period_s=<s>]        # 本来就在跑
#   started pid=<pid> interval=<s> interval_src=<..> [full_every=<n> full_period_s=<s>]
#   FAIL <原因>                                       # 起不来
# interval / full_every / full_period_s **全部来自 lock**（daemon 自己写的权威值），
# 本脚本不持有任何周期默认值 —— 见下面 CONFIG 里的说明。
# 退出码：0 = 已在跑或已启动；3 = --check 且没在跑；1 = 启动失败。
#
#SRC: 本机实测（2026-12-01）：没有 cron 在跑（pgrep -x cron 空，/usr/sbin/cron 存在），
#      已装的 `*/30` crontab 条目从未执行；daemon 最后一次运行是 2026-10-30 05:52，
#      没有 stopped 记录，~/.hermes/.github-road-daemon.lock 里留着已死的 pid 14063，
#      日志空窗 32 天 → 「有 lock 文件」不等于「有 daemon 在跑」，必须核 pid + 命令行。
#      同一条事实的另一面：install.sh 写的 crontab 条目在这类机器上**不会执行**，
#      真正在跑的只有这里拉起来的 daemon，所以报告里必须说清「生效的是哪条、节奏多少」。
#SRC: pid 会被复用，所以 kill -0 之外还要读 /proc/<pid>/cmdline 确认它真是本 daemon。
#
# 两档节奏（设计在 github-road-daemon.sh，这里只**报告**它）：每个 tick 一次便宜复核
# （实测一轮 97s，28 个候选），每 full_every 个 tick 才一次完整择优（实测 222/253/268/353s，
# 97 个候选）。真实成本比「几秒钟」大两个数量级，别以为调度器卡住了。
#
# 环境变量（每一项的默认值、单位和出处都写在下面的 CONFIG 块里，这里只列名字）：
#   GITHUB_ROAD_LOG              日志路径（daemon 的 stdout/stderr 也接到这里）
#   GITHUB_ROAD_DAEMON_LOCK      daemon 的 lock 路径（与 github-road-daemon.sh / status.sh
#                                / uninstall.sh 同一个变量，必须一致，否则核不到 pid）
#   GITHUB_ROAD_INTERVAL         **只有调用方设了它**才原样传给 daemon；本脚本不给默认值
#                                （默认值唯一的主人是 github-road-daemon.sh 的 CONFIG）
#   GITHUB_ROAD_START_POLL_TRIES 启动后确认「daemon 拿到锁并写下 pid」的重试次数（默认 20 次）
#   GITHUB_ROAD_START_POLL_STEP  每次重试之间等多久，s（默认 0.1 s）
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"   # 本脚本只被当作命令执行，不会被 source，$0 可靠

# ============================================================================
# CONFIG —— 本脚本所有可调参数都在这一块：单位（s = 秒，n = 次数）、#SRC: 出处，
# 以及可覆盖它的环境变量名。
# ============================================================================
DAEMON="$HERE/github-road-daemon.sh"    # DERIVED: 与被启动的脚本同目录
LOG="${GITHUB_ROAD_LOG:-$HOME/.hermes/github-road.log}"
LOCK="${GITHUB_ROAD_DAEMON_LOCK:-$HOME/.hermes/.github-road-daemon.lock}"
# 这里**没有**任何周期常量，也不兜底显示一个周期。原因不是洁癖，是这台机器上的真实故障：
# 本文件曾经自己写了一份 GITHUB_ROAD_INTERVAL 默认值 900，而 github-road-daemon.sh 已经
# 把默认值改成 300（两档节奏）；ensure-running.sh 把 900 传下去，daemon 就照 900 写进 lock，
# 结果「设计好的两档节奏」在 900s 的 tick 上跑，没有任何地方报错。同一个数值定义两次
# 一定会漂开（/root/uspex-re/ANTI_OVERFIT_RULES.md R1「溯源标签」/「一个决定一个来源」）。
# 所以：默认值只有 github-road-daemon.sh 的 CONFIG 一份；本脚本读它写进 lock 的第 2/4 字段。
#SRC: 写 pid 发生在任何网络探测之前（一轮完整择优实测 222-353s、便宜复核实测 97s，但那都在
#      select 里，与「起没起来」无关），所以 20×0.1s = 2s 足够判定「起没起来」；再长只是让
#      调用方（shell hook / cron / install.sh）白等。总预算 = TRIES × STEP。
START_POLL_TRIES="${GITHUB_ROAD_START_POLL_TRIES:-20}"    # n 次
START_POLL_STEP="${GITHUB_ROAD_START_POLL_STEP:-0.1}"     # s / 次

CHECK_ONLY=0
for a in "$@"; do
    case "$a" in
        --check) CHECK_ONLY=1 ;;
        -h|--help)
            cat <<'EOF'
usage: ensure-running.sh [--check]
  --check  只报告是否在跑，不启动、不写文件

周期从哪来：本脚本**不定义**任何周期默认值。GITHUB_ROAD_INTERVAL 只有在调用方已经设了它
  的时候才原样传给 daemon，否则什么都不设（daemon 用它自己那份唯一的默认值）。报告里的
  interval / full_every / full_period_s 一律取 daemon 写进 lock 的权威值（第 2/4 字段）。
两档节奏（设计在 github-road-daemon.sh）：每个 tick 一次便宜复核（本机实测一轮 ~97s），
  每 full_every 个 tick 才一次完整择优（实测 222-353s，即 4-6 分钟）。调度器不是"秒级"的。
没有 cron 守护进程的机器（本机实测：/usr/sbin/cron 存在但 pgrep -x cron 为空）上，
  install.sh 写的 crontab 条目根本不会执行 —— 真正生效的自愈就是这里拉起的这个 daemon。
EOF
            exit 0 ;;
    esac
done

# lock 第一行是 daemon 自己写的 "<pid> <interval> <script> <full_every>"（见
# github-road-daemon.sh）。本脚本报告节奏时只读这些字段，绝不自己补一个数。
lock_field() { awk 'NR==1{print $'"$1"'; exit}' "$LOCK" 2>/dev/null || true; }

# 把 lock 里的两档节奏拼成机器可读后缀。两个字段都读到才计算完整周期；读不到（旧版本
# 的 daemon 只写 3 个字段）就不输出这两个键 —— 宁可少报，也不报一个猜出来的数。
cadence_suffix() { # $1 = interval 字段, $2 = full_every 字段
    _it="$1"; _fe="$2"
    case "$_it" in ''|*[!0-9]*) return 0 ;; esac
    case "$_fe" in ''|*[!0-9]*) return 0 ;; esac
    # DERIVED: 完整择优周期 = 便宜周期 × 每 N 个 tick 一次（与 daemon 里同一个算式）
    printf ' full_every=%s full_period_s=%s' "$_fe" "$(( _it * _fe ))"
}

alive() { # $1=pid -> 0 表示确实是活着的本 daemon
    p="$1"
    case "$p" in ''|*[!0-9]*) return 1 ;; esac
    kill -0 "$p" 2>/dev/null || return 1
    #SRC: lock 里残留死 pid（本机是 14063）+ pid 会被复用 → 必须核命令行。
    # 判据：argv[0] 是个 shell，且某个 argv 元素的本名就是本脚本 —— 只看「整行里含有
    # 这个文件名」会把 touch/sed 之类的瞬时进程误判成 daemon。
    if [ -r "/proc/$p/cmdline" ]; then
        args="$(tr '\0' '\n' <"/proc/$p/cmdline" 2>/dev/null)"
        first="$(printf '%s\n' "$args" | sed -n '1p')"
        case "${first##*/}" in bash|sh|dash|ksh|zsh) ;; *) return 1 ;; esac
        found=0
        while IFS= read -r a; do
            [ "${a##*/}" = "github-road-daemon.sh" ] && found=1
        done <<EOA
$args
EOA
        [ "$found" = 1 ]
        return
    fi
    ps -o args= -p "$p" 2>/dev/null | grep -q -- 'github-road-daemon'
}

cur="$(lock_field 1)"
if alive "$cur"; then
    # interval 取不到时输出 unknown（而不是本机曾经那份 900）：status.sh 见到非数字会
    # 回它自己的兜底值，这里替它猜一个数正是那个 bug 的来源。
    it="$(lock_field 2)"; [ -n "$it" ] || it='unknown'
    sc="$(lock_field 3)"; [ -n "$sc" ] || sc="$DAEMON"
    printf 'ok running pid=%s interval=%s interval_src=lock script=%s%s\n' \
        "$cur" "$it" "$sc" "$(cadence_suffix "$it" "$(lock_field 4)")"
    exit 0
fi

if [ "$CHECK_ONLY" = 1 ]; then
    printf 'not running (lock=%s pid=%s)\n' "$LOCK" "${cur:-none}"
    exit 3
fi

# 没在跑：清掉 stale lock，再把 daemon 拉起来（脱离终端，cron/hook 里调用也不会挂住）。
# #SRC: 两点必须同时成立：(a) 只能 truncate、不能 rm —— flock 是按 inode 加锁的，rm 之后
#       新进程会 lock 到新 inode，两个 daemon 会同时活着；(b) 只有当 lock 里的 pid 确实不
#       活着时才清 —— 并发的第二次 ensure-running 不能把刚被拉起来的 daemon 的 pid 抹掉
#       （实测两个 ensure-running 并发时会出现这个竞争）。
clear_stale_lock() {
    p="$(lock_field 1)"
    if [ -n "$p" ] && alive "$p"; then return 0; fi
    # 用 printf 而不是 `: >file`：`:` 是 special builtin，重定向失败会让非交互 shell 直接退出。
    printf '' >"$LOCK" 2>/dev/null || return 1
}
mkdir -p "$(dirname "$LOCK")" 2>/dev/null || { printf 'FAIL 无法创建 %s\n' "$LOCK" >&2; exit 1; }
clear_stale_lock || { printf 'FAIL 无法清空 stale lock %s\n' "$LOCK" >&2; exit 1; }
[ -f "$DAEMON" ] || { printf 'FAIL 缺少 %s\n' "$DAEMON" >&2; exit 1; }

# 只有调用方明确设了 GITHUB_ROAD_INTERVAL 才把它传下去；没设就**什么都不设**，让 daemon
# 用它自己那份默认值（默认值只有一份，见 CONFIG 里的说明）。
# interval_src 把它选择的原因也报出去：install.sh / status.sh 要说清「这台机器现在的节奏
# 是谁定的」，而这次的故障正是没人说得清。
if [ -n "${GITHUB_ROAD_INTERVAL:-}" ]; then
    export GITHUB_ROAD_INTERVAL
    interval_src="caller-env"
else
    interval_src="daemon-default"
fi
setsid nohup /bin/bash "$DAEMON" >>"$LOG" 2>&1 </dev/null &

# 等 daemon 拿到 flock 并写下自己的 pid（预算 = START_POLL_TRIES × START_POLL_STEP，
# 出处见 CONFIG）。
i=0
while [ "$i" -lt "$START_POLL_TRIES" ]; do
    if alive "$(lock_field 1)"; then
        p="$(lock_field 1)"
        # 周期一律从 lock 读（daemon 写下的才是真实生效值）：调用方没设 GITHUB_ROAD_INTERVAL
        # 时我们**不知道**也不猜 daemon 会用什么值 —— 这正是旧代码出错的地方。
        it="$(lock_field 2)"; [ -n "$it" ] || it='unknown'
        printf 'started pid=%s interval=%s interval_src=%s%s\n' \
            "$p" "$it" "$interval_src" "$(cadence_suffix "$it" "$(lock_field 4)")"
        exit 0
    fi
    i=$((i + 1))
    sleep "$START_POLL_STEP"
done
printf 'FAIL daemon 启动后没有拿到锁/写入 pid（看日志 %s）\n' "$LOG" >&2
exit 1
