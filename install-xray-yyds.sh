#!/usr/bin/env bash
set -euo pipefail

# ==========================================================
# Xray-core 一键部署与管理脚本 (基于 install-singbox-yyds.sh 改造)
# 支持: Alpine (OpenRC) / Debian / Ubuntu / CentOS / RHEL / Fedora (systemd)
# 协议:
#   1) Shadowsocks (2022-blake3-aes-128-gcm / aes-128-gcm)
#   2) VLESS + TCP + Reality (xtls-rprx-vision，通用主力)
#   3) VLESS + XHTTP + Reality (多路复用，低并发 NAT 机推荐)
# 快捷命令: xr (管理面板) / xconn (实时网站并发监控)
# ==========================================================

umask 077

info() { echo -e "\033[1;34m[INFO]\033[0m $*"; }
warn() { echo -e "\033[1;33m[WARN]\033[0m $*"; }
err()  { echo -e "\033[1;31m[ERR]\033[0m $*" >&2; }

XRAY_BIN="/usr/local/bin/xray"
CONFIG_DIR="/etc/xray"
CONFIG_PATH="${CONFIG_DIR}/config.json"
CACHE_FILE="${CONFIG_DIR}/.config_cache"
PROTOCOL_FILE="${CONFIG_DIR}/.protocols"
URI_FILE="${CONFIG_DIR}/uris.txt"
CLIENT_FILE="/root/reality-client.txt"

CANDIDATE_SNIS=(
    "pypi.org"
    "dl-cdn.alpinelinux.org"
    "formulae.brew.sh"
    "crates.io"
    "cpan.org"
    "static.rust-lang.org"
    "rubygems.org"
    "deb.debian.org"
    "addons.mozilla.org"
)

# -----------------------
# 检测系统与架构
detect_os() {
    if [ -f /etc/os-release ]; then
        # shellcheck disable=SC1091
        . /etc/os-release
        OS_ID="${ID:-}"
        OS_ID_LIKE="${ID_LIKE:-}"
    else
        OS_ID=""
        OS_ID_LIKE=""
    fi

    if echo "$OS_ID $OS_ID_LIKE" | grep -qi "alpine"; then
        OS="alpine"
    elif echo "$OS_ID $OS_ID_LIKE" | grep -Eqi "debian|ubuntu"; then
        OS="debian"
    elif echo "$OS_ID $OS_ID_LIKE" | grep -Eqi "centos|rhel|fedora|rocky|almalinux"; then
        OS="redhat"
    else
        OS="unknown"
    fi
}

detect_arch() {
    local machine
    machine=$(uname -m)
    case "$machine" in
        x86_64|amd64)   XRAY_ARCH="64" ;;
        aarch64|arm64)  XRAY_ARCH="arm64-v8a" ;;
        armv7l|armv7)   XRAY_ARCH="arm32-v7a" ;;
        *)
            err "不支持的 CPU 架构: $machine"
            exit 1
            ;;
    esac
}

check_root() {
    if [ "$(id -u)" != "0" ]; then
        err "此脚本需要 root 权限"
        err "请使用 root 运行或加 sudo"
        exit 1
    fi
}

detect_os
detect_arch
check_root
info "检测到系统: $OS (${OS_ID:-unknown}) | 架构: $(uname -m) (Xray-linux-${XRAY_ARCH})"

# -----------------------
# 安装依赖
install_deps() {
    info "安装系统依赖..."
    case "$OS" in
        alpine)
            apk update || { err "apk update 失败"; exit 1; }
            apk add --no-cache bash curl ca-certificates openssl openrc jq unzip python3 iproute2 || {
                err "依赖安装失败"
                exit 1
            }
            ;;
        debian)
            export DEBIAN_FRONTEND=noninteractive
            apt-get update -y || { err "apt update 失败"; exit 1; }
            apt-get install -y curl ca-certificates openssl jq unzip python3 iproute2 || {
                err "依赖安装失败"
                exit 1
            }
            ;;
        redhat)
            if command -v dnf >/dev/null 2>&1; then
                dnf install -y curl ca-certificates openssl jq unzip python3 iproute
            else
                yum install -y curl ca-certificates openssl jq unzip python3 iproute
            fi || {
                err "依赖安装失败"
                exit 1
            }
            ;;
        *)
            warn "未识别的系统类型，请确保已安装 curl/openssl/jq/unzip/python3/ss"
            ;;
    esac
    info "依赖安装完成"
}

install_deps

# -----------------------
# 工具函数
rand_port() {
    shuf -i 10000-60000 -n 1 2>/dev/null || echo $((RANDOM % 50001 + 10000))
}

rand_pass() {
    openssl rand -base64 16 | tr -d '\n\r'
}

rand_uuid() {
    if [ -x "$XRAY_BIN" ]; then
        "$XRAY_BIN" uuid
    elif [ -f /proc/sys/kernel/random/uuid ]; then
        cat /proc/sys/kernel/random/uuid
    else
        openssl rand -hex 16 | sed 's/\(........\)\(....\)\(....\)\(....\)\(............\)/\1-\2-\3-\4-\5/'
    fi
}

valid_port() {
    [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]
}

detect_domain_strategy() {
    if ip -6 route show default 2>/dev/null | grep -q "default"; then
        echo "UseIPv4v6"
    else
        echo "UseIPv4"
    fi
}

# 检测单个 SNI 是否支持 TLSv1.3 且证书校验通过，返回毫秒耗时
probe_sni_ms() {
    local host="$1"
    local out verify app_s ms
    out=$(timeout 4 curl -4 -sS -I -o /dev/null \
        -w '%{ssl_verify_result} %{time_appconnect}' \
        --tlsv1.3 "https://${host}/" 2>/dev/null || true)
    verify=$(echo "$out" | awk '{print $1}')
    app_s=$(echo "$out" | awk '{print $2}')
    if [ "${verify:-1}" != "0" ] || [ -z "${app_s:-}" ]; then
        return 1
    fi
    if ! timeout 4 openssl s_client -connect "${host}:443" -servername "$host" -alpn h2 -brief </dev/null 2>&1 \
        | grep -q "Protocol version: TLSv1.3"; then
        return 1
    fi
    ms=$(awk -v t="$app_s" 'BEGIN { printf "%d", t * 1000 }')
    echo "$ms"
}

auto_select_sni() {
    info "正在从非大厂候选列表实测本机最快的 TLSv1.3 SNI..." >&2
    local best_host="" best_ms=999999 ms
    for h in "${CANDIDATE_SNIS[@]}"; do
        if ms=$(probe_sni_ms "$h"); then
            echo "  [OK] ${h} (${ms} ms)" >&2
            if [ "$ms" -lt "$best_ms" ]; then
                best_ms="$ms"
                best_host="$h"
            fi
        else
            echo "  [--] ${h} (不可达或不支持 TLSv1.3)" >&2
        fi
    done
    if [ -n "$best_host" ]; then
        info "自动选用最快 SNI: ${best_host} (${best_ms} ms)" >&2
        echo "$best_host"
    else
        warn "候选 SNI 全部探测失败，回退默认: pypi.org" >&2
        echo "pypi.org"
    fi
}

url_encode() {
    printf "%s" "$1" | sed -e 's/%/%25/g' -e 's/:/%3A/g' -e 's/+/%2B/g' -e 's/\//%2F/g' -e 's/=/%3D/g'
}

get_public_ip() {
    local ip=""
    for url in \
        "https://api.ipify.org" \
        "https://ipinfo.io/ip" \
        "https://ifconfig.me" \
        "https://icanhazip.com"; do
        ip=$(curl -4 -s --max-time 5 "$url" 2>/dev/null | tr -d '[:space:]' || true)
        if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            echo "$ip"
            return 0
        fi
    done
    return 1
}

