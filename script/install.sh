#!/bin/bash

red='\033[0;31m'
green='\033[0;32m'
yellow='\033[0;33m'
plain='\033[0m'

# 恢复终端设置，避免子命令/异常中断后终端出现不换行、错位等显示异常
restore_tty() {
    if command -v stty >/dev/null 2>&1; then
        if [[ -t 0 ]]; then
            stty sane 2>/dev/null || true
        elif [[ -t 1 ]]; then
            stty sane < /dev/tty 2>/dev/null || true
        fi
    fi
}
restore_tty
trap restore_tty EXIT

cur_dir=$(pwd)

# check root
[[ $EUID -ne 0 ]] && echo -e "${red}错误：${plain} 必须使用root用户运行此脚本！\n" && exit 1

# check os
if [[ -f /etc/redhat-release ]]; then
    release="centos"
elif cat /etc/issue | grep -Eqi "alpine"; then
    release="alpine"
elif cat /etc/issue | grep -Eqi "debian"; then
    release="debian"
elif cat /etc/issue | grep -Eqi "ubuntu"; then
    release="ubuntu"
elif cat /etc/issue | grep -Eqi "centos|red hat|redhat|rocky|alma|oracle linux"; then
    release="centos"
elif cat /proc/version | grep -Eqi "debian"; then
    release="debian"
elif cat /proc/version | grep -Eqi "ubuntu"; then
    release="ubuntu"
elif cat /proc/version | grep -Eqi "centos|red hat|redhat|rocky|alma|oracle linux"; then
    release="centos"
elif cat /proc/version | grep -Eqi "arch"; then
    release="arch"
else
    restore_tty
    echo -e "${red}未检测到系统版本，请联系脚本作者！${plain}\n" && exit 1
fi

########################
# 参数解析
########################
VERSION_ARG=""
API_HOST_ARG=""
NODE_ID_ARG=""
API_KEY_ARG=""
PANEL_ARG=""
CODE_ARG=""

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --api-host)
                API_HOST_ARG="$2"; shift 2 ;;
            --node-id)
                NODE_ID_ARG="$2"; shift 2 ;;
            --api-key)
                API_KEY_ARG="$2"; shift 2 ;;
            --panel)
                PANEL_ARG="$2"; shift 2 ;;
            --code)
                CODE_ARG="$2"; shift 2 ;;
            -h|--help)
                echo "用法: $0 [版本号] [--api-host URL] [--node-id ID] [--api-key KEY]"
                echo "      $0 [版本号] --panel 面板地址 --code 接入码    （节点机模式，命令由 Gvboard 面板生成）"
                exit 0 ;;
            --*)
                echo "未知参数: $1"; exit 1 ;;
            *)
                # 兼容第一个位置参数作为版本号
                if [[ -z "$VERSION_ARG" ]]; then
                    VERSION_ARG="$1"; shift
                else
                    shift
                fi ;;
        esac
    done
    if [[ -n "$PANEL_ARG" || -n "$CODE_ARG" ]] && [[ -z "$PANEL_ARG" || -z "$CODE_ARG" ]]; then
        echo "--panel 与 --code 必须同时提供"; exit 1
    fi
}

arch=$(uname -m)

if [[ $arch == "x86_64" || $arch == "x64" || $arch == "amd64" ]]; then
    arch="64"
elif [[ $arch == "aarch64" || $arch == "arm64" ]]; then
    arch="arm64-v8a"
else
    restore_tty
    echo -e "${red}不支持的架构: ${arch}，仅支持 Linux amd64 / arm64${plain}"
    exit 1
fi

if [ "$(getconf WORD_BIT)" != '32' ] && [ "$(getconf LONG_BIT)" != '64' ] ; then
    echo "本软件不支持 32 位系统(x86)，请使用 64 位系统(x86_64)，如果检测有误，请联系作者"
    exit 2
fi

# os version
if [[ -f /etc/os-release ]]; then
    os_version=$(awk -F'[= ."]' '/VERSION_ID/{print $3}' /etc/os-release)
fi
if [[ -z "$os_version" && -f /etc/lsb-release ]]; then
    os_version=$(awk -F'[= ."]+' '/DISTRIB_RELEASE/{print $2}' /etc/lsb-release)
fi

if [[ x"${release}" == x"centos" ]]; then
    if [[ ${os_version} -le 6 ]]; then
        restore_tty
        echo -e "${red}请使用 CentOS 7 或更高版本的系统！${plain}\n" && exit 1
    fi
    if [[ ${os_version} -eq 7 ]]; then
        restore_tty
        echo -e "${red}注意： CentOS 7 无法使用hysteria1/2协议！${plain}\n"
    fi
