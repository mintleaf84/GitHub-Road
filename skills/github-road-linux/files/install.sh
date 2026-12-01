#!/bin/bash
# install.sh -- 安装 GitHub-Road 的 Linux 移植版（不需要 root）。
#
#   1. 编译 libpin.so（getaddrinfo shim）
#   2. 跑一次 select-github-ip.sh 生成 pin 文件（这一步最慢：完整一轮实测 222-353s，
#      见 --help；`--no-select` 可以跳过它，把选 IP 完全交给下一步的 daemon/cron）
#   3. 在 ~/.bashrc **和** ~/.profile 写一段幂等的激活 hook（按「路径」判重：
#      已有别的路径的 hook 就改写成本机这份，而不是回一句「already present」）
#   4. 装 ~/.local/bin/ghr：不依赖 shell hook 也能用 pin 跑命令
#   5. 装 crontab 自愈，按**两档节奏**写两条（便宜复核一条、完整择优一条，且两者永远
#      不落在同一分钟）；改之前先备份，读不到现有 crontab 就不动它
#   6. 没有 cron 守护进程在跑时，改走 ensure-running.sh 拉起常驻 daemon，并明确说清
#      「这台机器上真正生效的是哪一条、节奏是多少」
#   7. install.sh --check：只体检不改动，回答「装完到底有没有在生效」
#
# 本机实测（2026-12-01）——下面每条 #SRC 都指向这些事实：
#  * 没有 cron 在跑：`pgrep -x cron` 为空，但 /usr/sbin/cron 存在；已装的 `*/30`
#    条目从未执行过 → 自愈不能依赖 cron 是否存在，crontab 只是「装了等着」的那一份。
#  * daemon 最后一次运行是 2026-10-30 05:52，日志里没有 stopped 记录，lock 里留着
#    已死的 pid 14063；日志空窗 32 天、一次重选都没有 → 08:57 pin 上的 IP 到 10:20 已失效。
#  * 封锁是分钟级抖动（10:20 失败、10:47 正常；16:17「best 5/5」的三个 IP 到 ~16:25 全死），
#    而完整择优一轮要 4-6 分钟 → 追不上，所以节奏拆成两档（见 files/github-road-daemon.sh）：
#    便宜复核（--revalidate）一轮实测 97s（28 个候选），完整择优一轮实测
#    222s / 253s / 268s / 353s（97 个候选）。这两组数字就是下面 crontab 两条日程的成本依据。
#  * ~/.bashrc:5 是 Debian 的 `[ -z "$PS1" ] && return`，而 hook 装在 ~/.bashrc:110-118
#    → cron / CI / agent / 任何 `bash -c` 都不会加载 shim；且现存 hook 指向的是仓库里的
#    副本（/root/github-road-linux/skills/…）而不是安装目录（/root/.claude/skills/…）。
#  * 不需要 shim 的第二条通道已验证可用：`git -c http.curloptResolve="github.com:443:ip1,ip2"
#    fetch` 在默认解析器失败时 1s 内完成（git>=2.37，本机 2.43）。择优脚本会把条目记到
#    ~/.hermes/github-road-git-resolve.list，uninstall.sh 从那份列表撤销。
#
# 可重复执行。环境变量（每一项的默认值、单位和出处都写在下面的 CONFIG 块里）：
#   GITHUB_ROAD_PIN                 pin 文件路径（crontab 条目和 shell hook 都会写它）
#   GITHUB_ROAD_LOG                 日志路径（同上）
#   GITHUB_ROAD_SELECT              择优脚本路径（测试/自定义入口）
#   GITHUB_ROAD_CANDIDATES_FILE     已学习 IP 池路径（只用于 --check 后的统计报告，
#                                   与 select-github-ip.sh 同名同默认值）
#   GITHUB_ROAD_INTERVAL            便宜复核的周期，s。**本脚本不定义它的默认值**：默认值
#                                   只有 github-road-daemon.sh 一份（见 CONFIG 里的解析顺序）。
#                                   crontab 的两条日程按解析出来的值折算。
#   GITHUB_ROAD_FULL_EVERY          每 N 个便宜复核做一次完整择优。同上，默认值只在
#                                   github-road-daemon.sh 里；crontab 的「完整择优」那条
#                                   = 便宜日程 × 这个倍数。
#   GITHUB_ROAD_DAEMON_LOCK         daemon 的 lock 路径（与 daemon / ensure-running /
#                                   status / uninstall 同一个变量）
#   GITHUB_ROAD_GHR_DIR             安装 ghr 的目录（默认 ~/.local/bin；uninstall.sh 读同一个
#                                   变量来撤销，两边必须一致）
#   GITHUB_ROAD_CHECK_STALE_FACTOR  --check 判 pin 过旧的倍数：N×便宜复核周期（默认 2）
#   GITHUB_ROAD_CRON_MINUTE_SECONDS cron 的最小粒度，s（默认 60；周期不是它的整数倍时向上
#                                   取整，比它短就只能每分钟）
# 另外：本脚本会把这些写进生成的 shell hook / crontab 条目里（是**给它们设置**，不是它
# 自己读）：GITHUB_ROAD_HOME、GITHUB_ROAD_PIN、GITHUB_ROAD_LOG、GITHUB_ROAD_QUIET。
# 命令行 --no-select 跳过初始择优（这是模式开关，不是环境变量）。
set -eu

usage() {
    cat <<'EOF'
usage: install.sh [--check] [--no-select]
  (无参数)  安装 / 重新安装（可重复执行）
  --no-select
            跳过安装时的「初始择优」，把选 IP 完全交给 daemon/cron（下一个便宜复核周期内
            会补上 pin：没有可用 pin 时 selector 会在同一次运行里升级成完整择优）。
            要现在就有一个可用 pin，之后自己跑一次 fix-now.sh 即可。
  --check   只体检：文件在不在、hook 是否指向本目录、调度器活不活、pin 新不新；
            不改动任何东西。退出码 0=健康, 1=未安装, 2=装过但不健康。

耗时（别以为卡住了）——本机 2026-12-01 实测，两种择优的成本差一个数量级：
  * 完整择优（不带参数）= 4-6 分钟一轮：同一台机器同一天的日志里 run wall =
    222s / 253s / 268s / 353s（97 个候选，并发 8，链路退化）。默认安装会先跑一轮这个。
  * 便宜复核（--revalidate）= ~100s 一轮：实测 97s（28 个候选 = pin 里的地址 + 每主机
    最多 4 个已学习备选）。crontab/daemon 的「每个周期」跑的是它，不是上面那个。
  所以两档节奏是：便宜复核每 GITHUB_ROAD_INTERVAL 一次，完整择优每
  GITHUB_ROAD_INTERVAL × GITHUB_ROAD_FULL_EVERY 一次。这两个默认值只写在
  files/github-road-daemon.sh 的 CONFIG 里（本脚本连 --help 都不复制它们，只按它算；
  想看当前值：sh files/status.sh 会把它读出来）。
等不了那 4-6 分钟就加 --no-select：其余步骤（编译 shim、写 hook、装 ghr、装 crontab、
拉起 daemon）都是秒级，选 IP 交给自愈的下一个周期。
EOF
}

