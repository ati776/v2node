#!/bin/bash

red='\033[0;31m'
green='\033[0;32m'
yellow='\033[0;33m'
plain='\033[0m'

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
        echo -e "${red}请使用 CentOS 7 或更高版本的系统！${plain}\n" && exit 1
    fi
    if [[ ${os_version} -eq 7 ]]; then
        echo -e "${red}注意： CentOS 7 无法使用hysteria1/2协议！${plain}\n"
    fi
elif [[ x"${release}" == x"ubuntu" ]]; then
    if [[ ${os_version} -lt 16 ]]; then
        echo -e "${red}请使用 Ubuntu 16 或更高版本的系统！${plain}\n" && exit 1
    fi
elif [[ x"${release}" == x"debian" ]]; then
    if [[ ${os_version} -lt 8 ]]; then
        echo -e "${red}请使用 Debian 8 或更高版本的系统！${plain}\n" && exit 1
    fi
fi

install_base() {
    # 优化版本：批量检查和安装包，并支持多个镜像源回退
    probe_reachable_mirrors() {
        local out_file="$1"
        shift
        : > "$out_file"
        local entry scheme rest host port
        for entry in "$@"; do
            scheme="${entry%%://*}"
            rest="${entry#*://}"
            host="${rest%%/*}"
            port=80
            [[ "$scheme" == "https" ]] && port=443
            (
                if timeout 2 bash -c "exec 3<>/dev/tcp/${host}/${port}" 2>/dev/null; then
                    echo "$entry" >> "$out_file"
                fi
            ) &
        done
        wait
    }

    apt_installed_list() {
        dpkg-query -W -f='${Package}\n' 2>/dev/null | sort
    }

    apt_missing_packages() {
        local installed_list
        installed_list=$(apt_installed_list)
        local p
        for p in "$@"; do
            echo "$installed_list" | grep -q "^${p}$" || echo "$p"
        done
    }

    apt_try_mirror() {
        local mirror="$1"
        local codename="$2"
        local tmp_list="$3"
        shift 3
        local packages=("$@")
        local tmp_lists="${tmp_list}.lists"
        local apt_opts=(
            -o "Dir::Etc::sourcelist=${tmp_list}"
            -o "Dir::Etc::sourceparts=-"
            -o "Dir::State::lists=${tmp_lists}"
            -o "APT::Get::List-Cleanup=0"
            -o "Acquire::http::Timeout=8"
            -o "Acquire::https::Timeout=8"
            -o "Acquire::Retries=0"
            -o "Acquire::Languages=none"
            -o "Acquire::ForceIPv4=true"
        )
        mkdir -p "${tmp_lists}/partial"
        : > "$tmp_list"
        if [[ x"${release}" == x"ubuntu" ]]; then
            cat >> "$tmp_list" <<EOF
deb ${mirror}/ubuntu ${codename} main universe
deb ${mirror}/ubuntu ${codename}-updates main universe
deb ${mirror}/ubuntu ${codename}-security main universe
EOF
        else
            cat >> "$tmp_list" <<EOF
deb ${mirror}/debian ${codename} main
deb ${mirror}/debian-security ${codename}-security main
EOF
        fi
        if timeout 45 apt-get "${apt_opts[@]}" update -y >/dev/null 2>&1 && \
           timeout 60 env DEBIAN_FRONTEND=noninteractive apt-get "${apt_opts[@]}" install -y --no-install-recommends "${packages[@]}" >/dev/null 2>&1; then
            rm -rf "$tmp_lists"
            return 0
        fi
        rm -rf "$tmp_lists"
        return 1
    }

    need_install_apt() {
        local packages=("$@")
        local missing=()
        mapfile -t missing < <(apt_missing_packages "${packages[@]}")
        if [[ ${#missing[@]} -eq 0 ]]; then
            return 0
        fi

        echo "安装缺失的包: ${missing[*]}"

        # 1) 先用系统已有源和缓存直接安装，通常几秒内完成
        echo "尝试直接使用系统现有 APT 源安装..."
        if timeout 12 env DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::http::Timeout=5 -o Acquire::https::Timeout=5 -o Acquire::Retries=0 -o Acquire::ForceIPv4=true install -y --no-install-recommends "${missing[@]}" >/dev/null 2>&1; then
            mapfile -t missing < <(apt_missing_packages "${packages[@]}")
            if [[ ${#missing[@]} -eq 0 ]]; then
                return 0
            fi
        fi

        local codename=""
        if [[ -f /etc/os-release ]]; then
            codename=$(. /etc/os-release 2>/dev/null; echo "${VERSION_CODENAME:-${UBUNTU_CODENAME:-}}")
        fi
        if [[ -z "$codename" && -f /etc/lsb-release ]]; then
            codename=$(awk -F= '/DISTRIB_CODENAME/{print $2}' /etc/lsb-release 2>/dev/null | tr -d '"')
        fi

        local mirrors
        if [[ x"${release}" == x"ubuntu" ]]; then
            mirrors=(
                "http://mirrors.aliyun.com"
                "http://mirrors.tuna.tsinghua.edu.cn"
                "http://mirrors.ustc.edu.cn"
                "http://repo.huaweicloud.com"
                "http://mirrors.cloud.tencent.com"
                "http://mirrors.163.com"
                "http://archive.ubuntu.com"
            )
        else
            mirrors=(
                "http://mirrors.aliyun.com"
                "http://mirrors.tuna.tsinghua.edu.cn"
                "http://mirrors.ustc.edu.cn"
                "http://repo.huaweicloud.com"
                "http://mirrors.cloud.tencent.com"
                "http://mirrors.163.com"
                "http://deb.debian.org"
            )
        fi

        local tmp_list="/tmp/v2node-apt-sources.list.$"
        local reachable="/tmp/v2node-apt-reachable.$"
        local mirror
        local ok=0
        if [[ -n "$codename" ]]; then
            echo "正在并行检测可用 APT 镜像..."
            probe_reachable_mirrors "$reachable" "${mirrors[@]}"
            if [[ -s "$reachable" ]]; then
                while IFS= read -r mirror; do
                    echo "尝试 APT 镜像源: ${mirror}"
                    if apt_try_mirror "$mirror" "$codename" "$tmp_list" "${missing[@]}"; then
                        echo "APT 镜像源安装成功: ${mirror}"
                        ok=1
                        break
                    fi
                done < "$reachable"
            fi
        fi
        rm -f "$tmp_list" "$reachable"

        if [[ $ok -eq 0 ]]; then
            echo "尝试系统默认 APT 源..."
            if timeout 45 apt-get -o Acquire::http::Timeout=8 -o Acquire::https::Timeout=8 -o Acquire::Retries=0 -o Acquire::Languages=none -o Acquire::ForceIPv4=true update -y >/dev/null 2>&1 && \
               timeout 60 env DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::http::Timeout=8 -o Acquire::https::Timeout=8 -o Acquire::Retries=0 -o Acquire::Languages=none -o Acquire::ForceIPv4=true install -y --no-install-recommends "${missing[@]}" >/dev/null 2>&1; then
                ok=1
            fi
        fi

        mapfile -t missing < <(apt_missing_packages "${packages[@]}")
        if [[ ${#missing[@]} -gt 0 ]]; then
            echo -e "${red}APT 安装依赖失败，仍缺失: ${missing[*]}${plain}"
            return 1
        fi
        return 0
    }

    yum_try_mirror() {
        local mirror="$1"
        local repo_prefix="$2"
        local ver="$3"
        local arch="$4"
        local repo_dir="$5"
        shift 5
        local packages=("$@")
        local yum_cmd="yum"
        command -v dnf >/dev/null 2>&1 && yum_cmd="dnf"
        rm -rf "$repo_dir"
        mkdir -p "$repo_dir"
        if [[ x"${release}" == x"centos" && "${ver%%.*}" == "7" ]]; then
            cat > "${repo_dir}/v2node.repo" <<EOF
[v2node-base]
name=v2node-base
baseurl=${mirror}/${repo_prefix}/7/os/${arch}
enabled=1
gpgcheck=0

[v2node-updates]
name=v2node-updates
baseurl=${mirror}/${repo_prefix}/7/updates/${arch}
enabled=1
gpgcheck=0

[v2node-extras]
name=v2node-extras
baseurl=${mirror}/${repo_prefix}/7/extras/${arch}
enabled=1
gpgcheck=0
EOF
        else
            local branch="${ver%%.*}"
            cat > "${repo_dir}/v2node.repo" <<EOF
[v2node-baseos]
name=v2node-baseos
baseurl=${mirror}/${repo_prefix}/${branch}/BaseOS/${arch}
enabled=1
gpgcheck=0

[v2node-appstream]
name=v2node-appstream
baseurl=${mirror}/${repo_prefix}/${branch}/AppStream/${arch}
enabled=1
gpgcheck=0

[v2node-extras]
name=v2node-extras
baseurl=${mirror}/${repo_prefix}/${branch}/extras/${arch}
enabled=1
gpgcheck=0
EOF
        fi
        if timeout 45 $yum_cmd --setopt=reposdir="$repo_dir" --setopt=retries=1 --setopt=timeout=10 makecache -y >/dev/null 2>&1 && \
           timeout 60 $yum_cmd --setopt=reposdir="$repo_dir" --setopt=retries=1 --setopt=timeout=10 install -y --skip-broken "${packages[@]}" >/dev/null 2>&1; then
            return 0
        fi
        return 1
    }

    need_install_yum() {
        local packages=("$@")
        local missing=()
        local installed_list
        installed_list=$(rpm -qa --qf '%{NAME}\n' 2>/dev/null | sort)
        local p
        for p in "${packages[@]}"; do
            echo "$installed_list" | grep -q "^${p}$" || missing+=("$p")
        done
        if [[ ${#missing[@]} -eq 0 ]]; then
            return 0
        fi
        echo "安装缺失的包: ${missing[*]}"

        local yum_cmd="yum"
        command -v dnf >/dev/null 2>&1 && yum_cmd="dnf"
        if timeout 30 $yum_cmd install -y "${missing[@]}" >/dev/null 2>&1; then
            return 0
        fi

        local os_id="" ver=""
        if [[ -f /etc/os-release ]]; then
            os_id=$(. /etc/os-release 2>/dev/null; echo "${ID:-}")
            ver=$(. /etc/os-release 2>/dev/null; echo "${VERSION_ID:-}")
        fi
        local arch
        case "$(uname -m)" in
            x86_64|x64|amd64) arch="x86_64" ;;
            aarch64|arm64) arch="aarch64" ;;
            *) arch=$(uname -m) ;;
        esac

        local repo_dir="/tmp/v2node-yum-repos.$$"
        local mirror_entry mirror prefix
        local mirrors=(
            "http://mirrors.aliyun.com|rockylinux|almalinux|centos"
            "http://mirrors.tuna.tsinghua.edu.cn|rocky|almalinux|centos"
            "http://mirrors.ustc.edu.cn|rockylinux|almalinux|centos"
            "http://repo.huaweicloud.com|rockylinux|almalinux|centos"
        )
        local probe_urls=()
        for mirror_entry in "${mirrors[@]}"; do
            probe_urls+=("${mirror_entry%%|*}")
        done
        local reachable="/tmp/v2node-yum-reachable.$"
        echo "正在并行检测可用 YUM/DNF 镜像..."
        probe_reachable_mirrors "$reachable" "${probe_urls[@]}"
        if [[ -s "$reachable" ]]; then
            local reach_url
            while IFS= read -r reach_url; do
                for mirror_entry in "${mirrors[@]}"; do
                    [[ "${mirror_entry%%|*}" == "$reach_url" ]] || continue
                    IFS='|' read -r mirror rocky_prefix alma_prefix centos_prefix <<< "$mirror_entry"
                    case "$os_id" in
                        rocky|rockylinux) prefix="$rocky_prefix" ;;
                        almalinux|alma) prefix="$alma_prefix" ;;
                        centos|rhel|ol) prefix="$centos_prefix" ;;
                        *) prefix="$rocky_prefix" ;;
                    esac
                    echo "尝试 YUM/DNF 镜像源: ${mirror}"
                    if yum_try_mirror "$mirror" "$prefix" "$ver" "$arch" "$repo_dir" "${missing[@]}"; then
                        echo "YUM/DNF 镜像源安装成功: ${mirror}"
                        rm -rf "$repo_dir" "$reachable"
                        return 0
                    fi
                done
            done < "$reachable"
        fi
        rm -rf "$repo_dir" "$reachable"

        installed_list=$(rpm -qa --qf '%{NAME}\n' 2>/dev/null | sort)
        missing=()
        for p in "${packages[@]}"; do
            echo "$installed_list" | grep -q "^${p}$" || missing+=("$p")
        done
        if [[ ${#missing[@]} -gt 0 ]]; then
            echo -e "${red}YUM/DNF 安装依赖失败，仍缺失: ${missing[*]}${plain}"
            return 1
        fi
    }

    apk_try_mirror() {
        local mirror="$1"
        local repo_file="$2"
        shift 2
        local packages=("$@")
        local branch=""
        if [[ -f /etc/alpine-release ]]; then
            branch=$(cat /etc/alpine-release 2>/dev/null)
            if [[ "$branch" == *.*.* ]]; then
                branch="v${branch%.*}"
            elif [[ "$branch" == *.* ]]; then
                branch="v${branch}"
            else
                branch="edge"
            fi
        else
            branch="edge"
        fi
        : > "$repo_file"
        echo "${mirror}/alpine/${branch}/main" >> "$repo_file"
        echo "${mirror}/alpine/${branch}/community" >> "$repo_file"
        rm -rf /etc/apk/repositories
        cp "$repo_file" /etc/apk/repositories
        timeout 25 apk update >/dev/null 2>&1 && timeout 40 apk add --no-cache "${packages[@]}" >/dev/null 2>&1
    }

    need_install_apk() {
        local packages=("$@")
        local missing=()
        local installed_list
        installed_list=$(apk info 2>/dev/null | sort)
        local p
        for p in "${packages[@]}"; do
            echo "$installed_list" | grep -q "^${p}$" || missing+=("$p")
        done
        if [[ ${#missing[@]} -eq 0 ]]; then
            return 0
        fi
        echo "安装缺失的包: ${missing[*]}"

        if timeout 20 apk update >/dev/null 2>&1 && timeout 40 apk add --no-cache "${missing[@]}" >/dev/null 2>&1; then
            return 0
        fi

        local repo_backup="/tmp/v2node-apk-repositories.$$"
        cp -a /etc/apk/repositories "$repo_backup" 2>/dev/null || true
        local tmp_repo="/tmp/v2node-apk-repo.$$"
        local mirror
        local mirrors=(
            "https://mirrors.aliyun.com"
            "https://mirrors.tuna.tsinghua.edu.cn"
            "https://mirrors.ustc.edu.cn"
            "https://repo.huaweicloud.com"
            "https://mirrors.cloud.tencent.com"
        )
        local reachable="/tmp/v2node-apk-reachable.$"
        echo "正在并行检测可用 APK 镜像..."
        probe_reachable_mirrors "$reachable" "${mirrors[@]}"
        if [[ -s "$reachable" ]]; then
            while IFS= read -r mirror; do
                echo "尝试 APK 镜像源: ${mirror}"
                if apk_try_mirror "$mirror" "$tmp_repo" "${missing[@]}"; then
                    echo "APK 镜像源安装成功: ${mirror}"
                    rm -f "$tmp_repo" "$reachable"
                    return 0
                fi
            done < "$reachable"
        fi
        rm -f "$reachable"
        if [[ -f "$repo_backup" ]]; then
            cp -a "$repo_backup" /etc/apk/repositories 2>/dev/null || true
        fi
        rm -f "$repo_backup" "$tmp_repo"

        installed_list=$(apk info 2>/dev/null | sort)
        missing=()
        for p in "${packages[@]}"; do
            echo "$installed_list" | grep -q "^${p}$" || missing+=("$p")
        done
        if [[ ${#missing[@]} -gt 0 ]]; then
            echo -e "${red}APK 安装依赖失败，仍缺失: ${missing[*]}${plain}"
            return 1
        fi
    }

    need_install_pacman() {
        local packages=("$@")
        local missing=()
        local installed_list
        installed_list=$(pacman -Qq 2>/dev/null | sort)
        local p
        for p in "${packages[@]}"; do
            echo "$installed_list" | grep -q "^${p}$" || missing+=("$p")
        done
        if [[ ${#missing[@]} -eq 0 ]]; then
            return 0
        fi
        echo "安装缺失的包: ${missing[*]}"

        if timeout 30 pacman -Sy --noconfirm >/dev/null 2>&1 && timeout 60 pacman -S --noconfirm --needed "${missing[@]}" >/dev/null 2>&1; then
            return 0
        fi

        local mirror_backup="/tmp/v2node-pacman-mirrorlist.$$"
        cp -a /etc/pacman.d/mirrorlist "$mirror_backup" 2>/dev/null || true
        local tmp_list="/tmp/v2node-pacman-mirrorlist.new.$$"
        local mirror
        local mirrors=(
            "http://mirrors.aliyun.com/archlinux"
            "http://mirrors.tuna.tsinghua.edu.cn/archlinux"
            "http://mirrors.ustc.edu.cn/archlinux"
            "http://repo.huaweicloud.com/archlinux"
        )
        local reachable="/tmp/v2node-pacman-reachable.$"
        echo "正在并行检测可用 Pacman 镜像..."
        probe_reachable_mirrors "$reachable" "${mirrors[@]}"
        if [[ -s "$reachable" ]]; then
            while IFS= read -r mirror; do
                echo "尝试 Pacman 镜像源: ${mirror}"
                cat > "$tmp_list" <<EOF
Server = ${mirror}/\$repo/os/\$arch
EOF
                cp "$tmp_list" /etc/pacman.d/mirrorlist
                if timeout 30 pacman -Sy --noconfirm >/dev/null 2>&1 && timeout 60 pacman -S --noconfirm --needed "${missing[@]}" >/dev/null 2>&1; then
                    echo "Pacman 镜像源安装成功: ${mirror}"
                    rm -f "$tmp_list" "$reachable"
                    return 0
                fi
            done < "$reachable"
        fi
        rm -f "$reachable"
        if [[ -f "$mirror_backup" ]]; then
            cp -a "$mirror_backup" /etc/pacman.d/mirrorlist 2>/dev/null || true
        fi
        rm -f "$mirror_backup" "$tmp_list"

        installed_list=$(pacman -Qq 2>/dev/null | sort)
        missing=()
        for p in "${packages[@]}"; do
            echo "$installed_list" | grep -q "^${p}$" || missing+=("$p")
        done
        if [[ ${#missing[@]} -gt 0 ]]; then
            echo -e "${red}Pacman 安装依赖失败，仍缺失: ${missing[*]}${plain}"
            return 1
        fi
    }

    # 一次性安装所有必需的包
    if [[ x"${release}" == x"centos" ]]; then
        need_install_yum wget curl unzip tar cronie socat ca-certificates || return 1
        update-ca-trust force-enable >/dev/null 2>&1 || true
    elif [[ x"${release}" == x"alpine" ]]; then
        need_install_apk wget curl unzip tar socat ca-certificates pv || return 1
        update-ca-certificates >/dev/null 2>&1 || true
    elif [[ x"${release}" == x"debian" ]]; then
        need_install_apt wget curl unzip tar cron socat ca-certificates pv || return 1
        update-ca-certificates >/dev/null 2>&1 || true
    elif [[ x"${release}" == x"ubuntu" ]]; then
        need_install_apt wget curl unzip tar cron socat ca-certificates pv || return 1
        update-ca-certificates >/dev/null 2>&1 || true
    elif [[ x"${release}" == x"arch" ]]; then
        need_install_pacman wget curl unzip tar cronie socat ca-certificates pv || return 1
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
            echo -e "${green}v2node 重启成功${plain}"
        else
            echo -e "${red}v2node 可能启动失败，请使用 v2node log 查看日志信息${plain}"
        fi
}

download_v2node_zip() {
    local url="$1"
    local out="$2"
    if command -v pv >/dev/null 2>&1; then
        curl -fL --retry 3 --connect-timeout 8 --max-time 300 "$url" -o "$out" && pv -s 30M -W -N "下载进度" "$out" >/dev/null
    else
        curl -fL --retry 3 --connect-timeout 15 --max-time 300 "$url" -o "$out"
    fi
}

extract_zip_file() {
    local zipfile="$1"
    if command -v unzip >/dev/null 2>&1; then
        unzip -o "$zipfile"
    elif command -v busybox >/dev/null 2>&1 && busybox --list 2>/dev/null | grep -qx unzip; then
        busybox unzip -o "$zipfile"
    elif command -v python3 >/dev/null 2>&1; then
        python3 -m zipfile -e "$zipfile" .
    else
        echo -e "${red}缺少解压工具 unzip（也没有可用的 busybox/python3 备用解压方式）${plain}"
        return 1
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
        echo -e "${green}开始从复刻仓库下载最新 v2node (Linux ${arch})...${plain}"
        url="https://github.com/ati776/v2node/releases/latest/download/v2node-linux-${arch}.zip"
        if ! download_v2node_zip "$url" /usr/local/v2node/v2node-linux.zip; then
            echo -e "${red}下载 v2node 失败，请确保你的服务器能够访问复刻仓库 GitHub Release${plain}"
            exit 1
        fi
    else
        last_version="v${version_param#v}"
        url="https://github.com/ati776/v2node/releases/download/${last_version}/v2node-linux-${arch}.zip"
        if ! download_v2node_zip "$url" /usr/local/v2node/v2node-linux.zip; then
            echo -e "${red}下载 v2node ${last_version} 失败，请确保此版本存在于复刻仓库${plain}"
            exit 1
        fi
    fi

    if ! extract_zip_file v2node-linux.zip; then
        exit 1
    fi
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

pidfile="/run/v2node.pid"
command_background="yes"

depend() {
        need net
}
EOF
        chmod +x /etc/init.d/v2node
        rc-update add v2node default
        echo -e "${green}v2node ${last_version}${plain} 安装完成，已设置开机自启"
    else
        rm /etc/systemd/system/v2node.service -f
        cat <<EOF > /etc/systemd/system/v2node.service
[Unit]
Description=v2node Service
After=network.target nss-lookup.target
Wants=network.target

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
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        systemctl stop v2node
        systemctl enable v2node
        echo -e "${green}v2node ${last_version}${plain} 安装完成，已设置开机自启"
    fi

    if [[ -n "$PANEL_ARG" ]]; then
        # 节点机模式：用接入码换取本机凭据（/etc/v2node/machines/，每个面板一份），节点配置由面板下发；
        # 同一面板替换原凭据，其它面板的凭据保留，/etc/v2node/config.json 中的节点同时运行
        if ! /usr/local/v2node/v2node enroll --panel "$PANEL_ARG" --code "$CODE_ARG"; then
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
            echo -e "${green}v2node 已以节点机模式启动，节点配置由面板下发（已接入的其它面板保持不变，v2node unenroll 可查看或移除）${plain}"
        else
            echo -e "${red}v2node 可能启动失败，请使用 v2node log 查看日志信息${plain}"
        fi
        first_install=false
    elif [[ ! -f /etc/v2node/config.json ]]; then
        # 如果通过 CLI 传入了完整参数，则直接生成配置并跳过交互
        if [[ -n "$API_HOST_ARG" && -n "$NODE_ID_ARG" && -n "$API_KEY_ARG" ]]; then
            generate_v2node_config "$API_HOST_ARG" "$NODE_ID_ARG" "$API_KEY_ARG"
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
            echo -e "${green}v2node 重启成功${plain}"
        else
            echo -e "${red}v2node 可能启动失败，请使用 v2node log 查看日志信息${plain}"
        fi
        first_install=false
    fi


    if ! curl -fsSL --retry 2 --connect-timeout 5 --max-time 15 "https://raw.githubusercontent.com/ati776/v2node/gvboard/script/v2node.sh" -o /usr/bin/v2node || [[ ! -s /usr/bin/v2node ]]; then
        echo -e "${red}下载管理脚本 v2node.sh 失败（仅从复刻仓库下载）${plain}"
        exit 1
    fi
    chmod +x /usr/bin/v2node

    cd $cur_dir
    rm -f install.sh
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
echo -e "${green}开始安装${plain}"
if ! install_base; then
    echo -e "${red}依赖安装失败，请检查服务器网络或手动安装缺失依赖后重试${plain}"
    exit 1
fi
install_v2node "$VERSION_ARG"
