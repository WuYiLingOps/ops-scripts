#!/bin/bash
#
#********************************************************************
#Author:           YiLing Wu (hj)
#email:            huangjing510@126.com
#Date:             2026-12-09 14:02:33
#FileName:         switch_apt_source.sh
#URL:              https://script.huangjingblog.cn
#Description:      Ubuntu APT 源切换脚本 (Nexus 私服/中科大/清华TUNA/阿里云)
#                  自动通过 /etc/os-release 识别系统与版本代号，仅支持 Ubuntu
#                  自动适配 classic sources.list 与 deb822 .sources 两种格式
#                  使用方式: sudo bash switch_apt_source.sh [nexus|ustc|tuna|aliyun|auto|test|show|backup|restore]
#                  无参数执行时进入交互菜单
#Copyright (C):    2026 All rights reserved
#********************************************************************

export DEBIAN_FRONTEND=noninteractive

SCRIPT_NAME=$(basename "$0")
TIMESTAMP=$(date +%Y%m%d%H%M%S)

# 源地址，可通过环境变量覆盖
NEXUS_URL="${NEXUS_URL:-http://nexus.huang.org/repository/ubuntu-apt-proxy}"
TUNA_URL="${TUNA_URL:-https://mirrors.tuna.tsinghua.edu.cn/ubuntu}"
ALIYUN_URL="${ALIYUN_URL:-https://mirrors.aliyun.com/ubuntu}"
USTC_URL="${USTC_URL:-https://mirrors.ustc.edu.cn/ubuntu}"
# security 源走向；空=按源模板默认(清华→Ubuntu官方, 中科大/阿里/Nexus→跟随镜像站)
# official=Ubuntu 官方 security 源；mirror=跟随镜像站；其他值原样当作 URL 使用
SECURITY_MODE="${SECURITY_MODE:-}"
SECURITY_OFFICIAL_URL="http://security.ubuntu.com/ubuntu"
COMPONENTS="${COMPONENTS:-main restricted universe multiverse}"

# 是否生成 deb-src 行；空=按源模板默认(中科大默认注释以提速, 其余默认启用)
ENABLE_DEB_SRC="${ENABLE_DEB_SRC:-}"
SKIP_APT_UPDATE="${SKIP_APT_UPDATE:-false}"
FORCE="${FORCE:-false}"

# 运行时状态
CODENAME=""
TARGET_FILE=""
TARGET_FORMAT=""
EXTRA_FILE=""
SOURCE_NAME=""

# 颜色定义
GREEN="echo -e \E[32;1m"
RED="echo -e \E[31;1m"
YELLOW="echo -e \E[33;1m"
CYAN="echo -e \E[36;1m"
END="\E[0m"

# 日志函数（自动对齐到第 60 列）
color () {
    RES_COL=60
    MOVE_TO_COL="echo -en \\033[${RES_COL}G"
    SETCOLOR_SUCCESS="echo -en \\033[1;32m"
    SETCOLOR_FAILURE="echo -en \\033[1;31m"
    SETCOLOR_WARNING="echo -en \\033[1;33m"
    SETCOLOR_NORMAL="echo -en \E[0m"
    echo -n "$1" && $MOVE_TO_COL
    echo -n "["
    if [ $2 = "success" -o $2 = "0" ] ;then
        ${SETCOLOR_SUCCESS}
        echo -n $" OK "
    elif [ $2 = "failure" -o $2 = "1" ] ;then
        ${SETCOLOR_FAILURE}
        echo -n $"FAILED"
    else
        ${SETCOLOR_WARNING}
        echo -n $"WARNING"
    fi
    ${SETCOLOR_NORMAL}
    echo -n "]"
    echo
}

# 检查执行结果
check_result() {
    if [ $? -eq 0 ]; then
        color "$1 完成" 0
    else
        color "$1 失败" 1
        exit 1
    fi
}

# 检查root权限
check_root() {
    if [ $EUID -ne 0 ]; then
        color "请使用root用户执行 (sudo bash ${SCRIPT_NAME})" 1
        exit 1
    fi
}