MODE=install
# --no-select：不做初始择优。它和 --check 一样是「模式」而不是可调参数，所以在读
# CONFIG 之前就解析完（见 usage() 里为什么必须说清真实耗时）。
SELECT_FIRST=1
for a in "$@"; do
    case "$a" in
        --check) MODE=check ;;
        --no-select) SELECT_FIRST=0 ;;
        -h|--help) usage; exit 0 ;;
        *) printf 'ERROR: 未知参数: %s\n' "$a" >&2; usage; exit 2 ;;
    esac
done

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ============================================================================
# CONFIG —— 本脚本所有可调参数都在这一块：单位（s = 秒，n = 倍数，mode = 文件权限）、
# #SRC: 出处，以及可覆盖它的环境变量名。参数解析在上面（--check 要在读配置之前就能报错）。
# ============================================================================
PIN_FILE="${GITHUB_ROAD_PIN:-$HOME/.hermes/github-pin}"
LOG_FILE="${GITHUB_ROAD_LOG:-$HOME/.hermes/github-road.log}"
# 只为「已学习池有多少个候选 IP」这条报告而读；名字和默认值与 select-github-ip.sh 一致。
CAND_FILE="${GITHUB_ROAD_CANDIDATES_FILE:-$HOME/.hermes/github-candidates}"
SELECT="${GITHUB_ROAD_SELECT:-$HERE/select-github-ip.sh}"   # 覆盖仅用于测试/自定义
SO="$HERE/libpin.so"          # DERIVED: 与本脚本同目录
SRC="$HERE/libpin.c"          # DERIVED: 同上
DAEMON="$HERE/github-road-daemon.sh"      # DERIVED
ENSURE="$HERE/ensure-running.sh"          # DERIVED
STATUS="$HERE/status.sh"                  # DERIVED
GHR_SRC="$HERE/ghr"                       # DERIVED
GHR_DIR="${GITHUB_ROAD_GHR_DIR:-$HOME/.local/bin}"  #SRC: 用户自己的 PATH 里唯一「任何 shell 都能看到」的标准位置，不需要 root；uninstall.sh 读同一个变量来撤销
GHR_MODE=755                              # mode: 可执行脚本（owner rwx + 其他人 rx）
GHR_DEST="$GHR_DIR/ghr"                   # DERIVED
BASHRC="$HOME/.bashrc"                    #SRC: Debian 的交互 shell 入口；它的 hook 在第 110-118 行而第 5 行是交互守卫 → 见文件头
PROFILE="$HOME/.profile"                  #SRC: login shell（含很多 CI/容器入口）走的那条路
MARK="github-road-linux"                  # hook / crontab 块的标记：与 uninstall.sh 必须是同一个字符串，所以不开放成环境变量（两边各改一次 = 撤不掉）
LOCK="${GITHUB_ROAD_DAEMON_LOCK:-$HOME/.hermes/.github-road-daemon.lock}"
# --- 两档节奏（便宜复核周期 / 每几次做一次完整择优）：本脚本**一份默认值都不写** -------
# 这不是风格问题，是这台机器上真实发生过的故障：ensure-running.sh、这里、status.sh 各自
# 写了一份「默认 900」，而 github-road-daemon.sh 已经把默认值改成 300（便宜复核）；通过
# ensure-running.sh 重启 daemon 后 lock 里写着 900 —— 两档节奏在 900s 的 tick 上跑，
# 设计等于没生效，而且没有任何地方报错。同一个数值定义两次一定会漂开
# （/root/uspex-re/ANTI_OVERFIT_RULES.md R1：数值常量必须可溯源；同一个决定只允许一个来源）。
# 所以 INTERVAL / FULL_EVERY 的默认值只有 github-road-daemon.sh 的 CONFIG 一份，这里按
# 下面 resolve_cadence() 的顺序去**读**，不自己发明。
#SRC: 2× = 允许漏一轮（便宜复核一轮实测 97s，机器忙/网络差时会拖慢），但不允许漏两轮。
CHECK_STALE_FACTOR="${GITHUB_ROAD_CHECK_STALE_FACTOR:-2}"   # n ×便宜复核周期
#SRC: cron 的粒度是 1 分钟（crontab 的分钟字段就是 0-59 这个集合），所以 300s 的周期在
#      crontab 里是 */5；周期不是它的整数倍时**向上**取整（宁可慢一轮，也不要在同一个
#      cron 单位里跑两次 97s 的探测），比它还短时只能每分钟。
CRON_MINUTE_SECONDS="${GITHUB_ROAD_CRON_MINUTE_SECONDS:-60}"   # s / cron 的最小时间单位
#SRC: dimless: 一小时 = 3600s，换算成 cron 最小单位的个数 = 3600/CRON_MINUTE_SECONDS
#      （默认 60s 粒度 -> 60，正是分钟字段能取的值的个数）。下面的「周期能不能被 crontab
#      精确表达」全部以它为模，所以没有任何写死的 60。
CRON_HOUR_UNITS=$(( 3600 / CRON_MINUTE_SECONDS ))    # n 个 cron 单位 = 一小时
# 解析结果（由 resolve_cadence 填；空 = 没解析出来）。*_SRC 记录它是从哪来的，
# 报告里要说清「这台机器现在的节奏是谁定的」——这次的故障正是没人说得清。
INTERVAL="";          INTERVAL_SRC="";   FULL_EVERY="";      FULL_EVERY_SRC=""
# 由 INTERVAL/FULL_EVERY 折算出的 crontab 日程与**取整后的真实周期**（DERIVED，见
# write_cron_schedule()；不是可调参数，也不是实测值）。
CHEAP_SCHED="";       CHEAP_STEP="";       CHEAP_EFFECTIVE=""
FULL_SCHED="";        FULL_EFFECTIVE=""
CRON_CHEAP_MISSING=1  # 1 = 「便宜复核」那条也写不出（读不到周期 / 周期超出 crontab 可表达范围）
CRON_FULL_MISSING=""  # 非空 = 没有「完整择优」那条，值 = 原因（报告里要用）
CADENCE_OK=0          # 1 = 两个数都解析出来了（0 = 一条 crontab 也不写，并说明原因）

log() { printf '[install] %s\n' "$*"; }
note() { printf '[install] %s\n' "$*" >&2; }

