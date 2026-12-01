#!/bin/bash
# github-road-daemon.sh -- 没有 cron 守护进程的机器（容器 / proot / 无 systemd 的盒子）上
# 的常驻自愈 loop：那种机器上 install.sh 装的 crontab 条目「装了也不会执行」。
#
# 启动请用 ensure-running.sh（幂等、只有一个实例）：
#   sh files/ensure-running.sh          # 已在跑就报告，没跑就拉起来
# 停止：  kill -TERM <pid>              # pid 见 lock 文件第一行 / status.sh
#
# 单实例：flock。周期：GITHUB_ROAD_INTERVAL 秒。lock 第一行写
# "<pid> <interval> <脚本路径> <full-every>"（第 4 个字段是新增的；读旧数据的代码继续只用
# 1-3 个字段，第 4 个只是把「完整择优的节奏」暴露给 status.sh 这类工具）。
#
# 两种节奏（这是本脚本的全部设计）：
#   每个 tick 都跑 select-github-ip.sh --revalidate —— 只复核「现在正在用的地址」
#     （pin 文件里的那几个 + 最多 4 个最近验证过的备选），不打 DoH / meta / 新 DNS，
#     所以几秒钟就能跑完；
#   每 GITHUB_ROAD_FULL_EVERY 个 tick 才不带参数跑一次完整择优（默认 6）。
# 为什么要拆开：完整择优实测 253-301s（见下面 #SRC），而封锁在分钟级抖动，用完整择优去
# 追抖动是追不上的；便宜复核可以跑得密，它不需要发现新地址，只需要在「正在用的地址死了」
# 的那一刻马上换掉。便宜复核发现没得用时，selector 会在同一个进程里立刻升级成一次完整择优
# （日志里的 escalate:），所以「便宜」不会变成「把坏 pin 冻住」。
#
# 环境变量（每一项的默认值与出处都写在下面的 CONFIG 块里，这里只列名字）：
#   GITHUB_ROAD_INTERVAL      循环周期，秒；这里是**便宜复核**的周期（默认 300 s）
#   GITHUB_ROAD_FULL_EVERY    每 N 个 tick 做一次完整择优（默认 6 -> 完整择优约 1800 s；
#                             1 = 每个 tick 都完整，即旧行为）
#   GITHUB_ROAD_JITTER_PCT    周期抖动百分比 ±%（默认 10 %）
#   GITHUB_ROAD_SELECT        择优脚本路径（测试/自定义入口，默认同目录 select-github-ip.sh）
#   GITHUB_ROAD_LOG           日志路径（默认 ~/.hermes/github-road.log）
#   GITHUB_ROAD_DAEMON_LOCK   单实例 lock 路径（默认 ~/.hermes/.github-road-daemon.lock；
#                             ensure-running.sh / status.sh / uninstall.sh 读同一个变量）
# 本脚本调用择优脚本时会对它**设置** GITHUB_ROAD_QUIET=1 和 GITHUB_ROAD_LOG，
# 目的是让 select 的 stdout 进日志而不是进 daemon 的 stdout。
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ============================================================================
# CONFIG —— 本脚本所有可调参数都在这一块：单位（s = 秒，% = 百分比，n = 计数）、
# #SRC: 出处，以及可覆盖它的环境变量名。标 DERIVED 的值由上面的常数算出来，
# 故意不再单独开一个开关（同一个决定两个开关 = 它们迟早会漂开）。
# ============================================================================
# GITHUB_ROAD_SELECT 是测试/自定义入口：生命周期测试用一个确定性的假 selector，
# 真实环境不设它就用同目录的 select-github-ip.sh。
SELECT="${GITHUB_ROAD_SELECT:-$HERE/select-github-ip.sh}"
SELF="$HERE/github-road-daemon.sh"        # DERIVED: 本脚本自己的路径（re-exec 与写 lock 都用它）
LOG="${GITHUB_ROAD_LOG:-$HOME/.hermes/github-road.log}"
LOCK="${GITHUB_ROAD_DAEMON_LOCK:-$HOME/.hermes/.github-road-daemon.lock}"
#SRC: 周期从 900s 降到 300s，但**只针对便宜复核这一档**（--revalidate）。三条实测数据
#      决定这个数字（本机 2026-12-01 的日志）：
#      (1) 封锁的抖动周期是分钟级：16:17 把 github.com 定成 140.82.114.4/112.3/112.4
#          且全部 "best 5/5"，到 ~16:25 这三个在 git 端点探测上全部失败
#          （curl: (28) Connection timed out）—— 从「最好」到「全死」约 8 分钟；
#      (2) 16:27 时 TCP 层又是通的（"Connected to github.com (140.82.114.4) port 443"），
#          然后 90s 一个字节都没有 —— 也就是说客户端在一个已经坏掉的 pin 上每次尝试会
#          白等 90s。pin 越旧，客户端白等的次数越多，所以「发现它坏了」的延迟必须比
#          8 分钟小一个档次，而不是和它同量级；
#      (3) 完整一轮实测 253s（16:21:51: run wall 253s, candidates probed: 97）和 301s
#          （16:17:37），所以 300s 的周期不可能用完整择优来跑（见 FULL_EVERY）。
#      900s（旧默认）落在 8 分钟周期的同一量级上，正好追不上；300s 能在一个抖动周期里
#      至少复核两次。再小就没意义了：一次复核的候选最多 PIN_COUNT+REVALIDATE_EXTRA=7 个/
#      主机，而一个死地址就要付 5 次探测 × CONNECT_TIMEOUT=3s，再密的复核只是在同一批
#      已经失败的地址上重复花钱。
INTERVAL="${GITHUB_ROAD_INTERVAL:-300}"       # 便宜复核的周期，s
#SRC: 完整择优 = 每 6 个 tick 一次，即约 1800s（6×300s），也就是本次改动之前的默认周期。
#      完整一轮的实测成本是 253-301s（见上面 (3)），如果把完整择优放进每个 tick，占空比
#      就是 253/553 ≈ 46% 的时间在打 97 个候选 —— 探测本身会变成这条链路拥塞的一部分，
#      而排序要测的正是这条链路。放在每 6 tick 一次，占空比降到 ~14%，同时「发现新地址」
#      的频率保持原样：而发现从来不是这次的故障点（16:17 那批 pin 就是刚发现的新地址，
#      8 分钟后照样坏）—— 需要加密的是「正在用的地址还活着吗」，那正是 --revalidate。
#      1 = 每个 tick 都做完整择优（= 旧行为，关掉两档节奏）；0 或负数按 1 处理。
FULL_EVERY="${GITHUB_ROAD_FULL_EVERY:-6}"     # n 个 tick 一次完整择优
#SRC: ±10% 抖动：多台机器/多个会话同时唤醒会互相放大拥塞。300s 的 ±10% = ±30s，
#      和一轮完整择优（253-301s）相比仍然小得多，不会把两次探测挤到一起。
JITTER_PCT="${GITHUB_ROAD_JITTER_PCT:-10}"    # 周期抖动，±%（0 = 关闭抖动）
# 固定值（不是可调参数）：JITTER_PCT 是百分数，所以换算成秒要除以 100。
JITTER_SCALE=100                              #SRC: dimless: 百分数的分母，1% = 1/100
case "$INTERVAL" in ''|*[!0-9]*) echo "[daemon] ERROR: GITHUB_ROAD_INTERVAL 必须是整数秒: $INTERVAL" >&2; exit 1 ;; esac
case "$FULL_EVERY" in ''|*[!0-9]*) echo "[daemon] ERROR: GITHUB_ROAD_FULL_EVERY 必须是整数个数: $FULL_EVERY" >&2; exit 1 ;; esac
# 完整择优周期：只是把两个参数算成一个数写进日志/lock，方便 status.sh 说明「下一次完整
# 择优应该在什么时候」；不是第三个开关。DERIVED，不是实测值。
FULL_EVERY_EFF="$FULL_EVERY"
[ "$FULL_EVERY_EFF" -lt 1 ] && FULL_EVERY_EFF=1
FULL_PERIOD=$(( INTERVAL * FULL_EVERY_EFF ))  # s：名义完整择优周期（真实值还要加上一轮耗时）