# -----------------------
# 从 GitHub 官方 Release 安装 Xray-core（校验 SHA256）
install_xray() {
    info "准备安装 Xray-core..."
    if [ -x "$XRAY_BIN" ]; then
        local cur_ver
        cur_ver=$("$XRAY_BIN" version 2>/dev/null | head -n1 || echo "unknown")
        warn "检测到已安装 Xray: $cur_ver"
        read -r -p "是否重新安装/更新到最新版? (y/N): " REINSTALL
        if [[ ! "${REINSTALL:-}" =~ ^[Yy]$ ]]; then
            info "跳过 Xray 安装"
            return 0
        fi
    fi

    local zip_name="Xray-linux-${XRAY_ARCH}.zip"
    local base_url="https://github.com/XTLS/Xray-core/releases/latest/download"
    local tmp_dir
    tmp_dir=$(mktemp -d /tmp/xray-install.XXXXXX)
    trap 'rm -rf "$tmp_dir"' RETURN

    info "下载 ${zip_name} 与校验文件..."
    curl -fL --retry 3 --connect-timeout 15 --max-time 180 \
        -o "${tmp_dir}/${zip_name}" "${base_url}/${zip_name}" || {
        err "下载 Xray 安装包失败"
        exit 1
    }
    curl -fL --retry 3 --connect-timeout 15 --max-time 30 \
        -o "${tmp_dir}/${zip_name}.dgst" "${base_url}/${zip_name}.dgst" || {
        err "下载 SHA256 校验文件失败"
        exit 1
    }

    local expected actual
    expected=$(awk '/^SHA2-256=/ {print $2; exit}' "${tmp_dir}/${zip_name}.dgst" | tr -d '\r\n ')
    if [ -z "$expected" ]; then
        expected=$(awk '/SHA256/ {print $NF; exit}' "${tmp_dir}/${zip_name}.dgst" | tr -d '\r\n ')
    fi
    actual=$(sha256sum "${tmp_dir}/${zip_name}" | awk '{print $1}')
    if [ -z "$expected" ] || [ "$expected" != "$actual" ]; then
        err "SHA256 校验失败! 期望: ${expected:-empty}, 实际: $actual"
        exit 1
    fi
    info "SHA256 校验通过: ${actual:0:16}..."

    unzip -qo "${tmp_dir}/${zip_name}" xray -d "$tmp_dir" || {
        err "解压 xray 失败"
        exit 1
    }
    mkdir -p /usr/local/bin
    install -m 0755 "${tmp_dir}/xray" "$XRAY_BIN"
    ln -sf "$XRAY_BIN" /usr/bin/xray

    local installed_ver
    installed_ver=$("$XRAY_BIN" version 2>/dev/null | head -n1 || echo "unknown")
    info "Xray 安装成功: $installed_ver"
}

# -----------------------
# 交互收集配置
mkdir -p "$CONFIG_DIR"
chmod 700 "$CONFIG_DIR"

echo "请输入节点名称后缀(留空则默认协议名):"
read -r user_name
if [[ -n "${user_name:-}" ]]; then
    suffix="-${user_name}"
    printf '%s\n' "$suffix" > "${CONFIG_DIR}/.node_suffix"
    chmod 600 "${CONFIG_DIR}/.node_suffix"
else
    suffix=""
    rm -f "${CONFIG_DIR}/.node_suffix"
fi

info "=== 选择要部署的协议 ==="
echo "1) Shadowsocks (SS，适合中转落地出口)"
echo "2) VLESS Reality - TCP + Vision (通用主力，兼容性最广)"
echo "3) VLESS Reality - XHTTP 多路复用 (低并发 NAT 机推荐，入站省连接)"
echo ""
echo "请输入要部署的协议编号(多个用空格分隔，直接回车默认 3):"
read -r protocol_input
protocol_input="${protocol_input:-3}"

ENABLE_SS=false
ENABLE_REALITY=false
ENABLE_XHTTP=false

for num in $protocol_input; do
    case "$num" in
        1) ENABLE_SS=true ;;
        2) ENABLE_REALITY=true ;;
        3) ENABLE_XHTTP=true ;;
        *) warn "无效选项: $num" ;;
    esac
done

if ! $ENABLE_SS && ! $ENABLE_REALITY && ! $ENABLE_XHTTP; then
    err "未选择任何有效协议，退出安装"
    exit 1
fi

cat > "$PROTOCOL_FILE" <<EOF
ENABLE_SS=$ENABLE_SS
ENABLE_REALITY=$ENABLE_REALITY
ENABLE_XHTTP=$ENABLE_XHTTP
EOF
chmod 600 "$PROTOCOL_FILE"

info "已选择协议:"
$ENABLE_SS && echo "  - Shadowsocks (SS)"
$ENABLE_REALITY && echo "  - VLESS Reality (TCP + Vision)"
$ENABLE_XHTTP && echo "  - VLESS Reality (XHTTP 多路复用)"

SS_METHOD="2022-blake3-aes-128-gcm"
if $ENABLE_SS; then
    info "=== 选择 Shadowsocks 加密方式 ==="
    echo "1) 2022-blake3-aes-128-gcm (推荐)"
    echo "2) aes-128-gcm"
    read -r -p "请输入选择(默认 1): " ss_method_choice
    case "${ss_method_choice:-1}" in
        1) SS_METHOD="2022-blake3-aes-128-gcm" ;;
        2) SS_METHOD="aes-128-gcm" ;;
        *) warn "无效选择，使用默认: 2022-blake3-aes-128-gcm"; SS_METHOD="2022-blake3-aes-128-gcm" ;;
    esac
fi

echo ""
echo "请输入节点连接 IP 或 DDNS 域名(留空默认出口 IP):"
read -r CUSTOM_IP
CUSTOM_IP="$(echo "${CUSTOM_IP:-}" | tr -d '[:space:]')"

REALITY_SNI="pypi.org"
if $ENABLE_REALITY || $ENABLE_XHTTP; then
    echo ""
    echo "请输入 Reality 的 SNI(留空自动从非大厂列表实测选最快):"
    read -r USER_SNI
    USER_SNI="$(echo "${USER_SNI:-}" | tr -d '[:space:]')"
    if [ -n "$USER_SNI" ]; then
        REALITY_SNI="$USER_SNI"
        if ms=$(probe_sni_ms "$REALITY_SNI"); then
            info "自定义 SNI 校验通过: ${REALITY_SNI} (${ms} ms, TLSv1.3)"
        else
            warn "当前主机无法通过 TLSv1.3 访问 ${REALITY_SNI}，请确认该目标可达以免握手失败"
        fi
    else
        REALITY_SNI=$(auto_select_sni)
    fi
fi

# 端口配置（避免重复）
USED_PORTS=()
port_in_use() {
    local p="$1" item
    for item in "${USED_PORTS[@]:-}"; do
        [ "$item" = "$p" ] && return 0
    done
    return 1
}

PORT_SS=""
PSK_SS=""
if $ENABLE_SS; then
    info "=== 配置 Shadowsocks (SS) ==="
    if [ -n "${XRAY_PORT_SS:-}" ]; then
        PORT_SS="$XRAY_PORT_SS"
    else
        read -r -p "请输入 SS 端口(留空随机 10000-60000): " USER_PORT_SS
        PORT_SS="${USER_PORT_SS:-$(rand_port)}"
    fi
    valid_port "$PORT_SS" || { err "无效 SS 端口: $PORT_SS"; exit 1; }
    USED_PORTS+=("$PORT_SS")
    PSK_SS=$(rand_pass)
    info "SS 端口: $PORT_SS | 加密: $SS_METHOD"
fi

PORT_REALITY=""
if $ENABLE_REALITY; then
    info "=== 配置 VLESS Reality (TCP + Vision) ==="
    if [ -n "${XRAY_PORT_REALITY:-}" ]; then
        PORT_REALITY="$XRAY_PORT_REALITY"
    else
        read -r -p "请输入 VLESS TCP Vision 端口(留空随机 10000-60000): " USER_PORT_REALITY
        if [ -n "${USER_PORT_REALITY:-}" ]; then
            PORT_REALITY="$USER_PORT_REALITY"
        else
            PORT_REALITY=$(rand_port)
            while port_in_use "$PORT_REALITY"; do PORT_REALITY=$(rand_port); done
        fi
    fi
    valid_port "$PORT_REALITY" || { err "无效 Reality 端口: $PORT_REALITY"; exit 1; }
    port_in_use "$PORT_REALITY" && { err "端口冲突: $PORT_REALITY"; exit 1; }
    USED_PORTS+=("$PORT_REALITY")
    info "VLESS TCP Vision 端口: $PORT_REALITY | SNI: $REALITY_SNI"
fi