# ---------------------------------------------------------------- 共用小工具
marker_in() { grep -q ">>> ${MARK} >>>" "$1" 2>/dev/null; }

# hook 块是否指向「这一份」文件（判重按路径，不按 marker）。
block_points_here() {
    [ -f "$1" ] || return 1
    sed -n "/# >>> ${MARK} >>>/,/# <<< ${MARK} <<</p" "$1" 2>/dev/null |
        grep -qF "GITHUB_ROAD_HOME=\"$HERE\""
}

target_of() { # 解析 symlink：sed -i/`> file` 会替换软链接本身，要改它指向的文件
    if [ -L "$1" ]; then
        t="$(readlink -f "$1" 2>/dev/null || true)"
        [ -n "$t" ] || { note "无法解析软链接: $1"; return 1; }
        printf '%s' "$t"
    else
        printf '%s' "$1"
    fi
}

# 把 shell hook 写进 $1（~/.bashrc 或 ~/.profile）。成功一律返回 0（改动了哪个文件
# 已经在里面打印），只有真出错返回 1。
install_hook() {
    hf="$1"
    tgt="$(target_of "$hf")" || return 1
    if marker_in "$hf"; then
        if block_points_here "$hf"; then
            log "$hf: hook 已存在且指向 $HERE - 未改动"
            return 0
        fi
        # 关键修复：已有 hook 指向别的路径（本机就是这种：它指向仓库副本），
        # 必须改写成本机这份，而不是回一句 "already present"。
        tmp="$(mktemp)"
        sed "/# >>> ${MARK} >>>/,/# <<< ${MARK} <<</d" "$tgt" >"$tmp"
        append_hook "$tmp"
        cat "$tmp" >"$tgt"   # 用 `>` 而不是 `sed -i`：保留原 inode/权限/软链接
        rm -f "$tmp"
        log "$hf: 原 hook 指向别处 -> 已改写为 $HERE"
        return 0
    fi
    append_hook "$tgt"
    log "$hf: 已追加激活 hook -> $HERE"
    return 0
}

append_hook() { # $1 = 要追加到的文件
    # 这段必须在 sh/dash 里也成立（~/.profile 常被 /bin/sh 读）。只在这台机器上文件
    # 真存在时才改环境；同时把 ~/.local/bin 加进 PATH，让 ghr 可用。
    {
        printf '\n# >>> %s >>>\n' "$MARK"
        printf '# 由 install.sh 生成；改路径请重跑 install.sh（见 files/gh-road-env.sh）\n'
        printf 'GITHUB_ROAD_HOME="%s"\n' "$HERE"
        printf 'GITHUB_ROAD_PIN="%s"\n' "$PIN_FILE"
        printf 'case ":${PATH:-}:" in *":%s:"*) ;; *) PATH="%s${PATH:+:$PATH}" ;; esac\n' \
            "$GHR_DIR" "$GHR_DIR"
        printf 'export GITHUB_ROAD_HOME GITHUB_ROAD_PIN PATH\n'
        printf 'if [ -f "$GITHUB_ROAD_HOME/libpin.so" ] && [ -f "$GITHUB_ROAD_PIN" ]; then\n'
        printf '    case ":${LD_PRELOAD:-}:" in\n'
        printf '        *":$GITHUB_ROAD_HOME/libpin.so:"*) ;;\n'
        printf '        *) LD_PRELOAD="$GITHUB_ROAD_HOME/libpin.so${LD_PRELOAD:+:$LD_PRELOAD}" ;;\n'
        printf '    esac\n'
        printf '    export LD_PRELOAD\n'
        printf 'fi\n'
        printf '# <<< %s <<<\n' "$MARK"
    } >>"$1"
}

cron_is_running() {
    if ps -e 2>/dev/null | grep -qiE '[c]rond?$'; then return 0; fi
    if command -v systemctl >/dev/null 2>&1 &&
       { systemctl is-active --quiet cron 2>/dev/null ||
         systemctl is-active --quiet crond 2>/dev/null; }; then return 0; fi
    return 1
}

# daemon 的 CONFIG 里那份默认值才是权威（默认值只有一份）。按**环境变量名**匹配，不按
# shell 变量名：环境变量名是对外契约（daemon 的文件头和这里的文档写的都是它），shell 变量
# 名只是它的实现细节。读不到返回非 0 —— 调用方必须报告「读不到」，而不是补一个数字。
daemon_declared_default() { # $1 = GITHUB_ROAD_* 环境变量名
    [ -f "$DAEMON" ] || return 1
    v="$(sed -n "s/^[A-Z_]*=\"\\\${$1:-\([0-9]\{1,\}\)}\".*/\1/p" "$DAEMON" 2>/dev/null |
         head -n 1)"
    case "${v:-}" in ''|*[!0-9]*) return 1 ;; esac
    printf '%s' "$v"
}

# 解析「这台机器应该用哪一档节奏」。优先级见 CONFIG 里的注释；结果写进全局
# INTERVAL / FULL_EVERY 和它们的 *_SRC；两者都拿到才返回 0。
resolve_cadence() {
    RUNNING_DESC=""
    case "${GITHUB_ROAD_INTERVAL:-}" in
        ''|*[!0-9]*) : ;;
        *) INTERVAL="$GITHUB_ROAD_INTERVAL"; INTERVAL_SRC="env" ;;
    esac
    case "${GITHUB_ROAD_FULL_EVERY:-}" in
        ''|*[!0-9]*) : ;;
        *) FULL_EVERY="$GITHUB_ROAD_FULL_EVERY"; FULL_EVERY_SRC="env" ;;
    esac
    # 已经有在跑的 daemon 吗？只信 ensure-running.sh 的判定（它会核 /proc/<pid>/cmdline，
    # 光看 lock 文件会把死 pid 当成「在跑」——本机就留着那样的 pid）。
    if [ -z "$INTERVAL" ] || [ -z "$FULL_EVERY" ]; then
        ens="$(sh "$ENSURE" --check 2>/dev/null || true)"
        case "$ens" in
            *"ok running pid="*)
                if [ -z "$INTERVAL" ]; then
                    iv="$(printf '%s\n' "$ens" | tr ' ' '\n' |
                         sed -n 's/^interval=\([0-9][0-9]*\)$/\1/p' | head -n 1)"
                    [ -n "$iv" ] && { INTERVAL="$iv"; INTERVAL_SRC="running-daemon"; }
                fi
                if [ -z "$FULL_EVERY" ]; then
                    fe="$(printf '%s\n' "$ens" | tr ' ' '\n' |
                         sed -n 's/^full_every=\([0-9][0-9]*\)$/\1/p' | head -n 1)"
                    [ -n "$fe" ] && { FULL_EVERY="$fe"; FULL_EVERY_SRC="running-daemon"; }
                fi
                ;;
        esac
    fi
    if [ -z "$INTERVAL" ]; then
        INTERVAL="$(daemon_declared_default GITHUB_ROAD_INTERVAL)" && INTERVAL_SRC="daemon-default"
    fi
    if [ -z "$FULL_EVERY" ]; then
        FULL_EVERY="$(daemon_declared_default GITHUB_ROAD_FULL_EVERY)" && FULL_EVERY_SRC="daemon-default"
    fi
    case "${INTERVAL:-}" in ''|*[!0-9]*) return 1 ;; esac
    case "${FULL_EVERY:-}" in ''|*[!0-9]*) return 1 ;; esac
    return 0
}