# 识别系统：通过 /etc/os-release 判断，仅支持 Ubuntu
detect_system() {
    if [ ! -r /etc/os-release ]; then
        color "未找到 /etc/os-release，无法识别系统" 1
        exit 1
    fi
    . /etc/os-release
    if [ "${ID:-}" != "ubuntu" ]; then
        color "当前系统 ${PRETTY_NAME:-未知} 不是 Ubuntu，本脚本暂不支持" 1
        exit 1
    fi
    CODENAME="${VERSION_CODENAME:-}"
    if [ -z "${CODENAME}" ]; then
        # 兜底：从 VERSION="16.04.7 LTS (Xenial Xerus)" 中解析版本代号
        CODENAME=$(awk -F'(' '/^VERSION=/{split($2,a," ");print tolower(a[1]);exit}' /etc/os-release)
    fi
    if [ -z "${CODENAME}" ]; then
        color "无法获取 Ubuntu 版本代号 (VERSION_CODENAME)" 1
        exit 1
    fi
    color "系统: ${PRETTY_NAME} (${CODENAME})" 0
}

# 确定要写入的源文件与格式（Ubuntu 24.04+ 默认为 deb822 格式）
decide_target() {
    if [ -f /etc/apt/sources.list.d/ubuntu.sources ]; then
        TARGET_FILE="/etc/apt/sources.list.d/ubuntu.sources"
        TARGET_FORMAT="deb822"
        EXTRA_FILE="/etc/apt/sources.list"
    else
        TARGET_FILE="/etc/apt/sources.list"
        TARGET_FORMAT="classic"
        EXTRA_FILE=""
    fi
    color "目标源文件: ${TARGET_FILE} (${TARGET_FORMAT})" 0
}

# 判断文件是否包含生效的源条目（deb/deb-src/Types: 开头）
has_active_entries() {
    grep -Eq '^(deb |deb-src |Types:)' "$1" 2>/dev/null
}

# 规范化源地址，确保以 / 结尾
normalize_url() {
    local url="$1"
    [[ "${url}" == */ ]] || url="${url}/"
    echo "${url}"
}

get_source_url() {
    case "$1" in
        nexus)  echo "${NEXUS_URL}" ;;
        tuna)   echo "${TUNA_URL}" ;;
        aliyun) echo "${ALIYUN_URL}" ;;
        ustc)   echo "${USTC_URL}" ;;
        *)      echo "" ;;
    esac
}

get_source_display() {
    case "$1" in
        nexus)  echo "Nexus 私服" ;;
        tuna)   echo "清华 TUNA" ;;
        aliyun) echo "阿里云" ;;
        ustc)   echo "中科大 USTC" ;;
        *)      echo "$1" ;;
    esac
}

# security 套件地址：official=Ubuntu 官方 security 源，mirror=跟随镜像站，空=按源默认
# 清华默认注释 security 套件(环境不通官方源时 apt update 会等待超时)；
# 显式设置 SECURITY_MODE=official/mirror/<URL> 时才启用该套件
get_security_url() {
    local key="$1" mode="${SECURITY_MODE}"
    if [ -z "${mode}" ]; then
        case "${key}" in
            tuna) mode="official" ;;
            *)    mode="mirror" ;;
        esac
    fi
    case "${mode}" in
        official) echo "${SECURITY_OFFICIAL_URL}" ;;
        mirror)   echo "$(get_source_url "${key}")" ;;
        *)        echo "${mode}" ;;
    esac
}

# security 套件是否默认注释：清华且未显式指定 SECURITY_MODE 时注释掉
security_commented() {
    if [ "${SOURCE_NAME}" = "tuna" ] && [ -z "${SECURITY_MODE}" ]; then
        return 0
    fi
    return 1
}

# 是否生成 deb-src 行：显式 true/false 优先，空=按源默认(中科大默认注释, 其余启用)
use_deb_src() {
    if [ -n "${ENABLE_DEB_SRC}" ]; then
        [ "${ENABLE_DEB_SRC}" = "true" ] && return 0 || return 1
    fi
    [ "$1" = "ustc" ] && return 1 || return 0
}

# 测试源连通性（探测对应代号下的 InRelease 索引）
# 状态行只放短标签，长地址单独缩进一行输出，避免冲垮 color 的 60 列对齐
test_source() {
    local base_url="$1" display="$2" probe_url rc probe_err="" http_code hint
    # 去掉可能存在的尾部 / 再拼接，避免出现 ubuntu//dists 双斜杠
    probe_url="${base_url%/}/dists/${CODENAME}/InRelease"
    echo "    探测: ${probe_url}"
    rc=1
    hint="网络连接失败或超时"
    if command -v curl > /dev/null 2>&1; then
        probe_err=$(curl -kfsSL --connect-timeout 5 --max-time 10 -o /dev/null "${probe_url}" 2>&1) && rc=0
    elif command -v wget > /dev/null 2>&1; then
        probe_err=$(wget -q --timeout=10 -O /dev/null "${probe_url}" 2>&1) && rc=0
    else
        color "系统缺少 curl/wget，无法测试连通性" 2
        return 2
    fi
    if [ "${rc}" -eq 0 ]; then
        color "${display} 连通性正常" 0
    else
        # 从 curl 错误输出中提取 HTTP 状态码（如 403/404），提取不到则按网络错误提示
        http_code=$(echo "${probe_err}" | grep -oE 'error: [0-9]+' | tail -n 1 | grep -oE '[0-9]+')
        if [ -n "${http_code}" ]; then
            hint="服务端返回 HTTP ${http_code}"
        fi
        color "${display} 无法访问 (${hint})" 1
    fi
    return "${rc}"
}

