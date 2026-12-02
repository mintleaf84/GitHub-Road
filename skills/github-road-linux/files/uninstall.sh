#!/bin/bash
# uninstall.sh -- 撤掉 GitHub-Road Linux 的钩子：shell hook（bashrc + profile）、crontab
# 条目、常驻 daemon、~/.local/bin/ghr，以及 git 的 http.curloptResolve 固定项。
# 保留 libpin.so、pin 文件和已学习 IP 池；彻底删掉请见最后两行提示。
#
# 环境变量（每一项的默认值、单位和出处都写在下面的 CONFIG 块里，这里只列名字）：
#   GITHUB_ROAD_DAEMON_LOCK      daemon 的 lock 路径（与 daemon / ensure-running / status 同名）
#   GITHUB_ROAD_GIT_RESOLVE_LIST select 写下的 git 固定项清单（与 select / status 同名）
#   GITHUB_ROAD_GHR_DIR          装 ghr 的目录（与 install.sh 同名，必须一致才能撤干净）
#   GITHUB_ROAD_STOP_WAIT_STEPS  TERM 之后等 daemon 自己退的重试次数（默认 30 次）
#   GITHUB_ROAD_STOP_WAIT_STEP   每次重试之间等多久，s（默认 0.1 s）
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ============================================================================
# CONFIG —— 本脚本所有可调参数都在这一块：单位（s = 秒，n = 次数）、#SRC: 出处，
# 以及可覆盖它的环境变量名。MARK 是块标记（身份，不是可调参数）：它写在用户的
# ~/.bashrc / ~/.profile / crontab 里，与 install.sh 必须是同一个字符串，所以
# 故意不开放成环境变量 —— 两边能各改一次 = 撤不掉。
# ============================================================================
MARK="github-road-linux"          # 与 install.sh 里的同名同值（见 install.sh 的 CONFIG）
BASHRC="$HOME/.bashrc"            #SRC: install.sh 写 hook 的两处之一
PROFILE="$HOME/.profile"          #SRC: 另一处（login shell）
GHR_DIR="${GITHUB_ROAD_GHR_DIR:-$HOME/.local/bin}"   # 与 install.sh 同一个变量；下面两份路径都从它派生
GHR_DEST="$GHR_DIR/ghr"           # DERIVED
LOCK="${GITHUB_ROAD_DAEMON_LOCK:-$HOME/.hermes/.github-road-daemon.lock}"
#SRC: 撤销 git 固定项只能按 select 自己记下的那份清单来（格式 <host>:<port>:<ip>），
#      所以这里读的是与 select-github-ip.sh / status.sh 完全同一个变量、同一个默认路径。
RESOLVE_LIST="${GITHUB_ROAD_GIT_RESOLVE_LIST:-$HOME/.hermes/github-road-git-resolve.list}"
#SRC: 与 github-road-daemon.sh 的停止语义配套：daemon 有 TERM trap（会写 stopped 记录并清
#      lock）， TERM 后最多再等一轮 select 的时间；3s（30×0.1）足够观察它是否自己退。
STOP_WAIT_STEPS="${GITHUB_ROAD_STOP_WAIT_STEPS:-30}"   # n 次
STOP_WAIT_STEP="${GITHUB_ROAD_STOP_WAIT_STEP:-0.1}"    # s / 次（总预算 = STEPS × STEP）

log() { printf '[uninstall] %s\n' "$*"; }

# 1. 先停掉常驻 daemon：pid 用 ensure-running.sh --check 的判定（只读、不启动），
#    它已经核过「kill -0 + argv 里确实是本脚本」，pid 被复用不会被误停。
daemon_pid=""
if [ -f "$HERE/ensure-running.sh" ]; then
    daemon_pid="$(sh "$HERE/ensure-running.sh" --check 2>/dev/null |
                  sed -n 's/.*pid=\([0-9]*\).*/\1/p')"
fi
case "${daemon_pid:-}" in ''|*[!0-9]*) daemon_pid="" ;; esac
if [ -z "$daemon_pid" ] && [ -f "$LOCK" ]; then
    # 兜底：ensure-running.sh 不在（被删了），只能直接读 lock。
    daemon_pid="$(awk 'NR==1{print $1; exit}' "$LOCK" 2>/dev/null)"
fi
case "${daemon_pid:-}" in ''|*[!0-9]*) daemon_pid="" ;; esac
if [ -n "$daemon_pid" ] && kill -0 "$daemon_pid" 2>/dev/null; then
    log "停止常驻 daemon pid=$daemon_pid"
    kill -TERM "$daemon_pid" 2>/dev/null
    n=0
    while [ "$n" -lt "$STOP_WAIT_STEPS" ] && kill -0 "$daemon_pid" 2>/dev/null; do
        sleep "$STOP_WAIT_STEP"
        n=$((n + 1))
    done
    if kill -0 "$daemon_pid" 2>/dev/null; then
        log "TERM 没生效，强制 KILL pid=$daemon_pid"
        kill -KILL "$daemon_pid" 2>/dev/null
    fi
    log "daemon 已停止"