# 把一个周期（单位 = CRON_MINUTE_SECONDS）翻译成一个**合法**的 crontab 日程，并算出它在
# cron 里真实生效的周期（SCH_EFFECTIVE，同样的单位数）。$2 = 相位（0 = 不需要与另一条错开）。
# 返回非 0 = crontab 表达不了这个周期（调用方必须说出来，而不是换个数字继续）。
#   相位 0 且 周期 < 一小时 -> 分钟字段 */P。P 不整除一小时时，cron 的 */P 在每个整点重新
#                             开始，最后一段间隔会变短 —— 那是 */P 的语义，这里不改它。
#   相位 != 0 且 周期能整除一小时 -> 分钟字段列出 offset, offset+P, …（相位是精确的）
#   其它（周期 >= 一小时，或不足一小时但不能均匀切分一小时）-> 每小时最多一条：分钟字段一个
#                             固定相位 + 小时字段 */ceil(周期/一小时)。24 不被步长整除时
#                             跨午夜那一次会短一点，所以这是近似，必须打印 SCH_EFFECTIVE。
cron_sched_for() {
    local p="$1" phase="$2" hour_step hs mins i
    #SRC: dimless: 周期至少 1 个 cron 单位（0 与 1 在 crontab 里是同一件事：每个单位都跑）
    if [ "$p" -lt 1 ]; then p=1; fi
    if [ "$phase" -eq 0 ] && [ "$p" -lt "$CRON_HOUR_UNITS" ]; then
        # 分钟字段的步长也受字段范围限制（0-59），所以 p < CRON_HOUR_UNITS 才用 */p。
        if [ "$p" -eq 1 ]; then SCH='* * * * *'; else SCH="*/$p * * * *"; fi
        SCH_EFFECTIVE="$p"
        return 0
    fi
    if [ "$p" -lt "$CRON_HOUR_UNITS" ] && [ $(( CRON_HOUR_UNITS % p )) -eq 0 ]; then
        # DERIVED: 相位对周期取模 -> 把这一小时里的**所有**相位都列出来（offset, offset+P, …）
        i=$(( phase % p ))
        mins=""
        while [ "$i" -lt "$CRON_HOUR_UNITS" ]; do
            mins="$mins${mins:+,}$i"
            i=$(( i + p ))
        done
        SCH="$mins * * * *"
        SCH_EFFECTIVE="$p"
        return 0
    fi
    #SRC: law: 一小时最多一条 => 小时步长 = ceil(周期 / 一小时) = (p+一小时-1)/一小时
    hour_step=$(( (p + CRON_HOUR_UNITS - 1) / CRON_HOUR_UNITS ))
    #SRC: dimless: 小时字段的取值是 0-23，步长最大只能是 23；再长的周期 crontab 表达不了
    #      （vixie cron 按字段范围把越界的步长判为语法错误），调用方必须报告而不是凑一个。
    if [ "$hour_step" -ge 24 ]; then return 1; fi
    if [ "$hour_step" -eq 1 ]; then hs='*'; else hs="*/$hour_step"; fi
    SCH="$(( phase % CRON_HOUR_UNITS )) $hs * * *"
    # DERIVED: 取整后的真实周期 = 小时步长 × 一小时（这就是打印出来的那个近似值）
    SCH_EFFECTIVE=$(( hour_step * CRON_HOUR_UNITS ))
    return 0
}

# 把两档节奏写成 crontab 的两条日程字段（全部由 INTERVAL/FULL_EVERY/cron 粒度算出来，
# 本脚本里没有任何 crontab 常量）。
#
# 为什么是两条：daemon 的设计就是「每个 tick 便宜复核、每 FULL_EVERY 个 tick 完整择优」。
# 两档的成本差一个数量级（本机 2026-12-01 日志，与 github-road-daemon.sh 的 #SRC 同一批）：
#   完整择优 222s / 253s / 268s / 353s（97 个候选）；便宜复核 97s（28 个候选，
#   每主机上限 = pin 里的地址 + REVALIDATE_EXTRA=4 个已学习备选）。
# 所以 crontab 也必须写两条：便宜的那条按 INTERVAL 跑，完整的那条按 INTERVAL×FULL_EVERY 跑。
#
# 为什么完整那条要错开 offset 分钟、不对齐到 0：两条 crontab 落在同一分钟就会同时启动，
# 而 selector 默认「已有择优在跑就跳过」（日志里的 lock-busy skip，按设计返回 0）——被跳掉
# 的一定是那条更贵的完整择优（4-6 分钟才轮到一次），两档节奏于是退化成只有便宜的那条，
# 而且现象上完全看不出来。offset = ceil(便宜步长/2) ⇒ 1 <= offset < 便宜步长；便宜行只在
# 步长的整数倍分钟触发（0, C, 2C…），步长 >= 一小时时相位固定是 0 —— offset 既不是 0 也不
# 是 C 的整数倍，所以两条永远不共占同一分钟（对任意 C>=2 成立，不是挑出来的 lucky number；
# R2：offset 是 C 的显式函数，不是给某个 C 写死的一张表）。
write_cron_schedule() {
    local phase full_period
    # 便宜行的步长（单位 = CRON_MINUTE_SECONDS）。向上取整：周期不是整数倍时宁可慢，
    # 也不要在一个 cron 单位里跑两次 97s 的探测；比 cron 粒度还短就只能每分钟。
    #SRC: law: ceil(a/b) = (a+b-1)/b，向上取整（见 CRON_MINUTE_SECONDS 的 #SRC）
    CHEAP_STEP=$(( (INTERVAL + CRON_MINUTE_SECONDS - 1) / CRON_MINUTE_SECONDS ))
    if [ "$CHEAP_STEP" -lt 1 ]; then CHEAP_STEP=1; fi
    SCH=""; SCH_EFFECTIVE=""
    if ! cron_sched_for "$CHEAP_STEP" 0; then
        CHEAP_SCHED=""; CHEAP_EFFECTIVE=""
        return 1
    fi
    CHEAP_SCHED="$SCH"
    #SRC: dimless: cron 单位 -> 秒（× CRON_MINUTE_SECONDS）
    CHEAP_EFFECTIVE=$(( SCH_EFFECTIVE * CRON_MINUTE_SECONDS ))

    # 完整择优的周期：与 daemon 里 FULL_PERIOD = INTERVAL*FULL_EVERY 是同一个算式，只是换算
    # 到已经取整的便宜步长上（保持「每 FULL_EVERY 次便宜复核一次完整择优」这个比值）。
    #SRC: law: 每 FULL_EVERY 个便宜 tick 一次完整择优 => 周期 = 便宜步长 × FULL_EVERY
    full_period=$(( CHEAP_STEP * FULL_EVERY ))
    if [ "$CHEAP_STEP" -lt 2 ]; then
        # 便宜行每分钟都跑时，「错开」在 cron 的粒度里不存在：任何完整择优的分钟都必然与
        # 便宜行重合（写两条只会互相 lock-busy skip）。不写，并把原因说清楚。
        FULL_SCHED=""; FULL_EFFECTIVE=""
        return 1
    fi
    #SRC: law: offset = ceil(C/2) = (C+1)/2 ⇒ 1 <= offset < C；便宜行只落在 C 的整数倍分钟
    #      ⇒ 两条不可能同分钟（证明见上面的注释块；R2：offset 是 C 的函数，不是表）
    phase=$(( (CHEAP_STEP + 1) / 2 ))
    SCH=""; SCH_EFFECTIVE=""
    if ! cron_sched_for "$full_period" "$phase"; then
        FULL_SCHED=""; FULL_EFFECTIVE=""
        return 1
    fi
    FULL_SCHED="$SCH"
    FULL_EFFECTIVE=$(( SCH_EFFECTIVE * CRON_MINUTE_SECONDS ))
    return 0
}