# 生成传统 one-line 格式 (sources.list)，按源套用博客《Ubuntu 镜像源汇总》对应模板：
#   阿里云/Nexus: 全部套件走镜像站(含 security)，proposed 注释，deb-src 启用
#   清华:   主源/updates/backports 走镜像站，security 走 Ubuntu 官方(镜像同步有延迟)
#   中科大: 全部套件走镜像站，deb-src 默认注释以提高 apt update 速度
generate_classic() {
    local base_url="$1" sec_url src_prefix
    if use_deb_src "${SOURCE_NAME}"; then
        src_prefix=""
    else
        src_prefix="# "
    fi
    sec_url=$(normalize_url "$(get_security_url "${SOURCE_NAME}")")
    local sec_prefix=""
    if security_commented; then
        sec_prefix="# "
    fi
    echo "# ${TARGET_FILE} 由 ${SCRIPT_NAME} 于 ${TIMESTAMP} 生成 (${SOURCE_NAME})"
    case "${SOURCE_NAME}" in
        tuna)
            # 清华模板：镜像站(主源/updates/backports)；security 默认注释(环境不通官方源会超时)，
            # 取消注释或设 SECURITY_MODE=official/mirror 启用
            echo "${src_prefix}deb ${base_url} ${CODENAME} ${COMPONENTS}"
            echo "${src_prefix}deb-src ${base_url} ${CODENAME} ${COMPONENTS}"
            echo "${src_prefix}deb ${base_url} ${CODENAME}-updates ${COMPONENTS}"
            echo "${src_prefix}deb-src ${base_url} ${CODENAME}-updates ${COMPONENTS}"
            echo "${src_prefix}deb ${base_url} ${CODENAME}-backports ${COMPONENTS}"
            echo "${src_prefix}deb-src ${base_url} ${CODENAME}-backports ${COMPONENTS}"
            echo "# 安全更新源默认注释；如需启用: 取消下行注释, 或 SECURITY_MODE=official/mirror 重新生成"
            echo "${sec_prefix}deb ${sec_url} ${CODENAME}-security ${COMPONENTS}"
            echo "${sec_prefix}deb-src ${sec_url} ${CODENAME}-security ${COMPONENTS}"
            echo "# 预发布软件源，不建议启用"
            echo "# deb ${base_url} ${CODENAME}-proposed ${COMPONENTS}"
            echo "# deb-src ${base_url} ${CODENAME}-proposed ${COMPONENTS}"
            ;;
        ustc)
            # 中科大模板：全部套件走镜像站，deb-src 默认注释(提速)
            echo "# 默认注释了源码仓库，如有需要可自行取消注释"
            echo "deb ${base_url} ${CODENAME} ${COMPONENTS}"
            echo "${src_prefix}deb-src ${base_url} ${CODENAME} ${COMPONENTS}"
            echo "deb ${base_url} ${CODENAME}-security ${COMPONENTS}"
            echo "${src_prefix}deb-src ${base_url} ${CODENAME}-security ${COMPONENTS}"
            echo "deb ${base_url} ${CODENAME}-updates ${COMPONENTS}"
            echo "${src_prefix}deb-src ${base_url} ${CODENAME}-updates ${COMPONENTS}"
            echo "deb ${base_url} ${CODENAME}-backports ${COMPONENTS}"
            echo "${src_prefix}deb-src ${base_url} ${CODENAME}-backports ${COMPONENTS}"
            echo "# 预发布软件源，不建议启用"
            echo "# deb ${base_url} ${CODENAME}-proposed ${COMPONENTS}"
            echo "# deb-src ${base_url} ${CODENAME}-proposed ${COMPONENTS}"
            ;;
        *)
            # 阿里云/Nexus 模板：全部套件走同一镜像站，proposed 注释
            echo "deb ${base_url} ${CODENAME} ${COMPONENTS}"
            echo "deb-src ${base_url} ${CODENAME} ${COMPONENTS}"
            echo "deb ${base_url} ${CODENAME}-security ${COMPONENTS}"
            echo "deb-src ${base_url} ${CODENAME}-security ${COMPONENTS}"
            echo "deb ${base_url} ${CODENAME}-updates ${COMPONENTS}"
            echo "deb-src ${base_url} ${CODENAME}-updates ${COMPONENTS}"
            echo "# deb ${base_url} ${CODENAME}-proposed ${COMPONENTS}"
            echo "# deb-src ${base_url} ${CODENAME}-proposed ${COMPONENTS}"
            echo "deb ${base_url} ${CODENAME}-backports ${COMPONENTS}"
            echo "deb-src ${base_url} ${CODENAME}-backports ${COMPONENTS}"
            ;;
    esac
}