PORT_XHTTP=""
XHTTP_PATH=""
if $ENABLE_XHTTP; then
    info "=== 配置 VLESS Reality (XHTTP 多路复用) ==="
    if [ -n "${XRAY_PORT_XHTTP:-}" ]; then
        PORT_XHTTP="$XRAY_PORT_XHTTP"
    else
        read -r -p "请输入 VLESS XHTTP 端口(留空随机 10000-60000): " USER_PORT_XHTTP
        if [ -n "${USER_PORT_XHTTP:-}" ]; then
            PORT_XHTTP="$USER_PORT_XHTTP"
        else
            PORT_XHTTP=$(rand_port)
            while port_in_use "$PORT_XHTTP"; do PORT_XHTTP=$(rand_port); done
        fi
    fi
    valid_port "$PORT_XHTTP" || { err "无效 XHTTP 端口: $PORT_XHTTP"; exit 1; }
    port_in_use "$PORT_XHTTP" && { err "端口冲突: $PORT_XHTTP"; exit 1; }
    USED_PORTS+=("$PORT_XHTTP")
    read -r -p "请输入 XHTTP 路径(留空自动随机，如 /x1a2b3c4d): " USER_XHTTP_PATH
    USER_XHTTP_PATH="$(echo "${USER_XHTTP_PATH:-}" | tr -d '[:space:]')"
    if [ -n "$USER_XHTTP_PATH" ]; then
        [[ "$USER_XHTTP_PATH" == /* ]] || USER_XHTTP_PATH="/${USER_XHTTP_PATH}"
        XHTTP_PATH="$USER_XHTTP_PATH"
    else
        XHTTP_PATH="/x$(openssl rand -hex 4)"
    fi
    info "VLESS XHTTP 端口: $PORT_XHTTP | 路径: $XHTTP_PATH | SNI: $REALITY_SNI"
fi

# 安装 Xray-core
install_xray

# 生成 Reality 凭据（兼容 Xray 25.x 与 26.x 输出格式）
UUID=""
REALITY_PK=""
REALITY_PUB=""
REALITY_SID=""
if $ENABLE_REALITY || $ENABLE_XHTTP; then
    info "生成 Reality UUID 与 X25519 密钥对..."
    UUID=$(rand_uuid)
    REALITY_KEYS=$("$XRAY_BIN" x25519 2>&1) || { err "xray x25519 执行失败"; exit 1; }
    REALITY_PK=$(printf '%s\n' "$REALITY_KEYS" | awk -F': ' '/^Private ?[Kk]ey:/ {print $2; exit}' | tr -d '\r\n ')
    REALITY_PUB=$(printf '%s\n' "$REALITY_KEYS" | awk -F': ' '/^(Password \(PublicKey\)|Public ?[Kk]ey):/ {print $2; exit}' | tr -d '\r\n ')
    REALITY_SID=$(openssl rand -hex 8)

    if [ -z "$UUID" ] || [ -z "$REALITY_PK" ] || [ -z "$REALITY_PUB" ] || [ -z "$REALITY_SID" ]; then
        err "Reality 密钥或 UUID 解析失败"
        exit 1
    fi
    printf '%s' "$REALITY_PUB" > "${CONFIG_DIR}/.reality_pub"
    printf '%s' "$REALITY_SID" > "${CONFIG_DIR}/.reality_sid"
    chmod 600 "${CONFIG_DIR}/.reality_pub" "${CONFIG_DIR}/.reality_sid"
    info "Reality 密钥对生成完成"
fi

# -----------------------
# 生成并校验 Xray 配置
DOMAIN_STRATEGY=$(detect_domain_strategy)
info "出站域名策略: $DOMAIN_STRATEGY"

create_config() {
    local test_cfg="${CONFIG_DIR}/config.test.json"
    local inbounds_json="[]"

    if $ENABLE_REALITY; then
        inbounds_json=$(jq -n \
            --argjson cur "$inbounds_json" \
            --argjson port "$PORT_REALITY" \
            --arg uuid "$UUID" \
            --arg sni "$REALITY_SNI" \
            --arg pk "$REALITY_PK" \
            --arg sid "$REALITY_SID" \
            '$cur + [{
                tag: "vless-reality-in",
                listen: "::",
                port: $port,
                protocol: "vless",
                settings: {
                    clients: [{ id: $uuid, flow: "xtls-rprx-vision" }],
                    decryption: "none"
                },
                streamSettings: {
                    network: "tcp",
                    security: "reality",
                    realitySettings: {
                        show: false,
                        target: ($sni + ":443"),
                        xver: 0,
                        serverNames: [$sni],
                        privateKey: $pk,
                        shortIds: [$sid]
                    }
                },
                sniffing: {
                    enabled: true,
                    destOverride: ["http", "tls", "quic"]
                }
            }]')
    fi

    if $ENABLE_XHTTP; then
        inbounds_json=$(jq -n \
            --argjson cur "$inbounds_json" \
            --argjson port "$PORT_XHTTP" \
            --arg uuid "$UUID" \
            --arg sni "$REALITY_SNI" \
            --arg pk "$REALITY_PK" \
            --arg sid "$REALITY_SID" \
            --arg xpath "$XHTTP_PATH" \
            '$cur + [{
                tag: "vless-xhttp-in",
                listen: "::",
                port: $port,
                protocol: "vless",
                settings: {
                    clients: [{ id: $uuid }],
                    decryption: "none"
                },
                streamSettings: {
                    network: "xhttp",
                    security: "reality",
                    xhttpSettings: {
                        path: $xpath,
                        mode: "auto"
                    },
                    realitySettings: {
                        show: false,
                        target: ($sni + ":443"),
                        xver: 0,
                        serverNames: [$sni],
                        privateKey: $pk,
                        shortIds: [$sid]
                    }
                },
                sniffing: {
                    enabled: true,
                    destOverride: ["http", "tls", "quic"]
                }
            }]')
    fi

    if $ENABLE_SS; then
        inbounds_json=$(jq -n \
            --argjson cur "$inbounds_json" \
            --argjson port "$PORT_SS" \
            --arg method "$SS_METHOD" \
            --arg psk "$PSK_SS" \
            '$cur + [{
                tag: "ss-in",
                listen: "::",
                port: $port,
                protocol: "shadowsocks",
                settings: {
                    method: $method,
                    password: $psk,
                    network: "tcp,udp"
                }
            }]')
    fi

    jq -n \
        --argjson inbounds "$inbounds_json" \
        --arg ds "$DOMAIN_STRATEGY" \
        '{
            log: { loglevel: "warning" },
            policy: {
                levels: {
                    "0": {
                        handshake: 4,
                        connIdle: 60,
                        uplinkOnly: 1,
                        downlinkOnly: 1
                    }
                }
            },
            inbounds: $inbounds,
            outbounds: [
                {
                    tag: "direct",
                    protocol: "freedom",
                    settings: {},
                    streamSettings: {
                        sockopt: {
                            domainStrategy: $ds
                        }
                    }
                }
            ]
        }' > "$test_cfg"
    chmod 600 "$test_cfg"

    if ! "$XRAY_BIN" run -test -config "$test_cfg"; then
        err "Xray 配置校验失败，已中止替换"
        rm -f "$test_cfg"
        exit 1
    fi

    if [ -f "$CONFIG_PATH" ]; then
        cp -a "$CONFIG_PATH" "${CONFIG_PATH}.bak.$(date +%Y%m%d-%H%M%S)"
    fi
    mv "$test_cfg" "$CONFIG_PATH"
    chmod 600 "$CONFIG_PATH"
    info "配置文件校验通过并写入: $CONFIG_PATH"

    {
        echo "ENABLE_SS=$ENABLE_SS"
        echo "ENABLE_REALITY=$ENABLE_REALITY"
        echo "ENABLE_XHTTP=$ENABLE_XHTTP"
        echo "CUSTOM_IP=$CUSTOM_IP"
        echo "DOMAIN_STRATEGY=$DOMAIN_STRATEGY"
        if $ENABLE_SS; then
            echo "SS_PORT=$PORT_SS"
            echo "SS_PSK=$PSK_SS"
            echo "SS_METHOD=$SS_METHOD"
        fi
        if $ENABLE_REALITY || $ENABLE_XHTTP; then
            echo "REALITY_UUID=$UUID"
            echo "REALITY_PUB=$REALITY_PUB"
            echo "REALITY_SID=$REALITY_SID"
            echo "REALITY_SNI=$REALITY_SNI"
        fi
        if $ENABLE_REALITY; then
            echo "REALITY_PORT=$PORT_REALITY"
        fi
        if $ENABLE_XHTTP; then
            echo "XHTTP_PORT=$PORT_XHTTP"
            echo "XHTTP_PATH=$XHTTP_PATH"
        fi
    } > "$CACHE_FILE"
    chmod 600 "$CACHE_FILE"
}

create_config

# -----------------------
# 配置系统服务 (Alpine OpenRC / systemd)
setup_service() {
    info "配置系统服务..."
    if [ "$OS" = "alpine" ]; then
        SERVICE_PATH="/etc/init.d/xray"
        cat > "$SERVICE_PATH" <<'OPENRC'
#!/sbin/openrc-run

name="xray"
description="Xray Proxy Server"
command="/usr/local/bin/xray"
command_args="run -config /etc/xray/config.json"
pidfile="/run/${RC_SVCNAME}.pid"
command_background="yes"
output_log="/var/log/xray.log"
error_log="/var/log/xray.err"
supervisor=supervise-daemon
supervise_daemon_args="--respawn-max 0 --respawn-delay 5"

depend() {
    need net
    after firewall
}

start_pre() {
    checkpath --directory --mode 0755 /var/log
    checkpath --directory --mode 0755 /run
}
OPENRC
        chmod +x "$SERVICE_PATH"
        rc-update add xray default >/dev/null 2>&1 || warn "添加开机自启失败"
        rc-service xray restart || {
            err "OpenRC 服务启动失败"
            tail -n 20 /var/log/xray.err 2>/dev/null || true
            exit 1
        }
        sleep 1
        rc-service xray status >/dev/null 2>&1 || { err "OpenRC 服务状态异常"; exit 1; }
        info "OpenRC 服务已启动: $SERVICE_PATH"
    else
        SERVICE_PATH="/etc/systemd/system/xray.service"
        cat > "$SERVICE_PATH" <<'SYSTEMD'
[Unit]
Description=Xray Proxy Server
Documentation=https://xtls.github.io/
After=network.target nss-lookup.target
Wants=network.target

[Service]
Type=simple
User=root
WorkingDirectory=/etc/xray
ExecStart=/usr/local/bin/xray run -config /etc/xray/config.json
Restart=on-failure
RestartSec=5s
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
SYSTEMD
        systemctl daemon-reload
        systemctl enable xray >/dev/null 2>&1
        systemctl restart xray || {
            err "systemd 服务启动失败"
            journalctl -u xray -n 30 --no-pager || true
            exit 1
        }
        sleep 1
        systemctl is-active --quiet xray || { err "systemd 服务状态异常"; exit 1; }
        info "systemd 服务已启动: $SERVICE_PATH"
    fi
}

setup_service

# -----------------------
# 生成客户端链接与交付文件
if [ -n "${CUSTOM_IP:-}" ]; then
    PUB_IP="$CUSTOM_IP"
    info "使用自定义入口地址: $PUB_IP"
else
    PUB_IP=$(get_public_ip || echo "YOUR_SERVER_IP")
    info "检测到公网 IP: $PUB_IP"
fi

write_client_outputs() {
    : > "$URI_FILE"
    chmod 600 "$URI_FILE"
    : > "$CLIENT_FILE"
    chmod 600 "$CLIENT_FILE"

    if $ENABLE_REALITY; then
        local reality_uri
        reality_uri="vless://${UUID}@${PUB_IP}:${PORT_REALITY}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${REALITY_SNI}&fp=chrome&pbk=${REALITY_PUB}&sid=${REALITY_SID}&type=tcp#reality${suffix}"
        {
            echo "=== VLESS Reality (TCP Vision) ==="
            echo "$reality_uri"
            echo ""
        } >> "$URI_FILE"

        cat >> "$CLIENT_FILE" <<EOF
[VLESS TCP Reality Vision]
Address: ${PUB_IP}
Port: ${PORT_REALITY}
UUID: ${UUID}
Flow: xtls-rprx-vision
SNI: ${REALITY_SNI}
PublicKey: ${REALITY_PUB}
ShortId: ${REALITY_SID}
Fingerprint: chrome
URI: ${reality_uri}

EOF
    fi

    if $ENABLE_XHTTP; then
        local enc_path xhttp_uri
        enc_path=$(url_encode "$XHTTP_PATH")
        xhttp_uri="vless://${UUID}@${PUB_IP}:${PORT_XHTTP}?encryption=none&security=reality&sni=${REALITY_SNI}&fp=chrome&pbk=${REALITY_PUB}&sid=${REALITY_SID}&type=xhttp&path=${enc_path}&mode=auto#xhttp${suffix}"
        {
            echo "=== VLESS Reality (XHTTP 多路复用) ==="
            echo "$xhttp_uri"
            echo ""
        } >> "$URI_FILE"

        cat >> "$CLIENT_FILE" <<EOF
[VLESS XHTTP Reality]
Address: ${PUB_IP}
Port: ${PORT_XHTTP}
UUID: ${UUID}
SNI: ${REALITY_SNI}
PublicKey: ${REALITY_PUB}
ShortId: ${REALITY_SID}
Fingerprint: chrome
Transport: xhttp
Path: ${XHTTP_PATH}
Mode: auto
URI: ${xhttp_uri}

EOF
    fi

    if $ENABLE_SS; then
        local ss_userinfo ss_encoded ss_b64
        ss_userinfo="${SS_METHOD}:${PSK_SS}"
        ss_encoded=$(url_encode "$ss_userinfo")
        ss_b64=$(printf "%s" "$ss_userinfo" | base64 -w0 2>/dev/null || printf "%s" "$ss_userinfo" | base64 | tr -d '\n')
        {
            echo "=== Shadowsocks (SS) ==="
            echo "ss://${ss_encoded}@${PUB_IP}:${PORT_SS}#ss${suffix}"
            echo "ss://${ss_b64}@${PUB_IP}:${PORT_SS}#ss${suffix}"
            echo ""
        } >> "$URI_FILE"
    fi
}

write_client_outputs

# -----------------------
# 安装 xconn 实时网站并发监控工具
XCONN_PATH="/usr/local/bin/xconn"
info "正在安装实时网站并发监控工具: $XCONN_PATH"

cat > "$XCONN_PATH" <<'XCONN_SCRIPT'
#!/usr/bin/env python3
import argparse
import collections
import json
import os
import queue
import re
import socket
import subprocess
import sys
import threading
import time

CONFIG_PATH = "/etc/xray/config.json"
LOG_PATH = "/var/log/xray.log"
ACCEPT_RE = re.compile(r"accepted (?:tcp|udp):([^:\s]+):(\d+)")
IP_RE = re.compile(r"^(?:\[::ffff:)?([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)\]?:(\d+)$")
IP6_RE = re.compile(r"^\[([0-9a-fA-F:]+)\]:(\d+)$")


def strip_ip(addr):
    m = IP_RE.match(addr)
    if m:
        return m.group(1), m.group(2)
    m6 = IP6_RE.match(addr)
    if m6:
        return m6.group(1), m6.group(2)
    if ":" in addr:
        h, p = addr.rsplit(":", 1)
        return h.strip("[]"), p
    return addr, ""


def load_xray_ports():
    ports = set()
    try:
        with open(CONFIG_PATH, "r") as f:
            cfg = json.load(f)
        for ib in cfg.get("inbounds", []):
            p = ib.get("port")
            if p is not None:
                ports.add(str(p))
    except Exception:
        pass
    return ports


class AsyncResolver:
    def __init__(self):
        self.log_pos = 0
        self.log_inode = None
        self.last_journal_ts = 0.0
        self.lock = threading.Lock()
        self.domain_seen = collections.Counter()
        self.queued_domains = set()
        self.queued_ptrs = set()
        self.ip_to_domains = collections.defaultdict(list)
        self.ptr_cache = {}
        self.dom_q = queue.Queue()
        self.ptr_q = queue.Queue()
        self.pending = 0
        for _ in range(6):
            threading.Thread(target=self._dom_worker, daemon=True).start()
        for _ in range(4):
            threading.Thread(target=self._ptr_worker, daemon=True).start()

    def _dom_worker(self):
        while True:
            dom = self.dom_q.get()
            try:
                ips = {info[4][0] for info in socket.getaddrinfo(dom, None, socket.AF_INET)}
                if ips:
                    with self.lock:
                        for ip in ips:
                            if dom not in self.ip_to_domains[ip]:
                                self.ip_to_domains[ip].append(dom)
            except Exception:
                pass
            finally:
                with self.lock:
                    self.pending = max(0, self.pending - 1)
                self.dom_q.task_done()

    def _ptr_worker(self):
        while True:
            ip = self.ptr_q.get()
            try:
                host = socket.gethostbyaddr(ip)[0]
                val = "" if host == ip else host
            except Exception:
                val = ""
            with self.lock:
                self.ptr_cache[ip] = val
            self.ptr_q.task_done()

    def _enqueue_hosts(self, hosts):
        if not hosts:
            return
        with self.lock:
            for host in hosts:
                self.domain_seen[host] += 1
            for host in reversed(hosts):
                if host not in self.queued_domains:
                    self.queued_domains.add(host)
                    self.pending += 1
                    self.dom_q.put(host)

    def _extract_hosts(self, lines):
        recent = []
        for line in lines:
            m = ACCEPT_RE.search(line)
            if not m:
                continue
            host = m.group(1)
            if re.match(r"^\d+\.\d+\.\d+\.\d+$", host) or ":" in host:
                continue
            recent.append(host)
        return recent

    def ingest_log(self):
        if os.path.exists(LOG_PATH) and os.path.getsize(LOG_PATH) > 0:
            st = os.stat(LOG_PATH)
            if self.log_inode != st.st_ino or st.st_size < self.log_pos:
                self.log_inode = st.st_ino
                self.log_pos = max(0, st.st_size - 65536)
            with open(LOG_PATH, "r", errors="ignore") as f:
                f.seek(self.log_pos)
                lines = f.readlines()
                self.log_pos = f.tell()
            self._enqueue_hosts(self._extract_hosts(lines))
            return

        # Fallback for systemd hosts using journalctl
        now = time.monotonic()
        if now - self.last_journal_ts < 2.0:
            return
        self.last_journal_ts = now
        try:
            out = subprocess.check_output(
                ["journalctl", "-u", "xray", "-n", "300", "--no-pager"],
                text=True, stderr=subprocess.DEVNULL, timeout=1.0,
            )
            self._enqueue_hosts(self._extract_hosts(out.splitlines()))
        except Exception:
            pass

    def wait_initial(self, max_wait=1.2):
        deadline = time.monotonic() + max_wait
        while time.monotonic() < deadline:
            with self.lock:
                if self.pending == 0:
                    return
            time.sleep(0.05)

    def label_for_ip(self, ip):
        with self.lock:
            doms = list(self.ip_to_domains.get(ip, ()))
            if doms:
                doms.sort(key=lambda d: self.domain_seen[d], reverse=True)
                return doms[0] if len(doms) == 1 else f"{doms[0]} (+{len(doms)-1})"
            if ip in self.ptr_cache:
                ptr = self.ptr_cache[ip]
                return f"{ptr} [PTR]" if ptr else ip
            if ip not in self.queued_ptrs:
                self.queued_ptrs.add(ip)
                self.ptr_q.put(ip)
        return ip


def snapshot(resolver, xray_ports, top_n):
    resolver.ingest_log()
    raw = subprocess.check_output(["ss", "-Hnta"], text=True, stderr=subprocess.DEVNULL)

    estab = in_xray = in_ssh = out_estab = syn_sent = tw = cw = 0
    out_by_site = collections.Counter()
    site_ips = collections.defaultdict(set)

    for line in raw.splitlines():
        parts = line.split()
        if len(parts) < 5:
            continue
        state, local, peer = parts[0], parts[3], parts[4]
        if state == "ESTAB":
            estab += 1
            _, lport = strip_ip(local)
            if lport in xray_ports:
                in_xray += 1
            elif lport == "22":
                in_ssh += 1
            else:
                out_estab += 1
                pip, _ = strip_ip(peer)
                label = resolver.label_for_ip(pip)
                out_by_site[label] += 1
                site_ips[label].add(pip)
        elif state == "SYN-SENT":
            syn_sent += 1
        elif state == "TIME-WAIT":
            tw += 1
        elif state == "CLOSE-WAIT":
            cw += 1

    now = time.strftime("%Y-%m-%d %H:%M:%S")
    port_desc = "/".join(sorted(xray_ports)) if xray_ports else "xray"
    lines = [
        f"[{now}] 总ESTAB={estab} (入站{port_desc}={in_xray}, 出站={out_estab}, SSH={in_ssh}) | SYN-SENT={syn_sent} | TIME-WAIT={tw} | CLOSE-WAIT={cw}",
        "-" * 90,
        "  并发  网站 / 域名                                         目标 IP",
    ]
    if not out_by_site:
        lines.append("  (当前无活跃出站连接)")
    else:
        for site, cnt in out_by_site.most_common(top_n):
            ips = sorted(site_ips[site])
            ip_str = ips[0] if len(ips) == 1 else f"{ips[0]} (+{len(ips)-1} IP)"
            lines.append(f"{cnt:>5}  {site:<50}  {ip_str}")
    return "\n".join(lines)


def main():
    p = argparse.ArgumentParser(description="实时查看 Xray 容器并发连接与各网站占用")
    p.add_argument("-n", "--interval", type=float, default=2.0, help="刷新间隔秒数(默认 2)")
    p.add_argument("-1", "--once", action="store_true", help="仅输出一次快照")
    p.add_argument("-t", "--top", type=int, default=20, help="显示前 N 个网站(默认 20)")
    args = p.parse_args()

    xray_ports = load_xray_ports()
    resolver = AsyncResolver()
    resolver.ingest_log()
    if args.once:
        resolver.wait_initial(1.2)
        print(snapshot(resolver, xray_ports, args.top))
        return
    try:
        resolver.wait_initial(0.3)
        while True:
            out = snapshot(resolver, xray_ports, args.top)
            sys.stdout.write("\033[H\033[J" + out + "\n")
            sys.stdout.flush()
            time.sleep(args.interval)
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
XCONN_SCRIPT

chmod 755 "$XCONN_PATH"
ln -sf "$XCONN_PATH" /usr/bin/xconn

# -----------------------
# 创建 xr 快捷管理面板
XR_PATH="/usr/local/bin/xr"
info "正在创建 xr 快捷管理面板: $XR_PATH"

cat > "$XR_PATH" <<'XR_SCRIPT'
#!/usr/bin/env bash
set -euo pipefail

umask 077

info() { echo -e "\033[1;34m[INFO]\033[0m $*"; }
warn() { echo -e "\033[1;33m[WARN]\033[0m $*"; }
err()  { echo -e "\033[1;31m[ERR]\033[0m $*" >&2; }

XRAY_BIN="/usr/local/bin/xray"
CONFIG_DIR="/etc/xray"
CONFIG_PATH="${CONFIG_DIR}/config.json"
CACHE_FILE="${CONFIG_DIR}/.config_cache"
PROTOCOL_FILE="${CONFIG_DIR}/.protocols"
URI_FILE="${CONFIG_DIR}/uris.txt"
CLIENT_FILE="/root/reality-client.txt"
SERVICE_NAME="xray"

CANDIDATE_SNIS=(
    "pypi.org"
    "dl-cdn.alpinelinux.org"
    "formulae.brew.sh"
    "crates.io"
    "cpan.org"
    "static.rust-lang.org"
    "rubygems.org"
    "deb.debian.org"
    "addons.mozilla.org"
)

detect_os() {
    if [ -f /etc/os-release ]; then
        # shellcheck disable=SC1091
        . /etc/os-release
        OS_ID="${ID:-}"
        OS_ID_LIKE="${ID_LIKE:-}"
    else
        OS_ID=""
        OS_ID_LIKE=""
    fi
    if echo "$OS_ID $OS_ID_LIKE" | grep -qi "alpine"; then
        OS="alpine"
    elif echo "$OS_ID $OS_ID_LIKE" | grep -Eqi "debian|ubuntu"; then
        OS="debian"
    elif echo "$OS_ID $OS_ID_LIKE" | grep -Eqi "centos|rhel|fedora|rocky|almalinux"; then
        OS="redhat"
    else
        OS="unknown"
    fi
}

detect_arch() {
    case "$(uname -m)" in
        x86_64|amd64)   XRAY_ARCH="64" ;;
        aarch64|arm64)  XRAY_ARCH="arm64-v8a" ;;
        armv7l|armv7)   XRAY_ARCH="arm32-v7a" ;;
        *) err "不支持的架构: $(uname -m)"; return 1 ;;
    esac
}

detect_os

service_start()   { [ "$OS" = "alpine" ] && rc-service "$SERVICE_NAME" start   || systemctl start "$SERVICE_NAME"; }
service_stop()    { [ "$OS" = "alpine" ] && rc-service "$SERVICE_NAME" stop    || systemctl stop "$SERVICE_NAME"; }
service_restart() { [ "$OS" = "alpine" ] && rc-service "$SERVICE_NAME" restart || systemctl restart "$SERVICE_NAME"; }
service_status()  { [ "$OS" = "alpine" ] && rc-service "$SERVICE_NAME" status  || systemctl status "$SERVICE_NAME" --no-pager; }

valid_port() { [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }
rand_port()  { shuf -i 10000-60000 -n 1 2>/dev/null || echo $((RANDOM % 50001 + 10000)); }
rand_pass()  { openssl rand -base64 16 | tr -d '\n\r'; }
url_encode() { printf "%s" "$1" | sed -e 's/%/%25/g' -e 's/:/%3A/g' -e 's/+/%2B/g' -e 's/\//%2F/g' -e 's/=/%3D/g'; }

get_public_ip() {
    local ip=""
    for url in "https://api.ipify.org" "https://ipinfo.io/ip" "https://ifconfig.me"; do
        ip=$(curl -4 -s --max-time 5 "$url" 2>/dev/null | tr -d '[:space:]' || true)
        if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            echo "$ip"
            return 0
        fi
    done
    echo "YOUR_SERVER_IP"
}

probe_sni_ms() {
    local host="$1" out verify app_s
    out=$(timeout 4 curl -4 -sS -I -o /dev/null -w '%{ssl_verify_result} %{time_appconnect}' --tlsv1.3 "https://${host}/" 2>/dev/null || true)
    verify=$(echo "$out" | awk '{print $1}')
    app_s=$(echo "$out" | awk '{print $2}')
    [ "${verify:-1}" = "0" ] && [ -n "${app_s:-}" ] || return 1
    timeout 4 openssl s_client -connect "${host}:443" -servername "$host" -alpn h2 -brief </dev/null 2>&1 \
        | grep -q "Protocol version: TLSv1.3" || return 1
    awk -v t="$app_s" 'BEGIN { printf "%d", t * 1000 }'
}

auto_select_sni() {
    info "正在实测非大厂候选 SNI..." >&2
    local best_host="" best_ms=999999 ms
    for h in "${CANDIDATE_SNIS[@]}"; do
        if ms=$(probe_sni_ms "$h"); then
            echo "  [OK] ${h} (${ms} ms)" >&2
            if [ "$ms" -lt "$best_ms" ]; then
                best_ms="$ms"
                best_host="$h"
            fi
        else
            echo "  [--] ${h} (不可达或不支持 TLSv1.3)" >&2
        fi
    done
    if [ -n "$best_host" ]; then
        info "自动选用最快 SNI: ${best_host} (${best_ms} ms)" >&2
        echo "$best_host"
    else
        echo "pypi.org"
    fi
}

read_config() {
    if [ ! -f "$CONFIG_PATH" ]; then
        err "未找到配置文件: $CONFIG_PATH"
        return 1
    fi
    ENABLE_SS=false
    ENABLE_REALITY=false
    ENABLE_XHTTP=false
    CUSTOM_IP=""
    # shellcheck disable=SC1090
    [ -f "$PROTOCOL_FILE" ] && . "$PROTOCOL_FILE"
    # shellcheck disable=SC1090
    [ -f "$CACHE_FILE" ] && . "$CACHE_FILE"

    if jq -e '.inbounds[] | select(.protocol=="vless" and .streamSettings.network=="tcp")' "$CONFIG_PATH" >/dev/null 2>&1; then
        ENABLE_REALITY=true
        REALITY_PORT=$(jq -r '.inbounds[] | select(.protocol=="vless" and .streamSettings.network=="tcp") | .port // empty' "$CONFIG_PATH" | head -n1)
        REALITY_UUID=$(jq -r '.inbounds[] | select(.protocol=="vless" and .streamSettings.network=="tcp") | .settings.clients[0].id // empty' "$CONFIG_PATH" | head -n1)
        REALITY_SNI=$(jq -r '.inbounds[] | select(.protocol=="vless" and .streamSettings.network=="tcp") | .streamSettings.realitySettings.serverNames[0] // empty' "$CONFIG_PATH" | head -n1)
        REALITY_SID=$(jq -r '.inbounds[] | select(.protocol=="vless" and .streamSettings.network=="tcp") | .streamSettings.realitySettings.shortIds[0] // empty' "$CONFIG_PATH" | head -n1)
    fi

    if jq -e '.inbounds[] | select(.protocol=="vless" and .streamSettings.network=="xhttp")' "$CONFIG_PATH" >/dev/null 2>&1; then
        ENABLE_XHTTP=true
        XHTTP_PORT=$(jq -r '.inbounds[] | select(.protocol=="vless" and .streamSettings.network=="xhttp") | .port // empty' "$CONFIG_PATH" | head -n1)
        XHTTP_PATH=$(jq -r '.inbounds[] | select(.protocol=="vless" and .streamSettings.network=="xhttp") | .streamSettings.xhttpSettings.path // "/"' "$CONFIG_PATH" | head -n1)
        REALITY_UUID=${REALITY_UUID:-$(jq -r '.inbounds[] | select(.protocol=="vless" and .streamSettings.network=="xhttp") | .settings.clients[0].id // empty' "$CONFIG_PATH" | head -n1)}
        REALITY_SNI=${REALITY_SNI:-$(jq -r '.inbounds[] | select(.protocol=="vless" and .streamSettings.network=="xhttp") | .streamSettings.realitySettings.serverNames[0] // empty' "$CONFIG_PATH" | head -n1)}
        REALITY_SID=${REALITY_SID:-$(jq -r '.inbounds[] | select(.protocol=="vless" and .streamSettings.network=="xhttp") | .streamSettings.realitySettings.shortIds[0] // empty' "$CONFIG_PATH" | head -n1)}
    fi

    [ -f "${CONFIG_DIR}/.reality_pub" ] && REALITY_PUB=$(tr -d '\r\n' < "${CONFIG_DIR}/.reality_pub")

    if jq -e '.inbounds[] | select(.protocol=="shadowsocks")' "$CONFIG_PATH" >/dev/null 2>&1; then
        ENABLE_SS=true
        SS_PORT=$(jq -r '.inbounds[] | select(.protocol=="shadowsocks") | .port // empty' "$CONFIG_PATH" | head -n1)
        SS_METHOD=$(jq -r '.inbounds[] | select(.protocol=="shadowsocks") | .settings.method // empty' "$CONFIG_PATH" | head -n1)
        SS_PSK=$(jq -r '.inbounds[] | select(.protocol=="shadowsocks") | .settings.password // empty' "$CONFIG_PATH" | head -n1)
    fi
}

apply_config_file() {
    local candidate="$1"
    chmod 600 "$candidate"
    if ! "$XRAY_BIN" run -test -config "$candidate" >/dev/null 2>&1; then
        err "Xray 配置校验失败，已放弃本次修改"
        rm -f "$candidate"
        return 1
    fi
    cp -a "$CONFIG_PATH" "${CONFIG_PATH}.bak"
    mv "$candidate" "$CONFIG_PATH"
    chmod 600 "$CONFIG_PATH"
    service_restart
    sleep 1
    service_status >/dev/null 2>&1 || { err "重启后服务状态异常"; return 1; }
}

generate_uris() {
    read_config || return 1
    local host suffix
    if [ -n "${CUSTOM_IP:-}" ]; then
        host="$CUSTOM_IP"
    else
        host=$(get_public_ip)
    fi
    suffix=$(cat "${CONFIG_DIR}/.node_suffix" 2>/dev/null || echo "")

    : > "$URI_FILE"
    chmod 600 "$URI_FILE"
    : > "$CLIENT_FILE"
    chmod 600 "$CLIENT_FILE"

    if [ "${ENABLE_REALITY:-false}" = "true" ]; then
        local reality_uri
        reality_uri="vless://${REALITY_UUID}@${host}:${REALITY_PORT}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${REALITY_SNI}&fp=chrome&pbk=${REALITY_PUB}&sid=${REALITY_SID}&type=tcp#reality${suffix}"
        {
            echo "=== VLESS Reality (TCP Vision) ==="
            echo "$reality_uri"
            echo ""
        } >> "$URI_FILE"
        cat >> "$CLIENT_FILE" <<EOF
[VLESS TCP Reality Vision]
Address: ${host}
Port: ${REALITY_PORT}
UUID: ${REALITY_UUID}
Flow: xtls-rprx-vision
SNI: ${REALITY_SNI}
PublicKey: ${REALITY_PUB}
ShortId: ${REALITY_SID}
Fingerprint: chrome
URI: ${reality_uri}

EOF
    fi

    if [ "${ENABLE_XHTTP:-false}" = "true" ]; then
        local enc_path xhttp_uri
        enc_path=$(url_encode "$XHTTP_PATH")
        xhttp_uri="vless://${REALITY_UUID}@${host}:${XHTTP_PORT}?encryption=none&security=reality&sni=${REALITY_SNI}&fp=chrome&pbk=${REALITY_PUB}&sid=${REALITY_SID}&type=xhttp&path=${enc_path}&mode=auto#xhttp${suffix}"
        {
            echo "=== VLESS Reality (XHTTP 多路复用) ==="
            echo "$xhttp_uri"
            echo ""
        } >> "$URI_FILE"
        cat >> "$CLIENT_FILE" <<EOF
[VLESS XHTTP Reality]
Address: ${host}
Port: ${XHTTP_PORT}
UUID: ${REALITY_UUID}
SNI: ${REALITY_SNI}
PublicKey: ${REALITY_PUB}
ShortId: ${REALITY_SID}
Fingerprint: chrome
Transport: xhttp
Path: ${XHTTP_PATH}
Mode: auto
URI: ${xhttp_uri}

EOF
    fi

    if [ "${ENABLE_SS:-false}" = "true" ]; then
        local ss_userinfo ss_encoded ss_b64
        ss_userinfo="${SS_METHOD}:${SS_PSK}"
        ss_encoded=$(url_encode "$ss_userinfo")
        ss_b64=$(printf "%s" "$ss_userinfo" | base64 -w0 2>/dev/null || printf "%s" "$ss_userinfo" | base64 | tr -d '\n')
        {
            echo "=== Shadowsocks (SS) ==="
            echo "ss://${ss_encoded}@${host}:${SS_PORT}#ss${suffix}"
            echo "ss://${ss_b64}@${host}:${SS_PORT}#ss${suffix}"
            echo ""
        } >> "$URI_FILE"
    fi
}

action_view_uri() {
    generate_uris || return 1
    echo ""
    cat "$URI_FILE"
    info "已同步保存至: $URI_FILE"
}

action_edit_config() {
    local tmp="${CONFIG_DIR}/config.edit.json"
    cp -a "$CONFIG_PATH" "$tmp"
    ${EDITOR:-nano} "$tmp" 2>/dev/null || vi "$tmp"
    if apply_config_file "$tmp"; then
        info "配置校验通过并已重启"
        generate_uris || true
    fi
}

action_reset_tcp_port() {
    read_config || return 1
    [ "${ENABLE_REALITY:-false}" = "true" ] || { err "VLESS TCP Vision 未启用"; return 1; }
    read -r -p "输入新的 TCP Vision 端口(回车保持 ${REALITY_PORT}): " new_port
    new_port="${new_port:-$REALITY_PORT}"
    valid_port "$new_port" || { err "无效端口: $new_port"; return 1; }
    local tmp="${CONFIG_DIR}/config.test.json"
    jq --argjson p "$new_port" '
        .inbounds |= map(if .protocol=="vless" and .streamSettings.network=="tcp" then .port = $p else . end)
    ' "$CONFIG_PATH" > "$tmp"
    apply_config_file "$tmp" && generate_uris && info "TCP Vision 端口已更新为: $new_port"
}

action_reset_xhttp_port() {
    read_config || return 1
    [ "${ENABLE_XHTTP:-false}" = "true" ] || { err "VLESS XHTTP 未启用"; return 1; }
    read -r -p "输入新的 XHTTP 端口(回车保持 ${XHTTP_PORT}): " new_port
    new_port="${new_port:-$XHTTP_PORT}"
    valid_port "$new_port" || { err "无效端口: $new_port"; return 1; }
    local tmp="${CONFIG_DIR}/config.test.json"
    jq --argjson p "$new_port" '
        .inbounds |= map(if .protocol=="vless" and .streamSettings.network=="xhttp" then .port = $p else . end)
    ' "$CONFIG_PATH" > "$tmp"
    apply_config_file "$tmp" && generate_uris && info "XHTTP 端口已更新为: $new_port"
}

action_reset_ss_port() {
    read_config || return 1
    [ "${ENABLE_SS:-false}" = "true" ] || { err "SS 未启用"; return 1; }
    read -r -p "输入新的 SS 端口(回车保持 ${SS_PORT}): " new_port
    new_port="${new_port:-$SS_PORT}"
    valid_port "$new_port" || { err "无效端口: $new_port"; return 1; }
    local tmp="${CONFIG_DIR}/config.test.json"
    jq --argjson p "$new_port" '
        .inbounds |= map(if .protocol=="shadowsocks" then .port = $p else . end)
    ' "$CONFIG_PATH" > "$tmp"
    apply_config_file "$tmp" && generate_uris && info "SS 端口已更新为: $new_port"
}

action_change_sni() {
    read_config || return 1
    if [ "${ENABLE_REALITY:-false}" != "true" ] && [ "${ENABLE_XHTTP:-false}" != "true" ]; then
        err "未启用任何 Reality 协议"
        return 1
    fi
    echo "当前 SNI: ${REALITY_SNI}"
    read -r -p "输入新的 Reality SNI(留空自动从非大厂列表测速选最快): " new_sni
    new_sni="$(echo "${new_sni:-}" | tr -d '[:space:]')"
    if [ -z "$new_sni" ]; then
        new_sni=$(auto_select_sni)
    else
        if ms=$(probe_sni_ms "$new_sni"); then
            info "SNI 校验通过: ${new_sni} (${ms} ms)"
        else
            warn "当前主机无法通过 TLSv1.3 访问 ${new_sni}，仍将继续写入"
        fi
    fi
    local tmp="${CONFIG_DIR}/config.test.json"
    jq --arg sni "$new_sni" '
        .inbounds |= map(
            if .protocol=="vless" and .streamSettings.security=="reality" then
                .streamSettings.realitySettings.target = ($sni + ":443")
                | .streamSettings.realitySettings.serverNames = [$sni]
            else . end
        )
    ' "$CONFIG_PATH" > "$tmp"
    if apply_config_file "$tmp"; then
        sed -i "s/^REALITY_SNI=.*/REALITY_SNI=${new_sni}/" "$CACHE_FILE" 2>/dev/null || true
        generate_uris
        info "Reality SNI 已切换为: $new_sni"
    fi
}

action_change_host() {
    read_config || return 1
    echo "当前自定义入口: ${CUSTOM_IP:-(自动检测出口IP)}"
    read -r -p "输入新的连接 IP/DDNS 域名(留空恢复自动检测): " new_host
    new_host="$(echo "${new_host:-}" | tr -d '[:space:]')"
    if grep -q '^CUSTOM_IP=' "$CACHE_FILE" 2>/dev/null; then
        sed -i "s|^CUSTOM_IP=.*|CUSTOM_IP=${new_host}|" "$CACHE_FILE"
    else
        echo "CUSTOM_IP=${new_host}" >> "$CACHE_FILE"
    fi
    generate_uris
    info "入口地址已更新并刷新链接"
}

action_logs() {
    if [ "$OS" = "alpine" ]; then
        tail -n 50 /var/log/xray.err /var/log/xray.log 2>/dev/null || true
    else
        journalctl -u "$SERVICE_NAME" -n 50 --no-pager
    fi
}

action_update() {
    detect_arch || return 1
    local zip_name="Xray-linux-${XRAY_ARCH}.zip"
    local base_url="https://github.com/XTLS/Xray-core/releases/latest/download"
    local tmp_dir
    tmp_dir=$(mktemp -d /tmp/xray-update.XXXXXX)
    trap 'rm -rf "$tmp_dir"' RETURN

    info "下载最新版 ${zip_name}..."
    curl -fL --retry 3 --connect-timeout 15 --max-time 180 -o "${tmp_dir}/${zip_name}" "${base_url}/${zip_name}"
    curl -fL --retry 3 --connect-timeout 15 --max-time 30 -o "${tmp_dir}/${zip_name}.dgst" "${base_url}/${zip_name}.dgst"

    local expected actual
    expected=$(awk '/^SHA2-256=/ {print $2; exit}' "${tmp_dir}/${zip_name}.dgst" | tr -d '\r\n ')
    [ -n "$expected" ] || expected=$(awk '/SHA256/ {print $NF; exit}' "${tmp_dir}/${zip_name}.dgst" | tr -d '\r\n ')
    actual=$(sha256sum "${tmp_dir}/${zip_name}" | awk '{print $1}')
    [ -n "$expected" ] && [ "$expected" = "$actual" ] || { err "SHA256 校验失败"; return 1; }

    unzip -qo "${tmp_dir}/${zip_name}" xray -d "$tmp_dir"
    if ! "${tmp_dir}/xray" run -test -config "$CONFIG_PATH" >/dev/null 2>&1; then
        err "新版本 Xray 无法通过当前配置校验，已放弃更新"
        return 1
    fi
    install -m 0755 "${tmp_dir}/xray" "$XRAY_BIN"
    ln -sf "$XRAY_BIN" /usr/bin/xray
    service_restart
    info "更新完成: $("$XRAY_BIN" version | head -n1)"
}

action_generate_relay() {
    read_config || return 1
    if [ "${ENABLE_SS:-false}" != "true" ]; then
        warn "本机尚未启用 SS 落地入站"
        read -r -p "是否现在为本机添加 SS 入站(aes-128-gcm)? (y/N): " add_ss
        [[ "${add_ss:-}" =~ ^[Yy]$ ]] || { info "已取消"; return 0; }
        read -r -p "请输入 SS 端口(留空随机 10000-60000): " u_port
        SS_PORT="${u_port:-$(rand_port)}"
        valid_port "$SS_PORT" || { err "无效端口"; return 1; }
        SS_METHOD="aes-128-gcm"
        SS_PSK=$(rand_pass)
        local tmp="${CONFIG_DIR}/config.test.json"
        jq --argjson p "$SS_PORT" --arg m "$SS_METHOD" --arg k "$SS_PSK" '
            .inbounds += [{
                tag: "ss-in",
                listen: "::",
                port: $p,
                protocol: "shadowsocks",
                settings: { method: $m, password: $k, network: "tcp,udp" }
            }]
        ' "$CONFIG_PATH" > "$tmp"
        apply_config_file "$tmp" || return 1
        sed -i 's/^ENABLE_SS=.*/ENABLE_SS=true/' "$PROTOCOL_FILE" 2>/dev/null || echo "ENABLE_SS=true" >> "$PROTOCOL_FILE"
        generate_uris || true
    fi

    local target_host="${CUSTOM_IP:-$(get_public_ip)}"
    local relay_sni="${REALITY_SNI:-pypi.org}"
    local relay_script="/tmp/xray-relay-install.sh"

    cat > "$relay_script" <<'RELAY_EOF'
#!/usr/bin/env bash
set -euo pipefail
umask 077

info() { echo -e "\033[1;34m[INFO]\033[0m $*"; }
err()  { echo -e "\033[1;31m[ERR]\033[0m $*" >&2; }
[ "$(id -u)" = "0" ] || { err "必须以 root 运行"; exit 1; }

. /etc/os-release 2>/dev/null || true
if echo "${ID:-} ${ID_LIKE:-}" | grep -qi alpine; then OS=alpine
elif echo "${ID:-} ${ID_LIKE:-}" | grep -Eqi "debian|ubuntu"; then OS=debian
else OS=redhat; fi

case "$(uname -m)" in
    x86_64|amd64)  ARCH="64" ;;
    aarch64|arm64) ARCH="arm64-v8a" ;;
    *) err "不支持架构: $(uname -m)"; exit 1 ;;