else
    log "没有常驻 daemon 在跑（lock 里的 pid=${daemon_pid:-无} 已失效）"
fi
# 清 lock：truncate 而不是 rm（flock 按 inode 加锁，rm 会让下一个实例锁到新 inode）。
if [ -f "$LOCK" ]; then
    printf '' >"$LOCK" 2>/dev/null && log "已清空 lock $LOCK"
fi

# 2. shell hooks（bashrc + profile）
remove_hook() { # $1 = rc 文件
    f="$1"
    if [ -L "$f" ]; then
        # sed -i 会替换软链接本身；改它指向的文件。
        tgt="$(readlink -f "$f" 2>/dev/null || true)"
        [ -n "$tgt" ] || { log "无法解析软链接: $f"; return; }
    else
        tgt="$f"
    fi
    if grep -q ">>> ${MARK} >>>" "$f" 2>/dev/null; then
        sed -i "/# >>> ${MARK} >>>/,/# <<< ${MARK} <<</d" "$tgt"
        log "已移除 $f 里的激活 hook"
    else
        log "$f 里没有激活 hook"
    fi
}
remove_hook "$BASHRC"
remove_hook "$PROFILE"

# 3. crontab 条目：同样先备份，再逐字保留其余内容（不删空行）。
# install.sh 写的是**两条**日程（便宜复核 + 完整择优）加上 marker，全在同一个块里；
# 这里按 marker 的范围整块删除，所以两条一起消失，不会留下「半套节奏」——这就是两条
# 必须进同一个块的原因（改 uninstall 的人不需要知道有几条、各自什么日程）。
if command -v crontab >/dev/null 2>&1; then
    if CUR="$(crontab -l 2>/dev/null)"; then
        if printf '%s\n' "$CUR" | grep -q ">>> ${MARK} >>>"; then
            BK="$HOME/.hermes/crontab.before-$(date -u +%Y%m%dT%H%M%SZ)"
            mkdir -p "$(dirname "$BK")" 2>/dev/null || true
            if printf '%s\n' "$CUR" >"$BK" 2>/dev/null; then
                log "已备份当前 crontab -> $BK"
                if printf '%s\n' "$CUR" | sed "/# >>> ${MARK} >>>/,/# <<< ${MARK} <<</d" | crontab -; then
                    log "已移除 crontab 自愈条目（整个 marker 块：两档日程一起撤）"
                else
                    log "写入 crontab 失败（原内容未改动，备份见 $BK）"
                fi
            else
                log "无法写备份 $BK：不动 crontab"
            fi
        else
            log "crontab 里没有本技能的条目"
        fi
    else
        log "crontab -l 失败：不动 crontab（你的条目保持原样）"
    fi
else
    log "这台机器没有 crontab(1)"
fi

# 4. ghr
if [ -e "$GHR_DEST" ] || [ -L "$GHR_DEST" ]; then
    rm -f "$GHR_DEST" && log "已移除 $GHR_DEST"
else
    log "没有 $GHR_DEST"
fi

# 5. 撤销 git 的 IP 固定：#SRC: 择优脚本把生效过的条目记在 $RESOLVE_LIST
#    （格式 <host>:<port>:<ip>），撤销用 git 文档里的清除写法 `--add … "-host:port"`。
if [ -f "$RESOLVE_LIST" ]; then
    if ! command -v git >/dev/null 2>&1; then
        log "没有 git：无法撤销 http.curloptResolve，列表保留在 $RESOLVE_LIST"
    else
        fail=0
        for hp in $(grep -Eo '^[^ #[:space:]]+:[0-9]+:' "$RESOLVE_LIST" 2>/dev/null |
                    sed 's/:$//' | sort -u); do
            [ -n "$hp" ] || continue
            if git config --global --add http.curloptResolve "-${hp}"; then
                log "已撤销 git 固定项: $hp"
            else
                log "撤销失败: $hp"
                fail=1
            fi
        done
        if [ "$fail" = 0 ]; then
            rm -f "$RESOLVE_LIST" && log "已删除 $RESOLVE_LIST"
        else
            log "有条目撤销失败，列表保留：$RESOLVE_LIST"
        fi
    fi
else
    log "没有 $RESOLVE_LIST（git 的 IP 固定项不是本机写的，未改动）"
fi

log "完成。（pin 文件、已学习 IP 池和 libpin.so 保留；"
log "彻底还原请删除 \$HOME/.hermes/github-pin 和 \$HOME/.hermes/github-candidates）"
log "自检：bash $HERE/install.sh --check"