# 生成 deb822 格式 (.sources)，适配 Ubuntu 24.04+；security 套件单独一个 stanza
generate_deb822() {
    local base_url="$1" types_line signed_by="" sec_url
    if use_deb_src "${SOURCE_NAME}"; then
        types_line="Types: deb deb-src"
    else
        types_line="Types: deb"
    fi
    if [ -f /usr/share/keyrings/ubuntu-archive-keyring.gpg ]; then
        signed_by="Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg"
    fi
    sec_url=$(normalize_url "$(get_security_url "${SOURCE_NAME}")")
    local sec_prefix=""
    if security_commented; then
        sec_prefix="# "
    fi
    echo "# ${TARGET_FILE} 由 ${SCRIPT_NAME} 于 ${TIMESTAMP} 生成 (${SOURCE_NAME})"
    # 主源 stanza（清华默认不含生效的 security，security stanza 默认注释）
    echo "${types_line}"
    echo "URIs: ${base_url}"
    echo "Suites: ${CODENAME} ${CODENAME}-updates ${CODENAME}-backports"
    echo "Components: ${COMPONENTS}"
    [ -n "${signed_by}" ] && echo "${signed_by}"
    echo ""
    # security stanza
    echo "${sec_prefix}${types_line}"
    echo "${sec_prefix}URIs: ${sec_url}"
    echo "${sec_prefix}Suites: ${CODENAME}-security"
    echo "${sec_prefix}Components: ${COMPONENTS}"
    if [ -n "${signed_by}" ]; then
        echo "${sec_prefix}${signed_by}"
    fi
    echo ""
}

# 备份当前目标源文件（原文件保留，稍后被覆写）
backup_target_file() {
    if [ -f "${TARGET_FILE}" ]; then
        cp -a "${TARGET_FILE}" "${TARGET_FILE}.bak.${TIMESTAMP}"
        color "已备份当前源文件" 0
        echo "    ${TARGET_FILE} -> ${TARGET_FILE}.bak.${TIMESTAMP}"
    fi
}

# 停用另一格式的旧源文件（改名即备份），避免两份源同时生效
disable_extra_source_file() {
    if [ -n "${EXTRA_FILE}" ] && [ -f "${EXTRA_FILE}" ] && has_active_entries "${EXTRA_FILE}"; then
        mv "${EXTRA_FILE}" "${EXTRA_FILE}.bak.${TIMESTAMP}"
        color "已停用旧源文件" 0
        echo "    ${EXTRA_FILE} -> ${EXTRA_FILE}.bak.${TIMESTAMP}"
    fi
}

# 仅备份全部源文件，不做任何修改
backup_all_sources() {
    local f
    for f in "${TARGET_FILE}" ${EXTRA_FILE:+"${EXTRA_FILE}"}; do
        if [ -f "${f}" ]; then
            cp -a "${f}" "${f}.bak.${TIMESTAMP}"
            color "已备份: ${f##*/}" 0
            echo "    ${f} -> ${f}.bak.${TIMESTAMP}"
        fi
    done
}

# 切换到指定源并写入目标文件
switch_source() {
    local key="$1" base_url display
    base_url=$(normalize_url "$(get_source_url "${key}")")
    display=$(get_source_display "${key}")
    SOURCE_NAME="${key}"
    color "开始切换 APT 源 -> ${display}" 0
    backup_target_file
    disable_extra_source_file
    case "${TARGET_FORMAT}" in
        deb822)  generate_deb822 "${base_url}" > "${TARGET_FILE}" ;;
        classic) generate_classic "${base_url}" > "${TARGET_FILE}" ;;
    esac
    chmod 644 "${TARGET_FILE}"
    color "已写入 ${TARGET_FILE}，配置如下:" 0
    cat "${TARGET_FILE}"
    color "已切换到 ${display} (${base_url})" 0
}

