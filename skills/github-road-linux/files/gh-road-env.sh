#!/bin/sh
# gh-road-env.sh -- 在「当前 shell」激活 GitHub-Road 的 pin。可被 sh/dash/bash source：
#   . files/gh-road-env.sh
#   GITHUB_ROAD_HOME=<files 目录> GITHUB_ROAD_SO=<libpin.so> . files/gh-road-env.sh
#
# 为什么改成这样（本机实测 2026-12-01，对应下面的 #SRC）：
#SRC: ~/.bashrc:5 是 Debian 的 `[ -z "$PS1" ] && return`，已装 hook 在 ~/.bashrc:110-118
#      → cron / CI / agent / 任何 `bash -c` 永远不会加载 shim。所以本文件必须能被最普通
#      的 /bin/sh（本机是 dash）source，install.sh 也会把同样的 hook 写进 ~/.profile。
#SRC: 旧版本无条件 export LD_PRELOAD，libpin.so 不存在时得到「静默失效」的环境 —— 看着
#      激活了、其实没有拦截。现在只有文件真存在才 export，否则明确报错并返回非 0。
# 这里刻意不改 shell 选项（source 会污染调用者的交互 shell），也不留临时变量。

_ghr_here() {
    # 定位技能 files/ 目录。顺序：显式 GITHUB_ROAD_HOME → bash/zsh 的 source 路径 →
    # $0 → 已知安装位置。#SRC: 本机已装 hook 曾指向 /root/github-road-linux/skills/...
    # （仓库副本）而不是 /root/.claude/skills/...（安装副本），所以「靠猜的相对路径」不可靠，
    # 必须由安装方（install.sh 写的 hook / 安装的 ghr）显式给出 GITHUB_ROAD_HOME。
    if [ -n "${GITHUB_ROAD_HOME:-}" ] && [ -f "$GITHUB_ROAD_HOME/gh-road-env.sh" ]; then
        printf '%s' "$GITHUB_ROAD_HOME"
        return 0
    fi
    # 只用最保守的几种途径：dash/sh 里没有 BASH_SOURCE，`${(%):-%x}` 这类 zsh 写法在
    # dash 里是「Bad substitution」会直接终止脚本，所以不要用。
    _g_src=""
    if [ -n "${BASH_SOURCE:-}" ]; then _g_src="$BASH_SOURCE";
    elif [ -f "${0:-}" ]; then _g_src="$0"; fi
    if [ -n "$_g_src" ] && [ -f "$_g_src" ]; then
        (cd "$(dirname "$_g_src")" && printf '%s' "$PWD")
        return 0
    fi
    # 文档里的用法就是在 files/ 里 `. ./gh-road-env.sh`；sh 里没有 BASH_SOURCE，
    # 当前目录里有这个文件就当它就是被 source 的那份。
    if [ -f "$PWD/gh-road-env.sh" ]; then printf '%s' "$PWD"; return 0; fi
    for _g_cand in "$HOME/.claude/skills/github-road-linux/files" \
                  "$HOME/.config/skills/github-road-linux/files"; do
        if [ -f "$_g_cand/gh-road-env.sh" ]; then printf '%s' "$_g_cand"; return 0; fi
    done
    return 1
}

_ghr_dir="$(_ghr_here)" || {
    printf '[gh-road] 找不到技能目录：请 source 本文件时设 GITHUB_ROAD_HOME=<files 目录>\n' >&2
    unset _g_src _g_cand _ghr_dir _ghr_here
    return 1 2>/dev/null || exit 1
}

_ghr_so="${GITHUB_ROAD_SO:-$_ghr_dir/libpin.so}"
_ghr_pin="${GITHUB_ROAD_PIN:-$HOME/.hermes/github-pin}"

if [ ! -f "$_ghr_so" ]; then
    printf '[gh-road] 未激活：libpin.so 不存在（%s）—— 先跑 install.sh，或用 GITHUB_ROAD_SO 指定路径\n' \
        "$_ghr_so" >&2
    unset _ghr_dir _ghr_so _ghr_pin _ghr_here _g_src _g_cand
    return 1 2>/dev/null || exit 1
fi

# 只有 .so 真存在才写进环境；重复 source 不重复添加。
export GITHUB_ROAD_HOME="$_ghr_dir"
export GITHUB_ROAD_PIN="$_ghr_pin"
case ":${LD_PRELOAD:-}:" in
    *":$_ghr_so:"*) : ;;
    *) export LD_PRELOAD="$_ghr_so${LD_PRELOAD:+:$LD_PRELOAD}" ;;
esac

if [ ! -f "$_ghr_pin" ]; then
    printf '[gh-road] 已激活 shim，但 pin 文件不存在（%s）：先跑 select-github-ip.sh\n' \
        "$_ghr_pin" >&2
fi
printf '[gh-road] active  LD_PRELOAD=%s  pin=%s\n' "$LD_PRELOAD" "$_ghr_pin"

unset _ghr_dir _ghr_so _ghr_pin _ghr_here _g_src _g_cand