esac

case "$OS" in
    alpine) apk update && apk add --no-cache bash curl ca-certificates openssl openrc jq unzip ;;
    debian) apt-get update -y && apt-get install -y curl ca-certificates openssl jq unzip ;;
    *)      yum install -y curl ca-certificates openssl jq unzip ;;
esac

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
ZIP="Xray-linux-${ARCH}.zip"
URL="https://github.com/XTLS/Xray-core/releases/latest/download"
curl -fL -o "${TMP}/${ZIP}" "${URL}/${ZIP}"
curl -fL -o "${TMP}/${ZIP}.dgst" "${URL}/${ZIP}.dgst"
EXP=$(awk '/^SHA2-256=/ {print $2; exit}' "${TMP}/${ZIP}.dgst" | tr -d '\r\n ')
[ -n "$EXP" ] || EXP=$(awk '/SHA256/ {print $NF; exit}' "${TMP}/${ZIP}.dgst" | tr -d '\r\n ')
ACT=$(sha256sum "${TMP}/${ZIP}" | awk '{print $1}')
[ "$EXP" = "$ACT" ] || { err "SHA256 校验失败"; exit 1; }
unzip -qo "${TMP}/${ZIP}" xray -d "$TMP"
install -m 0755 "${TMP}/xray" /usr/local/bin/xray
ln -sf /usr/local/bin/xray /usr/bin/xray