# 执行 apt-get update 验证新源
# 输出完整透传到终端便于自行诊断；同时写入临时日志，失败时输出日志尾部
update_apt() {
    if [ "${SKIP_APT_UPDATE}" = "true" ]; then
        color "SKIP_APT_UPDATE=true，跳过 apt-get update" 2
        return 0
    fi
    local tmp rc
    tmp=$(mktemp /tmp/apt_update.XXXXXX)
    echo "正在执行 apt-get update (首次可能较慢, 完整日志: ${tmp})..."
    apt-get update 2>&1 | tee "${tmp}"
    rc="${PIPESTATUS[0]}"
    if [ "${rc}" -eq 0 ]; then
        color "apt-get update 成功，新源已生效" 0
        rm -f "${tmp}"
    else
        color "apt-get update 失败 (退出码 ${rc})，日志尾部如下:" 1
        tail -n 15 "${tmp}" | sed 's/^/    /'
        echo "完整日志已保留: ${tmp}"
        color "可执行 'sudo bash ${SCRIPT_NAME} restore' 恢复切换前的源" 2
        exit 1
    fi
}

# 恢复最近一次备份（sources.list / ubuntu.sources）
restore_latest() {
    local f bak restored=0
    for f in /etc/apt/sources.list /etc/apt/sources.list.d/ubuntu.sources; do
        bak=$(ls -1t "${f}".bak.* 2>/dev/null | head -n 1)
        if [ -n "${bak}" ]; then
            cp -a "${bak}" "${f}"
            color "已恢复: ${f##*/}" 0
            echo "    ${f} <- ${bak}"
            restored=1
        fi
    done
    if [ "${restored}" -eq 0 ]; then
        color "未找到任何备份文件，无需恢复" 2
        return 1
    fi
}