pin_age_ok() { # $1 = 便宜复核周期秒 -> 0 表示 pin 不比 CHECK_STALE_FACTOR×周期更旧
    [ -f "$PIN_FILE" ] || return 1
    mt="$(stat -c %Y "$PIN_FILE" 2>/dev/null || date -r "$PIN_FILE" +%s 2>/dev/null || echo 0)"
    now="$(date +%s)"
    # 倍数与出处在 CONFIG；周期由 resolve_cadence 解析（本脚本里没有第二份默认值）。
    [ -n "${1:-}" ] || return 1
    [ $(( now - mt )) -le $(( CHECK_STALE_FACTOR * $1 )) ]
}

# 解析节奏要在 --check 和安装两条路径之前做完（crontab 的日程、--check 的判旧口径、
# 结尾报告「现在生效的是哪一条」用的是同一份值）。
CADENCE_OK=0
CRON_CHEAP_MISSING=1     # 1 = 连「便宜复核」那条都写不出（读不到周期，或周期大过一天）
CRON_FULL_MISSING=""     # 非空 = 没有「完整择优」那条，值就是原因（结尾要说清楚）
if resolve_cadence; then
    CADENCE_OK=1
    if ! write_cron_schedule; then
        if [ -z "$CHEAP_SCHED" ]; then
            CRON_CHEAP_MISSING=1
        elif [ "$CHEAP_STEP" -lt 2 ]; then
            CRON_FULL_MISSING="cheap-every-cron-unit"
        else
            CRON_FULL_MISSING="period-not-expressible"
        fi
    fi
fi

# 人读的「这台机器现在的节奏」一行。把来源也写出来（env / 正在跑的 daemon / daemon 自己的
# 默认值）—— 这次的故障正是三个文件各有一份默认值、谁都说自己在定周期，而实际生效的
# 是 900s 的 tick，没有任何地方说得清。
cadence_summary() {
    if [ "${CADENCE_OK:-0}" != 1 ]; then
        printf '无法判定（env、正在跑的 daemon、github-road-daemon.sh 三处都读不到周期）'
        return
    fi
    s="便宜复核 ${INTERVAL}s(来源:${INTERVAL_SRC})"
    if [ "$CHEAP_EFFECTIVE" != "$INTERVAL" ]; then
        s="$s -> cron 粒度取整后 ${CHEAP_EFFECTIVE}s"
    fi
    if [ -n "$FULL_EFFECTIVE" ]; then
        s="$s; 完整择优每 ${FULL_EVERY} 次 = ${FULL_EFFECTIVE}s(来源:${FULL_EVERY_SRC})"
    elif [ "$CRON_FULL_MISSING" = "period-not-expressible" ]; then
        s="$s; 完整择优：$(( CHEAP_EFFECTIVE * FULL_EVERY ))s 超出 crontab 能表达的范围 -> 请用 daemon"
    elif [ -n "$CRON_FULL_MISSING" ]; then
        s="$s; 完整择优：crontab 表达不了与便宜行错开的日程（便宜行每个最小单位都跑），只做便宜复核"
    fi
    printf '%s' "$s"
}