elif [[ x"${release}" == x"ubuntu" ]]; then
    if [[ ${os_version} -lt 16 ]]; then
        restore_tty
        echo -e "${red}请使用 Ubuntu 16 或更高版本的系统！${plain}\n" && exit 1
    fi
elif [[ x"${release}" == x"debian" ]]; then
    if [[ ${os_version} -lt 8 ]]; then
        restore_tty
        echo -e "${red}请使用 Debian 8 或更高版本的系统！${plain}\n" && exit 1
    fi
fi

install_base() {
    # 多源依赖安装：保持原有依赖顺序；并发探测可用镜像，按顺序自动回退
    local PROBED_MIRRORS=()
    local APT_STATE_DIR=""
    local APT_CANDIDATES=()
    local APT_SELECTED=""
    local APT_CODENAME=""
    local YUM_TMP=""
    local YUM_CANDIDATES=()
    local YUM_SELECTED=""
    local YUM_PATH_PREFIX=""
    local APK_CANDIDATES=()
    local APK_SELECTED=""
    local APK_BRANCH=""
    local PACMAN_SYNCED=0
    local PACMAN_ORIG=""

    cleanup_dep_tmp() {
        [[ -n "$APT_STATE_DIR" && -d "$APT_STATE_DIR" ]] && rm -rf "$APT_STATE_DIR"
        [[ -n "$YUM_TMP" && -d "$YUM_TMP" ]] && rm -rf "$YUM_TMP"
    }
    trap 'cleanup_dep_tmp; restore_tty' EXIT

    now_ms() {
        if [[ -n "${EPOCHREALTIME:-}" ]]; then
            local t="${EPOCHREALTIME/,/.}"
            local sec="${t%.*}" frac="${t#*.}"
            frac="${frac}000"
            echo $(( 10#${sec} * 1000 + 10#${frac:0:3} ))
        else
            local ns
            ns=$(date +%s%N 2>/dev/null)
            if [[ "$ns" =~ ^[0-9]+$ ]]; then
                echo $(( ns / 1000000 ))
            else
                echo $(( $(date +%s) * 1000 ))
            fi
        fi
    }

    probe_http_speed() {
        local url="$1" path="$2"
        local host="${url#http://}"; host="${host#https://}"; host="${host%%/*}"
        local tmpf start end bytes
        tmpf=$(mktemp)
        start=$(now_ms)
        if timeout 4 bash -c "exec 3<>/dev/tcp/${host}/80 || exit 1; printf 'GET %s HTTP/1.0\r\nHost: %s\r\nConnection: close\r\n\r\n' '$path' '$host' >&3; cat <&3 > '$tmpf'" >/dev/null 2>&1; then
            end=$(now_ms)
            bytes=$(wc -c < "$tmpf" 2>/dev/null || echo 0)
            if [[ "$bytes" -gt 2000 ]]; then
                echo $(( end - start ))
            fi
        fi
        rm -f "$tmpf"
    }

    probe_mirror_entries() {
        local tmpd n=0 entry url rest path meta ms
        tmpd=$(mktemp -d)
        for entry in "$@"; do
            url="${entry%%|*}"
            rest="${entry#*|}"
            path="${rest%%|*}"
            meta="${rest#*|}"
            ( ms=$(probe_http_speed "$url" "$path"); [[ -n "$ms" ]] && echo "${ms}|${url}|${meta}" > "${tmpd}/${n}.res" ) &
            n=$((n + 1))
        done
        wait
        PROBED_MIRRORS=()
        if compgen -G "${tmpd}/*.res" >/dev/null; then
            while IFS='|' read -r ms url meta; do
                PROBED_MIRRORS+=("${url}|${meta}")
            done < <(cat "${tmpd}"/*.res | sort -t'|' -k1,1n)
        fi
        rm -rf "$tmpd"
    }

    apt_codename() {
        local cn=""
        if [[ -r /etc/os-release ]]; then
            cn=$(. /etc/os-release 2>/dev/null; echo "${VERSION_CODENAME:-${UBUNTU_CODENAME:-}}")
        fi
        if [[ -z "$cn" && -r /etc/lsb-release ]]; then
            cn=$(. /etc/lsb-release 2>/dev/null; echo "${DISTRIB_CODENAME:-}")
        fi
        if [[ -z "$cn" ]]; then
            cn=$(lsb_release -sc 2>/dev/null || true)
        fi
        echo "$cn"
    }

    apt_write_sources() {
        local base="$1" distro="$2" cn="$3" file="$4"
        : > "$file"
        if [[ "$distro" == "debian" ]]; then
            echo "deb ${base}/debian ${cn} main" >> "$file"
        else
            echo "deb ${base}/ubuntu ${cn} main universe" >> "$file"
        fi
    }

    apt_run() {
        local base="$1"; shift
        local packages=("$@")
        local cn="$APT_CODENAME"
        [[ -z "$cn" ]] && cn=$(apt_codename)
        [[ -z "$cn" ]] && return 1
        if [[ -z "$APT_STATE_DIR" ]]; then
            APT_STATE_DIR=$(mktemp -d)
        fi
        mkdir -p "$APT_STATE_DIR/lists/partial"
        local src="$APT_STATE_DIR/sources.list"
        apt_write_sources "$base" "${release}" "$cn" "$src"
        local opts=(
            -o "Dir::State::lists=$APT_STATE_DIR/lists"
            -o "Dir::Etc::sourcelist=$src"
            -o "Dir::Etc::sourceparts=-"
            -o "APT::Get::List-Cleanup=0"
            -o "Acquire::Languages=none"
            -o "Acquire::http::Timeout=8"
            -o "Acquire::https::Timeout=8"
            -o "Acquire::Retries=0"
            -o "Acquire::ForceIPv4=true"
        )
        # 同一个源已更新过索引时直接安装，避免重复 update
        if [[ "$base" == "$APT_SELECTED" && -f "$APT_STATE_DIR/ready" ]]; then
            DEBIAN_FRONTEND=noninteractive timeout 60 apt-get "${opts[@]}" install -y --no-install-recommends "${packages[@]}" >/dev/null 2>&1 && return 0
        fi
        rm -rf "$APT_STATE_DIR/lists"; mkdir -p "$APT_STATE_DIR/lists/partial"
        rm -f "$APT_STATE_DIR/ready"
        timeout 35 apt-get "${opts[@]}" update -qq >/dev/null 2>&1 || return 1
        : > "$APT_STATE_DIR/ready"
        DEBIAN_FRONTEND=noninteractive timeout 60 apt-get "${opts[@]}" install -y --no-install-recommends "${packages[@]}" >/dev/null 2>&1
    }

    need_install_apt() {
        local packages=("$@")
        local missing=()
        local p installed_list
        installed_list=$(dpkg-query -W -f='${Status}\t${Package}\n' 2>/dev/null | awk -F'\t' '$1=="install ok installed"{print $2}' | sort)
        for p in "${packages[@]}"; do
            if ! grep -qx "$p" <<< "$installed_list"; then
                missing+=("$p")
            fi
        done
        if [[ ${#missing[@]} -gt 0 ]]; then
            echo "安装缺失的包: ${missing[*]}"
            if [[ ${#APT_CANDIDATES[@]} -eq 0 ]]; then
                APT_CODENAME=$(apt_codename)
                local mirrors entries entry mpath
                if [[ "${release}" == "debian" ]]; then
                    mirrors=(http://mirrors.aliyun.com http://mirrors.tuna.tsinghua.edu.cn http://mirrors.ustc.edu.cn http://repo.huaweicloud.com http://mirrors.cloud.tencent.com http://deb.debian.org)
                    mpath="/debian/dists/${APT_CODENAME}/InRelease"
                else
                    mirrors=(http://mirrors.aliyun.com http://mirrors.tuna.tsinghua.edu.cn http://mirrors.ustc.edu.cn http://repo.huaweicloud.com http://mirrors.cloud.tencent.com http://archive.ubuntu.com)
                    mpath="/ubuntu/dists/${APT_CODENAME}/InRelease"
                fi
                entries=()
                for entry in "${mirrors[@]}"; do
                    entries+=("${entry}|${mpath}|")
                done
                probe_mirror_entries "${entries[@]}"
                APT_CANDIDATES=()
                for entry in "${PROBED_MIRRORS[@]}"; do
                    APT_CANDIDATES+=("${entry%%|*}")
                done
                [[ ${#APT_CANDIDATES[@]} -eq 0 ]] && APT_CANDIDATES=("${mirrors[@]}")
            fi
            local base ok=0
            for base in "${APT_CANDIDATES[@]}"; do
                if apt_run "$base" "${missing[@]}"; then
                    APT_SELECTED="$base"
                    echo "已使用软件源: $base"
                    ok=1
                    break
                fi
            done
            if [[ $ok -eq 0 ]]; then
                restore_tty
                echo -e "${red}依赖安装失败：请检查网络或手动安装 ${missing[*]}${plain}"
                return 1
            fi
        fi
        return 0
    }

    yum_write_repos() {
        local base="$1" prefix="$2" ver="$3" arch="$4" dir="$5"
        mkdir -p "$dir"
        : > "$dir/v2node.repo"
        if [[ "$ver" == "7" ]]; then
            cat >> "$dir/v2node.repo" <<REPO
[base]
name=V2node Base
baseurl=${base}/${prefix}/${ver}/os/${arch}/
enabled=1
gpgcheck=0
[updates]
name=V2node Updates
baseurl=${base}/${prefix}/${ver}/updates/${arch}/
enabled=1
gpgcheck=0
[extras]
name=V2node Extras
baseurl=${base}/${prefix}/${ver}/extras/${arch}/
enabled=1
gpgcheck=0
REPO
        else
            cat >> "$dir/v2node.repo" <<REPO
[baseos]
name=V2node BaseOS
baseurl=${base}/${prefix}/${ver}/BaseOS/${arch}/
enabled=1
gpgcheck=0
[appstream]
name=V2node AppStream
baseurl=${base}/${prefix}/${ver}/AppStream/${arch}/
enabled=1
gpgcheck=0
[extras]
name=V2node Extras
baseurl=${base}/${prefix}/${ver}/extras/${arch}/
enabled=1
gpgcheck=0
[epel]
name=V2node EPEL
baseurl=${base}/epel/${ver}/Everything/${arch}/
enabled=1
gpgcheck=0
REPO
        fi
    }

    yum_run() {
        local base="$1"; shift
        local packages=("$@")
        local ver="${os_version%%.*}" arch
        arch=$(uname -m)
        [[ -z "$ver" ]] && ver=8
        local yum_cmd; yum_cmd=$(command -v dnf || command -v yum || true)
        [[ -z "$yum_cmd" ]] && return 1
        [[ -z "$YUM_TMP" ]] && YUM_TMP=$(mktemp -d)
        local dir="$YUM_TMP/repos_$(echo "$base$ver" | md5sum | cut -c1-8)"
        yum_write_repos "$base" "$YUM_PATH_PREFIX" "$ver" "$arch" "$dir"
        mkdir -p "$YUM_TMP/cache"
        timeout 45 "$yum_cmd" --setopt=reposdir="$dir" --setopt=cachedir="$YUM_TMP/cache" --setopt=metadata_expire=1h -y install "${packages[@]}" >/dev/null 2>&1
    }

    need_install_yum() {
        local packages=("$@")
        local missing=()
        local p installed_list
        installed_list=$(rpm -qa --qf '%{NAME}\n' 2>/dev/null | sort)
        for p in "${packages[@]}"; do
            if ! grep -qx "$p" <<< "$installed_list"; then
                missing+=("$p")
            fi
        done
        if [[ ${#missing[@]} -gt 0 ]]; then
            echo "安装缺失的包: ${missing[*]}"
            local id="centos"
            if [[ -r /etc/os-release ]]; then
                id=$(. /etc/os-release 2>/dev/null; echo "${ID:-centos}")
            fi
            case "$id" in
                centos) YUM_PATH_PREFIX="centos" ;;
                rocky) YUM_PATH_PREFIX="rocky" ;;
                almalinux) YUM_PATH_PREFIX="almalinux" ;;
                *) YUM_PATH_PREFIX="centos" ;;
            esac
            if [[ ${#YUM_CANDIDATES[@]} -eq 0 ]]; then
                local raw=() entries=() entry ver path arch base prefix
                if [[ "$id" == "rocky" ]]; then
                    raw=("http://mirrors.aliyun.com|rockylinux" "http://mirrors.tuna.tsinghua.edu.cn|rocky" "http://mirrors.ustc.edu.cn|rockylinux" "http://repo.huaweicloud.com|rockylinux")
                elif [[ "$id" == "almalinux" ]]; then
                    raw=("http://mirrors.aliyun.com|almalinux" "http://mirrors.tuna.tsinghua.edu.cn|almalinux" "http://mirrors.ustc.edu.cn|almalinux" "http://repo.huaweicloud.com|almalinux")
                else
                    raw=("http://mirrors.aliyun.com|centos" "http://mirrors.tuna.tsinghua.edu.cn|centos" "http://mirrors.ustc.edu.cn|centos" "http://repo.huaweicloud.com|centos")
                fi
                ver="${os_version%%.*}"; [[ -z "$ver" ]] && ver=8
                arch=$(uname -m)
                entries=()
                for entry in "${raw[@]}"; do
                    base="${entry%%|*}"; prefix="${entry##*|}"
                    if [[ "$ver" == "7" ]]; then
                        path="/${prefix}/${ver}/os/${arch}/repodata/repomd.xml"
                    else
                        path="/${prefix}/${ver}/BaseOS/${arch}/repodata/repomd.xml"
                    fi
                    entries+=("${base}|${path}|${prefix}")
                done
                probe_mirror_entries "${entries[@]}"
                YUM_CANDIDATES=()
                for entry in "${PROBED_MIRRORS[@]}"; do
                    YUM_CANDIDATES+=("${entry}")
                done
                [[ ${#YUM_CANDIDATES[@]} -eq 0 ]] && YUM_CANDIDATES=("${raw[@]}")
            fi
            local entry base prefix ok=0
            for entry in "${YUM_CANDIDATES[@]}"; do
                base="${entry%%|*}"; prefix="${entry##*|}"
                YUM_PATH_PREFIX="$prefix"
                if yum_run "$base" "${missing[@]}"; then
                    YUM_SELECTED="$base"
                    echo "已使用软件源: $base"
                    ok=1
                    break
                fi
            done
            if [[ $ok -eq 0 ]]; then
                restore_tty
                echo -e "${red}依赖安装失败：请检查网络或手动安装 ${missing[*]}${plain}"
                return 1
            fi
        fi
        return 0
    }

    apk_branch() {
        local v=""
        [[ -r /etc/alpine-release ]] && v=$(cat /etc/alpine-release)
        if [[ "$v" =~ ^([0-9]+\.[0-9]+) ]]; then
            echo "v${BASH_REMATCH[1]}"
        else
            echo "edge"
        fi
    }

    apk_run() {
        local base="$1"; shift
        local packages=("$@")
        [[ -z "$APK_BRANCH" ]] && APK_BRANCH=$(apk_branch)
        timeout 35 apk add --no-cache --repository "${base}/alpine/${APK_BRANCH}/main" --repository "${base}/alpine/${APK_BRANCH}/community" "${packages[@]}" >/dev/null 2>&1
    }

    need_install_apk() {
        local packages=("$@")
        local missing=()
        local p installed_list
        installed_list=$(apk info 2>/dev/null | sort)
        for p in "${packages[@]}"; do
            if ! grep -qx "$p" <<< "$installed_list"; then
                missing+=("$p")
            fi
        done
        if [[ ${#missing[@]} -gt 0 ]]; then
            echo "安装缺失的包: ${missing[*]}"
            if [[ ${#APK_CANDIDATES[@]} -eq 0 ]]; then
                local mirrors=(http://mirrors.aliyun.com http://mirrors.tuna.tsinghua.edu.cn http://mirrors.ustc.edu.cn http://repo.huaweicloud.com http://mirrors.cloud.tencent.com http://dl-cdn.alpinelinux.org)
                local entries=() entry mpath
                APK_BRANCH=$(apk_branch)
                mpath="/alpine/${APK_BRANCH}/main/$(uname -m)/APKINDEX.tar.gz"
                entries=()
                for entry in "${mirrors[@]}"; do
                    entries+=("${entry}|${mpath}|")
                done
                probe_mirror_entries "${entries[@]}"
                APK_CANDIDATES=()
                for entry in "${PROBED_MIRRORS[@]}"; do
                    APK_CANDIDATES+=("${entry%%|*}")
                done
                [[ ${#APK_CANDIDATES[@]} -eq 0 ]] && APK_CANDIDATES=("${mirrors[@]}")
            fi
            local base ok=0
            for base in "${APK_CANDIDATES[@]}"; do
                if apk_run "$base" "${missing[@]}"; then
                    APK_SELECTED="$base"
                    echo "已使用软件源: $base"
                    ok=1
                    break
                fi
            done
            if [[ $ok -eq 0 ]]; then
                restore_tty
                echo -e "${red}依赖安装失败：请检查网络或手动安装 ${missing[*]}${plain}"
                return 1
            fi
        fi
        return 0
    }

    need_install_pacman() {
        local packages=("$@")
        local missing=()
        local p
        for p in "${packages[@]}"; do
            if ! pacman -Q "$p" >/dev/null 2>&1; then
                missing+=("$p")
            fi
        done
        if [[ ${#missing[@]} -gt 0 ]]; then
            echo "安装缺失的包: ${missing[*]}"
            local mirrors=(http://mirrors.aliyun.com http://mirrors.tuna.tsinghua.edu.cn http://mirrors.ustc.edu.cn http://repo.huaweicloud.com)
            local entries=() entry mpath candidates=()
            mpath="/archlinux/core/os/$(uname -m)/core.db"
            for entry in "${mirrors[@]}"; do
                entries+=("${entry}|${mpath}|")
            done
            probe_mirror_entries "${entries[@]}"
            for entry in "${PROBED_MIRRORS[@]}"; do
                candidates+=("${entry%%|*}")
            done
            [[ ${#candidates[@]} -eq 0 ]] && candidates=("${mirrors[@]}")
            if [[ -z "$YUM_TMP" ]]; then YUM_TMP=$(mktemp -d); fi
            if [[ -z "$PACMAN_ORIG" && -f /etc/pacman.d/mirrorlist ]]; then
                PACMAN_ORIG="$YUM_TMP/mirrorlist.orig"
                cp /etc/pacman.d/mirrorlist "$PACMAN_ORIG" 2>/dev/null || true
            fi
            local base ok=0
            for base in "${candidates[@]}"; do
                if [[ -n "$PACMAN_ORIG" && -f "$PACMAN_ORIG" ]]; then
                    mkdir -p /etc/pacman.d
                    cat > /etc/pacman.d/mirrorlist <<MIRROR
Server = ${base}/archlinux/\$repo/os/\$arch
MIRROR
                fi
                if [[ $PACMAN_SYNCED -eq 0 ]]; then
                    timeout 35 pacman -Sy --noconfirm >/dev/null 2>&1 || { continue; }
                    PACMAN_SYNCED=1
                fi
                if timeout 60 pacman -S --noconfirm --needed "${missing[@]}" >/dev/null 2>&1; then
                    echo "已使用软件源: $base"
                    ok=1
                    break
                fi
            done
            if [[ $ok -eq 0 && -n "$PACMAN_ORIG" && -f "$PACMAN_ORIG" ]]; then
                cp "$PACMAN_ORIG" /etc/pacman.d/mirrorlist 2>/dev/null || true
            fi
            if [[ $ok -eq 0 ]]; then
                restore_tty
                echo -e "${red}依赖安装失败：请检查网络或手动安装 ${missing[*]}${plain}"
                return 1
            fi
        fi
        return 0
    }

    # 原依赖顺序安装（与之前保持一致）
    if [[ x"${release}" == x"centos" ]]; then
        if ! rpm -q epel-release >/dev/null 2>&1; then
            echo "安装 EPEL 源..."
            need_install_yum epel-release >/dev/null 2>&1 || true
        fi
        need_install_yum wget curl unzip tar cronie socat ca-certificates pv
        update-ca-trust force-enable >/dev/null 2>&1 || true
        need_install_yum certbot >/dev/null 2>&1 || true
    elif [[ x"${release}" == x"alpine" ]]; then
        need_install_apk wget curl unzip tar socat ca-certificates pv
        update-ca-certificates >/dev/null 2>&1 || true
        need_install_apk certbot >/dev/null 2>&1 || true
    elif [[ x"${release}" == x"debian" ]]; then
        need_install_apt wget curl unzip tar cron socat ca-certificates pv
        update-ca-certificates >/dev/null 2>&1 || true
        need_install_apt certbot >/dev/null 2>&1 || true
    elif [[ x"${release}" == x"ubuntu" ]]; then
        need_install_apt wget curl unzip tar cron socat ca-certificates pv
        update-ca-certificates >/dev/null 2>&1 || true
        need_install_apt certbot >/dev/null 2>&1 || true
    elif [[ x"${release}" == x"arch" ]]; then
        need_install_pacman wget curl unzip tar cronie socat ca-certificates pv
        need_install_pacman certbot >/dev/null 2>&1 || true
    fi
}

# 0: running, 1: not running, 2: not installed
check_status() {
    if [[ ! -f /usr/local/v2node/v2node ]]; then
        return 2
    fi
    if [[ x"${release}" == x"alpine" ]]; then
        temp=$(service v2node status | awk '{print $3}')
        if [[ x"${temp}" == x"started" ]]; then
            return 0
        else
            return 1
        fi
    else
        temp=$(systemctl status v2node | grep Active | awk '{print $3}' | cut -d "(" -f2 | cut -d ")" -f1)
        if [[ x"${temp}" == x"running" ]]; then
            return 0
        else
            return 1
        fi
    fi
}

generate_v2node_config() {
        local api_host="$1"
        local node_id="$2"
        local api_key="$3"

        mkdir -p /etc/v2node >/dev/null 2>&1
        cat > /etc/v2node/config.json <<EOF
{
    "Log": {
        "Level": "warning",
        "Output": "",
        "Access": "none"
    },
    "Nodes": [
        {
            "ApiHost": "${api_host}",
            "NodeID": ${node_id},
            "ApiKey": "${api_key}",
            "Timeout": 15
        }
    ]
}
EOF
        restore_tty
        echo -e "${green}V2node 配置文件生成完成,正在重新启动服务${plain}"
        if [[ x"${release}" == x"alpine" ]]; then
            service v2node restart
        else
            systemctl restart v2node
        fi
        sleep 2
        check_status
        echo -e ""
        if [[ $? == 0 ]]; then
            restore_tty
            echo -e "${green}v2node 重启成功${plain}"
        else
            restore_tty
            echo -e "${red}v2node 可能启动失败，请使用 v2node log 查看日志信息${plain}"
        fi
}

install_v2node() {
    local version_param="$1"
    if [[ -e /usr/local/v2node/ ]]; then
        rm -rf /usr/local/v2node/
    fi

    mkdir /usr/local/v2node/ -p
    cd /usr/local/v2node/

    if  [[ -z "$version_param" ]] ; then
        last_version="最新版"
        restore_tty
        echo -e "${green}开始从复刻仓库下载最新 v2node (Linux ${arch})...${plain}"
        url="https://github.com/ati776/v2node/releases/latest/download/v2node-linux-${arch}.zip"
        if ! curl -fsSL --retry 2 --connect-timeout 10 --max-time 300 "$url" -o /usr/local/v2node/v2node-linux.zip; then
            restore_tty
            echo -e "${red}下载 v2node 失败，请确保你的服务器能够访问复刻仓库 GitHub Release${plain}"
            exit 1
        fi
    else
        last_version="v${version_param#v}"
        url="https://github.com/ati776/v2node/releases/download/${last_version}/v2node-linux-${arch}.zip"
        if ! curl -fsSL --retry 2 --connect-timeout 10 --max-time 300 "$url" -o /usr/local/v2node/v2node-linux.zip; then
            restore_tty
            echo -e "${red}下载 v2node ${last_version} 失败，请确保此版本存在于复刻仓库${plain}"
            exit 1
        fi
    fi

    unzip v2node-linux.zip
    rm v2node-linux.zip -f
    chmod +x v2node
    installed_version=$(./v2node version 2>/dev/null | head -n 1 | awk '{print $2}')
    [[ -n "$installed_version" ]] && last_version="$installed_version"
    mkdir /etc/v2node/ -p
    cp geoip.dat /etc/v2node/
    cp geosite.dat /etc/v2node/
    if [[ x"${release}" == x"alpine" ]]; then
        rm /etc/init.d/v2node -f
        cat <<EOF > /etc/init.d/v2node
#!/sbin/openrc-run

name="v2node"
description="v2node"

command="/usr/local/v2node/v2node"
command_args="server"
command_user="root"

# 进程崩溃后由 OpenRC supervise-daemon 自动拉起（无限重试，延迟 3 秒）
supervisor="supervise-daemon"
respawn_delay_seconds=3
respawn_max=0

depend() {
        need net
}
EOF
        chmod +x /etc/init.d/v2node
        rc-update add v2node default
        restore_tty
        echo -e "${green}v2node ${last_version}${plain} 安装完成，已设置开机自启"
    else
        rm /etc/systemd/system/v2node.service -f
        cat <<EOF > /etc/systemd/system/v2node.service
[Unit]
Description=v2node Service
After=network-online.target nss-lookup.target
Wants=network-online.target
# 崩溃后不限制重启次数，避免连续崩溃触发 systemd 启动频率限制而停止拉起
StartLimitIntervalSec=0
StartLimitBurst=0

[Service]
User=root
Group=root
Type=simple
LimitAS=infinity
LimitRSS=infinity
LimitCORE=infinity
LimitNOFILE=999999
WorkingDirectory=/usr/local/v2node/
ExecStart=/usr/local/v2node/v2node server
# 进程崩溃/异常退出后 3 秒自动重启
Restart=always
RestartSec=3
TimeoutStartSec=30
TimeoutStopSec=15
KillMode=mixed
OOMScoreAdjust=-500

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        systemctl stop v2node
        systemctl enable v2node
        restore_tty
        echo -e "${green}v2node ${last_version}${plain} 安装完成，已设置开机自启"
    fi

    if [[ -n "$PANEL_ARG" ]]; then
        # 节点机模式：用接入码换取本机凭据（/etc/v2node/machines/，每个面板一份），节点配置由面板下发；
        # 同一面板替换原凭据，其它面板的凭据保留，/etc/v2node/config.json 中的节点同时运行
        if ! /usr/local/v2node/v2node enroll --panel "$PANEL_ARG" --code "$CODE_ARG"; then
            restore_tty
            echo -e "${red}接入面板失败，请在面板重新生成安装命令后再试${plain}"
            exit 1
        fi
        if [[ x"${release}" == x"alpine" ]]; then
            service v2node restart
        else
            systemctl restart v2node
        fi
        sleep 2
        check_status
        if [[ $? == 0 ]]; then
            restore_tty
            echo -e "${green}v2node 已以节点机模式启动，节点配置由面板下发（已接入的其它面板保持不变，v2node unenroll 可查看或移除）${plain}"
        else
            restore_tty
            echo -e "${red}v2node 可能启动失败，请使用 v2node log 查看日志信息${plain}"
        fi
        first_install=false
    elif [[ ! -f /etc/v2node/config.json ]]; then
        # 如果通过 CLI 传入了完整参数，则直接生成配置并跳过交互
        if [[ -n "$API_HOST_ARG" && -n "$NODE_ID_ARG" && -n "$API_KEY_ARG" ]]; then
            generate_v2node_config "$API_HOST_ARG" "$NODE_ID_ARG" "$API_KEY_ARG"
            restore_tty
            echo -e "${green}已根据参数生成 /etc/v2node/config.json${plain}"
            first_install=false
        else
            cp config.json /etc/v2node/
            first_install=true
        fi
    else
        if [[ x"${release}" == x"alpine" ]]; then
            service v2node start
        else
            systemctl start v2node
        fi
        sleep 2
        check_status
        echo -e ""
        if [[ $? == 0 ]]; then
            restore_tty
            echo -e "${green}v2node 重启成功${plain}"
        else
            restore_tty
            echo -e "${red}v2node 可能启动失败，请使用 v2node log 查看日志信息${plain}"
        fi
        first_install=false
    fi


    if ! curl -fsSL --connect-timeout 5 --max-time 15 "https://raw.githubusercontent.com/ati776/v2node/gvboard/script/v2node.sh" -o /usr/bin/v2node || [[ ! -s /usr/bin/v2node ]]; then
        restore_tty
        echo -e "${red}下载管理脚本 v2node.sh 失败（仅从复刻仓库下载）${plain}"
        exit 1
    fi
    chmod +x /usr/bin/v2node

    cd $cur_dir
    rm -f install.sh
    restore_tty
    echo "------------------------------------------"
    echo -e "管理脚本使用方法: "
    echo "------------------------------------------"
    echo "v2node              - 显示管理菜单 (功能更多)"
    echo "v2node start        - 启动 v2node"
    echo "v2node stop         - 停止 v2node"
    echo "v2node restart      - 重启 v2node"
    echo "v2node status       - 查看 v2node 状态"
    echo "v2node enable       - 设置 v2node 开机自启"
    echo "v2node disable      - 取消 v2node 开机自启"
    echo "v2node log          - 查看 v2node 日志"
    echo "v2node generate     - 生成 v2node 配置文件"
    echo "v2node update       - 更新 v2node"
    echo "v2node update x.x.x - 更新 v2node 指定版本"
    echo "v2node install      - 安装 v2node"
    echo "v2node uninstall    - 卸载 v2node"
    echo "v2node version      - 查看 v2node 版本"
    echo "------------------------------------------"

    if [[ $first_install == true ]]; then
        read -rp "检测到你为第一次安装 v2node，是否自动生成 /etc/v2node/config.json？(y/n): " if_generate
        if [[ "$if_generate" =~ ^[Yy]$ ]]; then
            # 交互式收集参数，提供示例默认值
            read -rp "面板API地址[格式: https://example.com/]: " api_host
            api_host=${api_host:-https://example.com/}
            read -rp "节点ID: " node_id
            node_id=${node_id:-1}
            read -rp "节点通讯密钥: " api_key

            # 生成配置文件（覆盖可能从包中复制的模板）
            generate_v2node_config "$api_host" "$node_id" "$api_key"
        else
            echo "${green}已跳过自动生成配置。如需后续生成，可执行: v2node generate${plain}"
        fi
    fi
}

parse_args "$@"
restore_tty
echo -e "${green}开始安装${plain}"
install_base
restore_tty
install_v2node "$VERSION_ARG"