UUID=$(/usr/local/bin/xray uuid)
KEYS=$(/usr/local/bin/xray x25519)
PK=$(printf '%s\n' "$KEYS" | awk -F': ' '/^Private ?[Kk]ey:/ {print $2; exit}' | tr -d '\r\n ')
PUB=$(printf '%s\n' "$KEYS" | awk -F': ' '/^(Password \(PublicKey\)|Public ?[Kk]ey):/ {print $2; exit}' | tr -d '\r\n ')
SID=$(openssl rand -hex 8)

read -r -p "请输入中转机监听端口(留空随机 20000-60000): " UPORT
LPORT="${UPORT:-$(shuf -i 20000-60000 -n 1 2>/dev/null || echo 20443)}"

mkdir -p /etc/xray && chmod 700 /etc/xray
jq -n \
    --argjson lport "$LPORT" \
    --arg uuid "$UUID" \
    --arg sni "__RELAY_SNI__" \
    --arg pk "$PK" \
    --arg sid "$SID" \
    --arg rhost "__TARGET_HOST__" \
    --argjson rport "__TARGET_PORT__" \
    --arg rmethod "__TARGET_METHOD__" \
    --arg rpass "__TARGET_PASS__" \
    '{
        log: { loglevel: "warning" },
        policy: { levels: { "0": { handshake: 4, connIdle: 60, uplinkOnly: 1, downlinkOnly: 1 } } },
        inbounds: [{
            tag: "vless-relay-in",
            listen: "::",
            port: $lport,
            protocol: "vless",
            settings: {
                clients: [{ id: $uuid, flow: "xtls-rprx-vision" }],
                decryption: "none"
            },
            streamSettings: {
                network: "tcp",
                security: "reality",
                realitySettings: {
                    show: false,
                    target: ($sni + ":443"),
                    xver: 0,
                    serverNames: [$sni],
                    privateKey: $pk,
                    shortIds: [$sid]
                }
            }
        }],
        outbounds: [
            {
                tag: "relay-out",
                protocol: "shadowsocks",
                settings: {
                    servers: [{ address: $rhost, port: $rport, method: $rmethod, password: $rpass }]
                }
            },
            { tag: "direct", protocol: "freedom", settings: {} }
        ],
        routing: {
            rules: [{ type: "field", inboundTag: ["vless-relay-in"], outboundTag: "relay-out" }]
        }
    }' > /etc/xray/config.json