# ------------------------------------------------------------------ --check
if [ "$MODE" = check ]; then
    installed=0
    for f in "$BASHRC" "$PROFILE"; do
        marker_in "$f" && installed=1
    done
    [ -x "$GHR_DEST" ] && installed=1
    if [ "$installed" = 0 ]; then
        printf '[check] not installed（未安装）：%s 和 %s 里没有 "%s" 的 hook，也没有 %s\n' \
            "$BASHRC" "$PROFILE" "$MARK" "$GHR_DEST"
        printf '[check] 提示：跑 install.sh 安装。（libpin.so / pin 文件即使还在，也不算已安装）\n'
        exit 1
    fi

    bad=0
    for f in "$BASHRC" "$PROFILE"; do
        if marker_in "$f"; then
            if block_points_here "$f"; then
                printf '[check] OK   hook %s -> %s\n' "$f" "$HERE"
            else
                printf '[check] !!   hook %s 指向别的路径（不是 %s）- 重跑 install.sh 会改写\n' "$f" "$HERE"
                bad=1
            fi
        else
            printf '[check] ..   %s 里没有 hook（.bashrc 有交互守卫，login shell 需要这个）\n' "$f"
        fi
    done
    for need in "$SO" "$SELECT" "$DAEMON" "$ENSURE" "$STATUS"; do
        if [ -f "$need" ]; then
            printf '[check] OK   文件 %s\n' "$need"
        else
            printf '[check] !!   缺少 %s\n' "$need"
            bad=1
        fi
    done
    if [ -x "$GHR_DEST" ]; then
        # ghr 是「复制 + 写死技能目录」装的，所以同样要按路径核对（与 hook 的判重口径一致）。
        if grep -qF "GHR_FILES_DEFAULT=\"$HERE\"" "$GHR_DEST"; then
            printf '[check] OK   %s -> %s\n' "$GHR_DEST" "$HERE"
        else
            printf '[check] !!   %s 里的技能目录不是 %s - 重跑 install.sh 会改写\n' "$GHR_DEST" "$HERE"
            bad=1
        fi
    else
        printf '[check] !!   缺少 %s（重跑 install.sh）\n' "$GHR_DEST"
        bad=1
    fi

    # 调度器：必须说清「这台机器上真正执行的是哪一条、节奏是多少」。crontab 条目只有在
    # cron 守护进程真的在跑时才会执行（本机就是装了但从未执行的那种）。
    sched=""
    if cron_is_running; then sched="cron"; fi
    if out="$(sh "$ENSURE" --check 2>&1)"; then
        printf '[check] OK   调度器 %s（%s）\n' "${sched:-daemon}" "$out"
        printf '[check]      实际节奏: %s\n' "$(cadence_summary)"
        if [ -z "$sched" ]; then
            printf '[check]      注意：这台机器上没有 cron 守护进程在跑 -> crontab 里的条目不会执行，\n'
            printf '[check]             真正生效的是上面这个 daemon。\n'
        fi
    else
        if [ -n "$sched" ]; then
            printf '[check] OK   调度器 %s（daemon 未运行，属正常）\n' "$sched"
            printf '[check]      crontab 的两条日程就是它的实际节奏: %s\n' "$(cadence_summary)"
        else
            printf '[check] !!   没有任何调度器：cron 不在跑，daemon 也不在跑 -> sh %s\n' "$ENSURE"
            bad=1
        fi
    fi

    if [ "$CADENCE_OK" != 1 ]; then
        # 判旧口径依赖便宜复核的周期；读不到就不用一个猜的数去判「pin 新不新」。
        printf '[check] ..   pin 年龄无法判定：读不到自愈周期（见上面 %s 的 CONFIG）\n' "$DAEMON"
        bad=1
    elif pin_age_ok "$INTERVAL"; then
        printf '[check] OK   pin %s（在 %s×%ss 内）\n' "$PIN_FILE" "$CHECK_STALE_FACTOR" "$INTERVAL"
    else
        printf '[check] !!   pin 过期或不存在：%s（阈值 %s×%ss）-> sh %s 或 bash %s\n' \
            "$PIN_FILE" "$CHECK_STALE_FACTOR" "$INTERVAL" "$ENSURE" "$HERE/fix-now.sh"
        bad=1
    fi

    if [ "$bad" = 0 ]; then
        printf '[check] 结论：安装完好。\n'
        exit 0
    fi
    printf '[check] 结论：装过但不健康（见上面 !! 行）。\n'
    exit 2
fi

# -------------------------------------------------------------------- 安装
FAIL=0        # 任何「真失败」都置 1；结尾统一按它决定退出码（成功必须是 0）
command -v gcc  >/dev/null || { echo "ERROR: gcc not found (needed once to build libpin.so)"; exit 1; }
command -v curl >/dev/null || { echo "ERROR: curl not found"; exit 1; }

# 1. build the shim -----------------------------------------------------------
log "building libpin.so"
gcc -shared -fPIC -O2 -Wall -o "$SO" "$SRC" -ldl
if ! env LD_PRELOAD="$SO" true >/dev/null 2>&1; then
    note "ERROR: libpin.so sanity check failed"
    exit 1
fi
log "libpin.so built and sanity-checked"

# 2. initial IP selection -----------------------------------------------------
# 真实成本见 usage()：完整择优一轮要探测每台主机的全部候选 IP，本机实测 222-353s
# （便宜复核才是 ~100s 那一档）。这一步失败**不算安装失败**：hook、ghr、
# crontab、daemon 都已经装好了，自愈会在下一个周期自己补上 pin —— 所以这里只记录状态
# （NO_PIN），由结尾统一报告并给出下一步，而不是把安装判为失败。
if [ "$SELECT_FIRST" = 0 ]; then
    if [ "$CADENCE_OK" = 1 ]; then
        log "--no-select: 跳过初始择优，选 IP 完全交给 daemon/cron（下一个便宜复核周期"
        log " ${INTERVAL}s 内会补上 pin：没有可用 pin 时 selector 会在同一次运行里升级成完整择优）"
    else
        log "--no-select: 跳过初始择优，选 IP 完全交给 daemon/cron（自愈的下一个周期会补上 pin）"
    fi
else
    log "selecting initial GitHub IPs（完整择优：要探测每台主机的全部候选 IP；本机实测 222-353s"
    log "一轮，这不是卡住了；不想等就重跑 install.sh --no-select）"
    if ! GITHUB_ROAD_PIN="$PIN_FILE" GITHUB_ROAD_LOG="$LOG_FILE" bash "$SELECT"; then
        if [ -f "$PIN_FILE" ]; then
            note "警告: 择优失败（$SELECT），已沿用上一轮的 pin（$PIN_FILE）；先看 sh $STATUS"
        fi
    fi
fi
# 「现在到底有没有可用 pin」只在这里判一次：跳过择优、择优失败、以及「退出 0 但一条都没
# pin 上」是同一个结果，都必须说出来并给下一步。
NO_PIN=0
if ! { [ -f "$PIN_FILE" ] && grep -qvE '^[[:space:]]*(#|$)' "$PIN_FILE" 2>/dev/null; }; then
    if [ "$SELECT_FIRST" = 0 ]; then
        note "警告: $PIN_FILE 里没有任何可用地址（本次用 --no-select 跳过了初始择优）"
    else
        note "警告: 初始择优没有产出任何可用地址（$PIN_FILE）"
    fi
    NO_PIN=1
fi

# 3. shell hooks（bashrc + profile，按路径判重） ------------------------------
#SRC: 本机 .bashrc 的 hook 在第 110-118 行，而第 5 行是 `[ -z "$PS1" ] && return`
#      → 只装 .bashrc 等于「cron / CI / agent 里永远不生效」；.profile 是 login shell
#      （含很多 CI/容器入口）走的那条路，两边都要有。
for f in "$BASHRC" "$PROFILE"; do
    if ! install_hook "$f"; then note "ERROR: 处理 $f 失败（未改动它）"; FAIL=1; fi
done