# 查看当前生效的源配置与备份列表
show_sources() {
    local f
    color "当前生效的 APT 源配置:" 0
    for f in /etc/apt/sources.list /etc/apt/sources.list.d/*; do
        [ -f "${f}" ] || continue
        case "${f}" in
            *.bak.*|*.save|*.distUpgrade|*.gz) continue ;;
        esac
        if has_active_entries "${f}"; then
            ${CYAN} "----- ${f} -----" ${END}
            cat "${f}"
            echo ""
        fi
    done
    echo "备份文件 (最近优先):"
    ls -1dt /etc/apt/sources.list.bak.* /etc/apt/sources.list.d/*.bak.* 2>/dev/null | head -n 20
    if [ "${PIPESTATUS[0]}" -ne 0 ]; then
        echo "  (无)"
    fi
}

# 交互确认；FORCE=true 时跳过
confirm() {
    if [ "${FORCE}" = "true" ]; then
        return 0
    fi
    local ans=""
    read -r -p "$1 [y/N]: " ans || return 1
    [[ "${ans}" =~ ^[Yy]([Ee][Ss])?$ ]]
}

# 自动选择源：依次探测 Nexus/中科大/清华/阿里，使用第一个可用源
auto_switch() {
    local s
    for s in nexus ustc tuna aliyun; do
        if test_source "$(normalize_url "$(get_source_url "${s}")")" "$(get_source_display "${s}")"; then
            switch_source "${s}"
            update_apt
            return 0
        fi
    done
    color "Nexus/中科大/清华/阿里 源均不可用，保持原配置不变" 1
    exit 1
}

# 测试全部源连通性
test_all() {
    local s ok=0 total=0
    for s in nexus ustc tuna aliyun; do
        total=$((total + 1))
        if test_source "$(normalize_url "$(get_source_url "${s}")")" "$(get_source_display "${s}")"; then
            ok=$((ok + 1))
        fi
        echo ""
    done
    if [ "${ok}" -eq "${total}" ]; then
        color "连通性测试完成: ${ok}/${total} 可用" 0
    elif [ "${ok}" -gt 0 ]; then
        color "连通性测试完成: ${ok}/${total} 可用" 2
    else
        color "连通性测试完成: ${ok}/${total} 可用" 1
    fi
}

# 交互菜单（无参数执行时）
interactive_menu() {
    echo "请选择要执行的操作:"
    echo "  1) 切换到 Nexus 私服源 (${NEXUS_URL})"
    echo "  2) 切换到中科大 USTC 源"
    echo "  3) 切换到清华 TUNA 源"
    echo "  4) 切换到阿里云源"
    echo "  5) 自动选择源 (优先 Nexus, 失败则依次尝试中科大/清华/阿里)"
    echo "  6) 测试各源连通性"
    echo "  7) 查看当前源配置"
    echo "  8) 恢复最近一次备份"
    echo "  0) 退出"
    local choice
    read -r -p "请输入 [0-8]: " choice || exit 1
    case "${choice}" in
        1) ACTION="nexus" ;;
        2) ACTION="ustc" ;;
        3) ACTION="tuna" ;;
        4) ACTION="aliyun" ;;
        5) ACTION="auto" ;;
        6) ACTION="test" ;;
        7) ACTION="show" ;;
        8) ACTION="restore" ;;
        0) exit 0 ;;
        *) color "无效输入: ${choice}" 1; exit 1 ;;
    esac
}

# 显示帮助
show_help() {
    echo "用法: sudo bash ${SCRIPT_NAME} [操作]"
    echo ""
    echo "说明: Ubuntu APT 源切换工具 (Nexus 私服/清华TUNA/阿里云)"
    echo "      自动通过 /etc/os-release 识别系统与版本代号，仅支持 Ubuntu"
    echo "      自动适配 classic sources.list 与 deb822 .sources 两种格式"
    echo "      不传参数时进入交互菜单"
    echo ""
    echo "操作:"
    echo "  nexus      切换到 Nexus 私服源"
    echo "  ustc       切换到中科大 USTC 源"
    echo "  tuna       切换到清华 TUNA 源"
    echo "  aliyun     切换到阿里云源"
    echo "  auto       自动选择: 依次探测 Nexus/中科大/清华/阿里, 使用第一个可用源"
    echo "  test       测试各源连通性"
    echo "  show       查看当前生效的源配置"
    echo "  backup     仅备份当前源文件, 不做修改"
    echo "  restore    恢复最近一次备份"
    echo "  -h,--help  显示帮助"
    echo ""
    echo "环境变量:"
    echo "  NEXUS_URL        Nexus 源地址, 默认 ${NEXUS_URL}"
    echo "  TUNA_URL         清华源地址, 默认 ${TUNA_URL}"
    echo "  ALIYUN_URL       阿里源地址, 默认 ${ALIYUN_URL}"
    echo "  USTC_URL         中科大源地址, 默认 ${USTC_URL}"
    echo "  SECURITY_MODE    security 套件走向: official=Ubuntu官方(默认,清华/中科大模板约定),"
    echo "                   mirror=跟随镜像站, 或直接给 URL"
    echo "  COMPONENTS       组件列表, 默认 '${COMPONENTS}'"
    echo "  ENABLE_DEB_SRC   是否生成 deb-src 行, 默认 true"
    echo "  SKIP_APT_UPDATE  切换后是否跳过 apt-get update, 默认 false"
    echo "  FORCE            跳过交互确认, 默认 false"
}

# 主函数
main() {
    echo "================================================================"
    echo "          Ubuntu APT 源切换工具 (Nexus / 中科大 / 清华 / 阿里)"
    echo "================================================================"
    echo ""

    ACTION="${1:-}"
    if [ -z "${ACTION}" ]; then
        interactive_menu
    fi

    case "${ACTION}" in
        nexus|tuna|aliyun|ustc)
            check_root
            detect_system
            decide_target
            if [ "${ACTION}" = "nexus" ] && ! test_source "$(normalize_url "$(get_source_url nexus)")" "$(get_source_display nexus)"; then
                if confirm "Nexus 源当前不可达，仍要强制切换吗"; then
                    color "将强制切换到 Nexus 源" 2
                else
                    color "已取消，未修改任何配置" 2
                    return 0
                fi
            fi
            switch_source "${ACTION}"
            update_apt
            ;;
        auto)
            check_root
            detect_system
            decide_target
            auto_switch
            ;;
        test)
            detect_system
            test_all
            ;;
        show)
            show_sources
            ;;
        backup)
            check_root
            decide_target
            backup_all_sources
            ;;
        restore)
            check_root
            if restore_latest; then
                update_apt
            fi
            ;;
        -h|--help|help)
            show_help
            ;;
        *)
            color "未知操作: ${ACTION}" 1
            show_help
            exit 1
            ;;
    esac

    echo ""
    echo "================================================================"
    color "脚本执行完成" 0
    echo "================================================================"
}

main "$@"