chmod 600 /etc/xray/config.json
/usr/local/bin/xray run -test -config /etc/xray/config.json

if [ "$OS" = "alpine" ]; then
    cat > /etc/init.d/xray <<'SVC'
#!/sbin/openrc-run
name="xray"
command="/usr/local/bin/xray"
command_args="run -config /etc/xray/config.json"
pidfile="/run/xray.pid"
command_background="yes"
supervisor=supervise-daemon
supervise_daemon_args="--respawn-max 0 --respawn-delay 5"
depend() { need net; }
SVC
    chmod +x /etc/init.d/xray
    rc-update add xray default
    rc-service xray restart
else
    cat > /etc/systemd/system/xray.service <<'SYS'
[Unit]
Description=Xray Relay Server
After=network.target
[Service]
ExecStart=/usr/local/bin/xray run -config /etc/xray/config.json
Restart=on-failure
RestartSec=5s
LimitNOFILE=1048576
[Install]
WantedBy=multi-user.target
SYS
    systemctl daemon-reload
    systemctl enable xray
    systemctl restart xray
fi

RELAY_IP=$(curl -4 -s --max-time 5 https://api.ipify.org || echo "YOUR_RELAY_IP")
URI="vless://${UUID}@${RELAY_IP}:${LPORT}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=__RELAY_SNI__&fp=chrome&pbk=${PUB}&sid=${SID}&type=tcp#xray-relay"
echo "$URI" > /etc/xray/relay_uri.txt
chmod 600 /etc/xray/relay_uri.txt
info "中转节点部署完成:"
echo "$URI"
RELAY_EOF

    sed -i \
        -e "s|__TARGET_HOST__|${target_host}|g" \
        -e "s|\"__TARGET_PORT__\"|${SS_PORT}|g" \
        -e "s|__TARGET_METHOD__|${SS_METHOD}|g" \
        -e "s|__TARGET_PASS__|${SS_PSK}|g" \
        -e "s|__RELAY_SNI__|${relay_sni}|g" \
        "$relay_script"
    chmod 600 "$relay_script"
    info "中转机安装脚本已生成: $relay_script (请安全复制到中转机执行)"
}