# 4. ghr：不依赖 shell hook 的用法 --------------------------------------------
#SRC: 上面那条事实说明「靠 shell 加载 shim」在这类机器上不可靠；ghr 直接把
#      LD_PRELOAD/GITHUB_ROAD_PIN 套在子命令上，任何 shell 都能用。
if [ -f "$GHR_SRC" ]; then
    mkdir -p "$GHR_DIR"
    # 把这份技能目录写死进安装的副本：~/.local/bin/ghr 从此与本次安装的副本绑定。
    sed_here=${HERE//|/\\|}
    tmp="$GHR_DEST.tmp.$$"
    if sed "s|__GITHUB_ROAD_FILES_DIR__|$sed_here|" "$GHR_SRC" >"$tmp" && chmod "$GHR_MODE" "$tmp" && mv -f "$tmp" "$GHR_DEST"; then
        log "$GHR_DEST 已安装（用法：ghr <命令…>，ghr --doctor）"
    else
        rm -f "$tmp"
        note "ERROR: 无法安装 $GHR_DEST（权限？）"
        FAIL=1
    fi
else
    note "ERROR: 缺少 $GHR_SRC，无法安装 ghr"
    FAIL=1
fi

# 5. crontab auto-heal：两档节奏写进两条日程（改前备份；读不到现有 crontab 就不动它）--
# 有 crontab(1) 就写这两条：cron 不在跑时它们是惰性的，但装了无害，且以后机器上出现 cron
# 就自动生效；真正「现在就有效」的自愈由下一步的 daemon 保证（下一步会把这件事说清楚）。
# Quote one value for the /bin/sh command line in crontab; cron also gives %
# special meaning, so escape it before the shell sees the quoted string.
cron_quote() {
    local s=${1//%/\\%}
    s=${s//\'/\'\\\'\'}
    printf "'%s'" "$s"
}
# 两条日程由 resolve_cadence() + write_cron_schedule() 算出来（推导和「为什么要错开
# offset 分钟」写在 write_cron_schedule() 上面）。两条必须进同一个 marker 块、出同一个
# marker 块：uninstall.sh 只按 marker 删块，两条一起删干净才不会留下半套节奏。
CRON_ENV="GITHUB_ROAD_PIN=$(cron_quote "$PIN_FILE") GITHUB_ROAD_LOG=$(cron_quote "$LOG_FILE") GITHUB_ROAD_QUIET=1"
CRON_CHEAP_LINE=""
CRON_FULL_LINE=""
if [ "$CADENCE_OK" = 1 ]; then
    CRON_CHEAP_LINE="$CHEAP_SCHED $CRON_ENV /bin/bash $(cron_quote "$SELECT") --revalidate >/dev/null 2>&1"
    if [ -n "$FULL_SCHED" ]; then
        CRON_FULL_LINE="$FULL_SCHED $CRON_ENV /bin/bash $(cron_quote "$SELECT") >/dev/null 2>&1"
    fi
fi

CRON_FAIL=0
if ! command -v crontab >/dev/null 2>&1; then
    log "这台机器没有 crontab(1)：跳过 crontab 自愈（后面用 daemon）"
elif ! CUR="$(crontab -l 2>/dev/null)"; then
    # 区分「用户根本没有 crontab」和「读取失败」：前者可以继续（下面新建），
    # 后者绝不能覆盖 —— 原来的 `|| true` + `crontab -` 会把用户的整份 crontab
    # 换成只剩 marker 块。
    if crontab -l 2>&1 | grep -qi 'no crontab for'; then
        CUR=""
        log "当前用户还没有 crontab：新建"
    else
        note "ERROR: crontab -l 失败：为避免覆盖你原有的 crontab，本次不动 crontab（保持原样）。"
        note "       （原内容保持原样；如需自愈请用 daemon：sh $ENSURE）"
        CRON_FAIL=1
    fi
else
    # 备份 + 逐字保留原内容（旧版把空行也 grep -v 掉了）。
    BK="$HOME/.hermes/crontab.before-$(date -u +%Y%m%dT%H%M%SZ)"
    mkdir -p "$(dirname "$BK")" 2>/dev/null || true
    if printf '%s\n' "$CUR" >"$BK" 2>/dev/null; then
        log "已备份当前 crontab -> $BK"
    else
        note "ERROR: 无法写备份 $BK：不动 crontab"
        CRON_FAIL=1
    fi
fi
if [ "$CRON_FAIL" = 0 ] && command -v crontab >/dev/null 2>&1; then
    if [ -z "$CRON_CHEAP_LINE" ]; then
        # 读不到/表达不了周期就一条也不写。写一条按猜的周期跑的日程，正是这次故障的成因
        # （三个文件里各自独立的「默认 900」）。
        if [ "$CADENCE_OK" != 1 ]; then
            note "ERROR: 读不到自愈周期（env、正在跑的 daemon、$DAEMON 的 CONFIG 三处都没有可用值）"
        else
            note "ERROR: 自愈周期 ${INTERVAL}s 超出 crontab 能表达的范围（见 cron_sched_for 的边界）"
        fi
        note "       -> 本次不动 crontab（不写按猜测或近似周期跑的日程）。"
        CRON_FAIL=1
    else
        NEW="$(printf '%s\n' "$CUR" | sed "/# >>> ${MARK} >>>/,/# <<< ${MARK} <<</d")"
        if {
                if [ -n "$NEW" ]; then printf '%s\n' "$NEW"; fi
                printf '# >>> %s >>>\n' "$MARK"
                printf '%s\n' "$CRON_CHEAP_LINE"
                if [ -n "$CRON_FULL_LINE" ]; then printf '%s\n' "$CRON_FULL_LINE"; fi
                printf '# <<< %s <<<\n' "$MARK"
            } | crontab -; then
            log "crontab 已写入同一个 marker 块（uninstall.sh 按 marker 整块撤销，两条一起撤）："
            log "  便宜复核 $CHEAP_SCHED -> 每 ${CHEAP_EFFECTIVE}s（设计值 ${INTERVAL}s，来源：${INTERVAL_SRC}；一轮实测 ~97s）"
            if [ -n "$CRON_FULL_LINE" ]; then
                log "  完整择优 $FULL_SCHED -> 每 ${FULL_EFFECTIVE}s（= 便宜步长 ×${FULL_EVERY}，来源：${FULL_EVERY_SRC}；一轮实测 222-353s）"
                log "  两条已错开：完整择优落在第 ${FULL_SCHED%% *} 分钟（= 便宜步长 ${CHEAP_STEP} 的一半向上取整），"
                log "  与便宜行永不落在同一分钟，否则 selector 的 lock-busy skip 会把完整择优吃掉"
                if [ "$FULL_EFFECTIVE" -gt $(( CHEAP_EFFECTIVE * FULL_EVERY )) ]; then
                    note "  注意：完整择优的真实间隔是 ${FULL_EFFECTIVE}s，比名义值"
                    note "  $(( CHEAP_EFFECTIVE * FULL_EVERY ))s 长 —— 超过一小时的周期 crontab 只能按整小时近似。"
                    note "  要精确的两档节奏就用常驻 daemon（sh $ENSURE），它按秒 sleep。"
                fi
            else
                case "$CRON_FULL_MISSING" in
                    cheap-every-cron-unit)
                        note "  没有写「完整择优」那条：便宜复核已经是每个 cron 最小单位（${CRON_MINUTE_SECONDS}s）一次，"
                        note "  两条无法错峰（写了也只会互相 lock-busy skip）。要完整择优就把 GITHUB_ROAD_INTERVAL"
                        note "  设到 >= $(( 2 * CRON_MINUTE_SECONDS ))s。" ;;
                    period-not-expressible)
                        note "  没有写「完整择优」那条：完整择优的周期 $(( CHEAP_EFFECTIVE * FULL_EVERY ))s 超过了 crontab"
                        note "  能表达的范围（小时字段的步长最大 23，见 cron_sched_for）。只保留了便宜复核那条；"
                        note "  这种节奏请用常驻 daemon：sh $ENSURE" ;;
                    *)
                        note "  没有写「完整择优」那条（$CRON_FULL_MISSING）；只用便宜复核那一档。" ;;
                esac
            fi
        else
            note "ERROR: 写入 crontab 失败（你的 crontab 未改动，备份见 ~/.hermes/crontab.before-*）"
            CRON_FAIL=1
        fi
    fi