command -v flock >/dev/null 2>&1 || { echo "[daemon] ERROR: flock not found" >&2; exit 1; }
[ -f "$SELECT" ] || { echo "[daemon] ERROR: $SELECT not found" >&2; exit 1; }
mkdir -p "$(dirname "$LOCK")"

logline() { printf '%s [daemon] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >>"$LOG" 2>/dev/null; }

# 打开 lock 但**不截断**（>>）：别的实例可能正持有锁并写着它的 pid，用 9>"$LOCK" 会先
# 把别人的 pid 抹掉，ensure-running.sh 就会误判「没有 daemon」。截断只在拿到锁之后做。
exec 9>>"$LOCK"
lock_held=0
if ! flock -n 9; then
    echo "[daemon] 另一个实例持有锁（pid=$(awk 'NR==1{print $1}' "$LOCK" 2>/dev/null)）- 退出" >&2
    exit 1   # 非 0：调用方（ensure-running.sh）要能区分「我没起来」和「已有实例」
fi
lock_held=1
# 拿到锁了：把 lock 内容重置成自己的信息（truncate 走另一个 fd，不影响 fd 9 的锁与偏移）。
# 字段顺序保持 "<pid> <interval> <脚本路径>" 不变（ensure-running.sh / status.sh /
# install.sh 读的就是 1/2/3），只在后面**追加** full-every，不改变已有字段的位置。
printf '' >"$LOCK" 2>/dev/null
printf '%s %s %s %s\n' "$$" "$INTERVAL" "$SELF" "$FULL_EVERY_EFF" >&9

cleanup() {
    # 只清自己写的那条：并发场景下新实例可能已经覆盖了 lock 内容。
    if [ "$lock_held" = 1 ]; then
        cur="$(awk 'NR==1{print $1}' "$LOCK" 2>/dev/null)"
        [ "${cur:-}" = "$$" ] && printf '' >"$LOCK" 2>/dev/null
    fi
}
on_stop() { logline "stopped (pid $$, signal $1)"; cleanup; exit 0; }
trap 'on_stop TERM' TERM
trap 'on_stop INT' INT
trap 'on_stop EXIT' EXIT

# 自我重启：本机没有 systemd/服务管理器，改完脚本没有 restart 语义；不 re-exec 的话
# 跑的还是旧代码（这个 daemon 之前一直跑的是旧逻辑，也没有任何停止记录）。
# 新实例启动时会重开 fd 9，中间有一瞬间释放 flock；如果那一刻有别的实例抢到锁，本实例
# 就退出（非 0），仍只有一个实例在跑。
mtime_of() { stat -c %Y "$1" 2>/dev/null || date -r "$1" +%s 2>/dev/null || true; }
self_mtime="$(mtime_of "$SELF")"

logline "started (pid $$, interval ${INTERVAL}s, jitter ±${JITTER_PCT}%, full-every ${FULL_EVERY_EFF} ticks, full-round-cadence ${FULL_PERIOD}s(nominal), select=$SELECT)"
tick=0
while :; do
    tick=$((tick + 1))
    # 两档节奏：只有每 FULL_EVERY 个 tick 的那一次不带 --revalidate（= 完整择优）。
    # 第 1 个 tick 是便宜复核：没有 pin 时它探不到任何候选，selector 会立刻自己升级成
    # 完整择优（escalate:），所以冷启动的行为没有变，只是这条路径变成可证明的了。
    if [ "$FULL_EVERY_EFF" -le 1 ] || [ $(( tick % FULL_EVERY_EFF )) = 0 ]; then
        kind=full; flag=""
    else
        kind=revalidate; flag="--revalidate"
    fi

    # heartbeat：每轮一行，status.sh 用它判断「调度器活着吗、上次干活是什么时候」。
    logline "alive pid=$$ t=$(date +%s) tick=$tick kind=$kind"

    cur_mtime="$(mtime_of "$SELF")"
    if [ -n "$cur_mtime" ] && [ -n "$self_mtime" ] && [ "$cur_mtime" != "$self_mtime" ]; then
        logline "re-exec (脚本已改动 mtime $self_mtime -> $cur_mtime)，新代码生效"
        trap - TERM INT EXIT
        exec /bin/bash "$SELF"
    fi

    # 抖动后的实际睡眠时长，也算给 heartbeat 用（下一轮能看到「下次该在什么时候」）。
    # 偏移量 = 周期 * JITTER_PCT / JITTER_SCALE；取值区间 [-off, +off]，
    # 所以 (RANDOM % span) - off，span = 2*off+1 是该区间里的整数个数（DERIVED，dimensionless）。
    off=$(( INTERVAL * JITTER_PCT / JITTER_SCALE ))
    if [ "$off" -gt 0 ]; then
        span=$(( 2 * off + 1 ))
        nap=$(( INTERVAL + (RANDOM % span) - off ))
    else
        nap=$INTERVAL
    fi

    # 把 select 和 sleep 都放后台，TERM trap 才能立刻生效（前台子进程会推迟 trap）。
    # 9>&- : 子进程不能继承 lock fd，否则这个 daemon 退出后锁还被孙进程（select）握着。
    # $flag 不加引号是故意的：空字符串经过词分割就是「没有这个参数」，
    # 也就是「不带 --revalidate = 完整择优」，不需要两个分支各写一遍命令行。
    t0="$(date +%s)"
    GITHUB_ROAD_QUIET=1 GITHUB_ROAD_LOG="$LOG" bash "$SELECT" $flag >>"$LOG" 2>&1 9>&- &
    child=$!
    wait "$child" 2>/dev/null
    rc=$?
    child=""
    # 长的一轮不会和下一个 tick 重叠：这里是 wait 之后才 sleep，一个时刻只会有一个
    # selector 进程由本 daemon 启动。如果**别的**入口（cron / fix-now / ghr）正持有
    # selector 自己的 .github-road-select.lock，selector 会打
    # "lock-busy skip: another selection is already running" 并**按设计返回 0** ——
    # 所以 rc=0 + 日志里那条 lock-busy 就是「跳过」，不是错误，不要在这里当错误处理。
    # rc=1 也不是 daemon 的错误：那是 selector 的健康出口（REQUIRED_HOSTS 里某个主机
    # 这一轮没有可用 pin），本脚本不改变它的含义，只把它记下来。
    # 第二条 heartbeat（done）：status.sh 判断「循环卡住没有」用的是「距上次 alive 多久」，
    # 而 alive -> 下一轮 alive 之间夹的是「上一轮工作的耗时 + 睡眠」。一轮完整择优实测
    # 253-301s，加上 300s 的睡眠就会超过 status.sh 的 2×interval(=600s) 阈值，把正常的
    # 完整择优报成卡死。做完活再打一条心跳，这个判据就重新成立（它读的仍是
    # "[daemon] alive"，取最后一条，不需要改 status.sh）。
    logline "alive pid=$$ t=$(date +%s) tick=$tick done kind=$kind rc=$rc wall=$(( $(date +%s) - t0 ))s"

    sleep "$nap" 9>&- &
    child=$!
    wait "$child" 2>/dev/null
    child=""
done