action_uninstall() {
    read -r -p "确认完全卸载 Xray 及配置? (y/N): " confirm
    [[ "${confirm:-}" =~ ^[Yy]$ ]] || { info "已取消"; return 0; }
    service_stop 2>/dev/null || true
    if [ "$OS" = "alpine" ]; then
        rc-update del xray default 2>/dev/null || true
        rm -f /etc/init.d/xray
    else
        systemctl disable xray 2>/dev/null || true
        rm -f /etc/systemd/system/xray.service
        systemctl daemon-reload 2>/dev/null || true
    fi
    rm -rf /etc/xray /var/log/xray* /usr/local/bin/xray /usr/bin/xray /usr/local/bin/xr /usr/bin/xr /usr/local/bin/xconn /usr/bin/xconn /root/reality-client.txt
    info "Xray 已卸载完成"
}

show_menu() {
    read_config 2>/dev/null || true
    cat <<'MENU'

==========================
 Xray 管理面板 (快捷指令 xr)
==========================
1) 查看节点链接
2) 查看配置文件路径
3) 编辑配置文件 (保存自动校验)
4) 重置 TCP Vision 端口
5) 重置 XHTTP 端口
6) 更换 Reality SNI (支持自动测速)
7) 重置 SS 端口
8) 修改连接 IP / DDNS 域名
9) 实时查看网站并发 (xconn)
10) 启动服务
11) 停止服务
12) 重启服务
13) 查看状态
14) 查看最近日志
15) 更新 Xray-core
16) 生成中转线路机脚本 (出口本机 SS)
17) 卸载 Xray
0) 退出
==========================
MENU
}