fi

# 6. crontab 装好了 —— 但这台机器上到底是谁在跑？说清楚，别只留一条警告。 --------
#SRC: 本机就是这种机器：/usr/sbin/cron 存在、crontab 条目也装好了，但没有任何 cron
#      进程在跑，那条目 3 年多没执行过一次。只警告等于什么都没发生。
if cron_is_running; then
    both="便宜复核 $CHEAP_SCHED（每 ${CHEAP_EFFECTIVE}s）"
    if [ -n "$FULL_SCHED" ]; then
        both="$both、完整择优 $FULL_SCHED（每 ${FULL_EFFECTIVE}s）"
    fi
    log "检测到 cron 守护进程 -> 上面的 crontab 条目会真的执行，这台机器上生效的就是它们："
    log "  $both"
    log "  这种机器上不需要常驻 daemon（ensure-running.sh 也保证只会有一个实例）。"
else
    note "未检测到 cron/crond 在跑（本机实测：/usr/sbin/cron 存在但 pgrep -x cron 为空）"
    note "→ 上面写的 crontab 条目装了也不会执行（留着，将来有 cron 就自动生效）；改用常驻 daemon 自愈。"
    note "  这台机器上真正生效的是下面这个 daemon，不是 crontab。"
    if out="$(sh "$ENSURE" 2>&1)"; then
        dpid="$(printf '%s\n' "$out" | sed -n 's/.*pid=\([0-9]*\).*/\1/p')"
        log "常驻 daemon：$out"
        # 节奏只信 daemon 写进 lock 的值（ensure-running 报的就是它），不信本脚本的推算。
        dit="$(printf '%s\n' "$out" | tr ' ' '\n' | sed -n 's/^interval=\([0-9][0-9]*\)$/\1/p' | head -n 1)"
        dfe="$(printf '%s\n' "$out" | tr ' ' '\n' | sed -n 's/^full_every=\([0-9][0-9]*\)$/\1/p' | head -n 1)"
        if [ -n "$dit" ]; then
            log "实际生效的节奏（daemon 写进 lock 的权威值）：便宜复核 每 ${dit}s"
            if [ -n "$dfe" ]; then
                log "  完整择优 每 ${dfe} 次 ≈ $(( dit * dfe ))s（一轮实测 222-353s，真实间隔还要加上它）"
            else
                note "  这个 daemon 没有把 full_every 写进 lock = 它跑的是旧版本代码（没有两档节奏）"
                note "  -> 让它换新代码：kill -TERM ${dpid:-<pid>} 然后 sh $ENSURE"
            fi
        fi
        # 一致性检查：这次写进 crontab 的日程 vs 正在跑的 daemon 的实际节奏。不一致必须说
        # 出来 —— 本次的故障就是「lock 里是 900、设计是 300」而没人说；正在跑的 daemon
        # 不会被 install.sh 重启（那是它的选择），所以只能报告 + 给修法。
        if [ "$CADENCE_OK" = 1 ] && [ -n "$dit" ] && [ "$dit" != "$INTERVAL" ]; then
            note "!! 节奏不一致：正在跑的 daemon 用 ${dit}s，而这次 crontab 按 ${INTERVAL}s（来源：${INTERVAL_SRC}）写。"
            note "   要让两者一致：kill -TERM ${dpid:-<pid>} 然后 sh $ENSURE（不导出 GITHUB_ROAD_INTERVAL 即用 daemon 的默认值）"
        fi
        log "以后停止它：kill -TERM ${dpid:-<pid>}   重开：sh $ENSURE   日志：$LOG_FILE"
    else
        note "ERROR: 常驻 daemon 起不来：$out"
        FAIL=1
    fi
fi

# 结果与退出码：成功必须 0，真失败必须非 0。旧版结尾的 `[ -f x ] && printf …` 在
# set -e 下会把一次成功的安装变成非 0（或在文件不存在时提前退出）。
# 「现在还没有可用 pin」（NO_PIN）**不**算这里的失败：安装该做的都做完了，缺的 pin 由
# fix-now.sh 或自愈的下一个周期补上 —— 它只改变结尾的报告，不改退出码。
rc=0
[ "$FAIL" = 0 ] || rc=1
[ "$CRON_FAIL" = 0 ] || rc=1

log "done."
# 「没有可用 pin」不是安装失败：hook / ghr / crontab / daemon 都装好了，自愈会在下一个
# 周期自己补上。但必须明确说出来并给出下一步，不能让人以为已经好了。
if [ "$NO_PIN" = 1 ]; then
    note "已安装但还没有可用的 pin（$PIN_FILE）-> 现在就要：bash $HERE/fix-now.sh"
    if [ "$CADENCE_OK" = 1 ]; then
        note "  或什么都不做：生效的那条自愈（见上面第 6 步说明的机制）下一个便宜复核 ${INTERVAL}s 内"
        note "  会发现没有可用 pin，并在同一次运行里升级成完整择优；只想看现状：sh $STATUS"
    else
        note "  或什么都不做：自愈会在它的下一个周期自己重选；只想看现状：sh $STATUS"
    fi
fi
log "activate now:  source ~/.profile && source ~/.bashrc   （或开新 shell）"
log "verify:        ghr curl -sI https://github.com | head -1    或    sh $STATUS"
if [ -f "$PIN_FILE" ]; then
    sed 's/^/[pin] /' "$PIN_FILE"
fi
if [ -f "$CAND_FILE" ]; then
    printf '[learned] %s 个已验证候选 IP 已沉淀到 %s（每轮择优自动更新，可手工追加）\n' \
        "$(grep -vc '^#' "$CAND_FILE")" "$CAND_FILE"
fi
if [ "$rc" != 0 ]; then
    note "安装未完全成功：见上面 ERROR 行（未改动的部分保持原样）。"
    exit "$rc"
fi
exit 0