while true; do
    show_menu
    read -r -p "请输入选项: " opt
    case "$opt" in
        0) exit 0 ;;
        1) action_view_uri ;;
        2) echo "$CONFIG_PATH" ;;
        3) action_edit_config ;;
        4) action_reset_tcp_port ;;
        5) action_reset_xhttp_port ;;
        6) action_change_sni ;;
        7) action_reset_ss_port ;;
        8) action_change_host ;;
        9) xconn -n 1 || true ;;
        10) service_start && info "已启动" ;;
        11) service_stop && info "已停止" ;;
        12) service_restart && info "已重启" ;;
        13) service_status ;;
        14) action_logs ;;
        15) action_update ;;
        16) action_generate_relay ;;
        17) action_uninstall; exit 0 ;;
        *) warn "无效选项: $opt" ;;
    esac
done
XR_SCRIPT

chmod 755 "$XR_PATH"
ln -sf "$XR_PATH" /usr/bin/xr

# -----------------------
# 最终输出
echo ""
echo "=========================================="
info "Xray-core 部署完成!"
echo "=========================================="
echo "  版本: $("$XRAY_BIN" version | head -n1)"
echo "  服务器: ${PUB_IP}"
$ENABLE_REALITY && echo "  VLESS TCP Vision 端口: ${PORT_REALITY} | SNI: ${REALITY_SNI}"
$ENABLE_XHTTP && echo "  VLESS XHTTP 端口: ${PORT_XHTTP} | 路径: ${XHTTP_PATH} | SNI: ${REALITY_SNI}"
$ENABLE_SS && echo "  Shadowsocks 端口: ${PORT_SS} | 加密: ${SS_METHOD}"
echo "  配置文件: ${CONFIG_PATH} (0600)"
echo "  服务文件: ${SERVICE_PATH}"
($ENABLE_REALITY || $ENABLE_XHTTP) && echo "  客户端文件: ${CLIENT_FILE} (0600)"
echo "  快捷命令: xr (管理面板) | xconn (实时网站并发监控)"
echo ""
info "客户端链接:"
cat "$URI_FILE"
echo "=========================================="
