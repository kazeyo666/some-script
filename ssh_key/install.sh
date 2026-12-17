#!/usr/bin/env sh
# 一键注入 SSH 公钥并配置密钥登录
# 兼容: Ubuntu / Debian / CentOS / RHEL / Rocky / Alma / Fedora / Alpine / OpenVZ & LXC NAT 机
#
# 用法:
#   curl -fsSL https://raw.githubusercontent.com/kazeyo666/some-script/main/ssh_key/install.sh | sh
#   # IPv6-only / 国内 NAT 机可用 jsDelivr CDN:
#   curl -fsSL https://cdn.jsdelivr.net/gh/kazeyo666/some-script@main/ssh_key/install.sh | sh
#
# 参数:
#   -u, --user <USER>         指定目标用户（默认当前用户）
#   -k, --url <URL>           自定义公钥 URL（默认拉取本仓库 ssh_key/id_rsa.pub，失败自动切镜像/兜底）
#   -d, --disable-password    直接禁用 SSH 密码登录（跳过交互询问）
#   -p, --keep-password       保留 SSH 密码登录（跳过交互询问）
#   --no-sshd                 仅写入 authorized_keys，不改动 sshd 配置
#   -h, --help                显示帮助信息

set -eu

DEFAULT_KEY_URL="https://raw.githubusercontent.com/kazeyo666/some-script/main/ssh_key/id_rsa.pub"
FALLBACK_KEY_URLS="
https://cdn.jsdelivr.net/gh/kazeyo666/some-script@main/ssh_key/id_rsa.pub
https://fastly.jsdelivr.net/gh/kazeyo666/some-script@main/ssh_key/id_rsa.pub
"
# 断网或受限 NAT 环境的内置兜底公钥（与 ssh_key/id_rsa.pub 同步）
EMBEDDED_FALLBACK_KEY="ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQDyawXd6cv+Cp6BvHDmnP4y4K1pSAiu80Uk6aT18o3Xj2/wVo/flPVTVRDbn7GFM6KLy0gaXhCAmjzU3dcI3hGVAsRh1hkSlZw4mFn7r180m2TwsHlO2mnPkSxe16cjvSRL3q2F9Xp8AYkwA8gyj7ivrpICSNNsrWHyRIz9L+jwEv7vUXgNM7tiftrEGiut1NUFR1Yo/ljNskXC/jCoB4j5znWdci5mGB8CzrjZHuSAzVLRKQfYBWWBmhzF+xjT/oLf14sCxRieyE+oYy07jy6tkUDqTCv871JIEvNG9ikJyarLAvu1/jLV7Yyp58vvHUYwar6BUC3yNWXLzAGyU8S4kljA1MJuEMflTeozw7K/mEz45lFA4YFm2r+i4/48iR4wnh1PoUzTAnpROPf2VdQ9AwJoeRGADN6OhmcK3xUJqdMoRuOSzEdpvCWTT4juSmka+w1P8eIPJ2/DZwH5J0hlKepGmHLV+IZhTB3HjAn0jOoIaxiZtDv3AW9TJLfk3HE="

KEY_URL="$DEFAULT_KEY_URL"
CUSTOM_URL=0
TARGET_USER=""
# ask | 0 (保留) | 1 (禁用)
DISABLE_PASSWORD="ask"
SKIP_SSHD=0

info() { printf '\033[1;34m[INFO]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*"; }
err()  { printf '\033[1;31m[ERR]\033[0m %s\n' "$*" >&2; }

usage() {
    cat <<EOF
用法: $0 [选项]

选项:
  -u, --user <USER>         指定目标用户（默认当前用户）
  -k, --url <URL>           自定义公钥 URL（默认: $DEFAULT_KEY_URL）
  -d, --disable-password    直接禁用 SSH 密码登录（跳过交互确认）
  -p, --keep-password       保留 SSH 密码登录（跳过交互确认，默认行为）
  --no-sshd                 仅写入 authorized_keys，不改动 sshd 配置
  -h, --help                显示本帮助
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        -u|--user)
            [ "$#" -ge 2 ] || { err "参数 $1 缺少用户名"; exit 1; }
            TARGET_USER="$2"
            shift 2
            ;;
        -k|--url)
            [ "$#" -ge 2 ] || { err "参数 $1 缺少 URL"; exit 1; }
            KEY_URL="$2"
            CUSTOM_URL=1
            shift 2
            ;;
        -d|--disable-password)
            DISABLE_PASSWORD=1
            shift
            ;;
        -p|--keep-password)
            DISABLE_PASSWORD=0
            shift
            ;;
        --no-sshd)
            SKIP_SSHD=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            err "未知参数: $1"
            usage >&2
            exit 1
            ;;
    esac
done

CURRENT_UID="$(id -u)"
CURRENT_USER="$(id -un)"
SUDO=""

if [ "$CURRENT_UID" -ne 0 ]; then
    if command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
        SUDO="sudo"
    fi
fi

has_root_priv() {
    [ "$CURRENT_UID" -eq 0 ] || [ -n "$SUDO" ]
}

if [ -z "$TARGET_USER" ]; then
    TARGET_USER="$CURRENT_USER"
fi

make_temp_file() {
    if command -v mktemp >/dev/null 2>&1; then
        mktemp 2>/dev/null && return 0
    fi
    tmp="/tmp/ssh_key_install.$$.$(date +%s 2>/dev/null || printf '0')"
    : > "$tmp"
    printf '%s\n' "$tmp"
}

resolve_user_home() {
    user="$1"
    if [ "$user" = "$CURRENT_USER" ] && [ -n "${HOME:-}" ] && [ -d "$HOME" ]; then
        printf '%s\n' "$HOME"
        return 0
    fi
    if command -v getent >/dev/null 2>&1; then
        entry="$(getent passwd "$user" 2>/dev/null || true)"
    else
        entry="$(awk -F: -v u="$user" '$1 == u {print; exit}' /etc/passwd 2>/dev/null || true)"
    fi
    [ -n "$entry" ] || return 1
    printf '%s\n' "$entry" | awk -F: '{print $6}'
}

resolve_user_group() {
    user="$1"
    id -gn "$user" 2>/dev/null || return 1
}

detect_os_name() {
    if [ -r /etc/os-release ]; then
        awk -F= '/^PRETTY_NAME=/{gsub(/^"|"$/,"",$2); print $2; exit}' /etc/os-release 2>/dev/null || true
    elif [ -r /etc/redhat-release ]; then
        cat /etc/redhat-release 2>/dev/null || true
    elif [ -r /etc/alpine-release ]; then
        printf 'Alpine Linux %s\n' "$(cat /etc/alpine-release 2>/dev/null || true)"
    else
        uname -s 2>/dev/null || printf 'Linux\n'
    fi
}

fetch_url() {
    url="$1"
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --connect-timeout 8 --max-time 20 "$url" 2>/dev/null
    elif command -v wget >/dev/null 2>&1; then
        wget -qO- -T 15 "$url" 2>/dev/null
    else
        return 127
    fi
}

is_valid_pubkey() {
    line="$1"
    key_type="$(printf '%s\n' "$line" | awk '{print $1}')"
    key_body="$(printf '%s\n' "$line" | awk '{print $2}')"
    case "$key_type" in
        ssh-rsa|ssh-ed25519|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521|sk-ssh-ed25519@openssh.com|sk-ecdsa-sha2-nistp256@openssh.com)
            ;;
        *)
            return 1
            ;;
    esac
    [ -n "$key_body" ] || return 1
    printf '%s' "$key_body" | grep -Eq '^[A-Za-z0-9+/=]{32,}$'
}

extract_valid_keys() {
    raw_content="$1"
    out_file="$2"
    : > "$out_file"
    printf '%s\n' "$raw_content" | tr -d '\r' | while IFS= read -r line; do
        trimmed="$(printf '%s' "$line" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
        case "$trimmed" in
            ""|\#*) continue ;;
        esac
        if is_valid_pubkey "$trimmed"; then
            printf '%s\n' "$trimmed" >> "$out_file"
        else
            warn "跳过无效公钥行: $(printf '%.40s' "$trimmed")..."
        fi
    done
    [ -s "$out_file" ]
}

fetch_valid_keys() {
    out_file="$1"
    raw=""

    info "尝试拉取公钥: $KEY_URL"
    if raw="$(fetch_url "$KEY_URL")"; then
        if extract_valid_keys "$raw" "$out_file"; then
            return 0
        fi
        warn "主地址返回内容不含有效公钥: $KEY_URL"
    else
        rc="$?"
        if [ "$rc" -eq 127 ] && [ "$CUSTOM_URL" -eq 1 ]; then
            err "未找到 curl 或 wget，无法下载自定义公钥 URL"
            return 1
        fi
        warn "主地址拉取失败: $KEY_URL"
    fi

    # 若使用自定义 URL，绝不静默替换为内置公钥
    if [ "$CUSTOM_URL" -eq 1 ]; then
        return 1
    fi

    # 默认地址失败时，依次尝试支持 IPv6 / CDN 的镜像（适配 IPv6-only 或国内 NAT 机）
    for mirror in $FALLBACK_KEY_URLS; do
        info "尝试备用镜像: $mirror"
        if raw="$(fetch_url "$mirror")"; then
            if extract_valid_keys "$raw" "$out_file"; then
                return 0
            fi
        fi
    done

    # 所有网络源均不可用时（例如受限内网 NAT 机），使用内置同源公钥兜底
    if [ -n "$EMBEDDED_FALLBACK_KEY" ]; then
        warn "所有远端地址拉取失败，已切换使用脚本内置公钥兜底"
        if extract_valid_keys "$EMBEDDED_FALLBACK_KEY" "$out_file"; then
            return 0
        fi
    fi

    return 1
}

ask_disable_password() {
    if [ "$DISABLE_PASSWORD" != "ask" ]; then
        return 0
    fi
    if [ -r /dev/tty ] && sh -c ': < /dev/tty' 2>/dev/null; then
        printf '\033[1;33m[?]\033[0m 是否移除 SSH 密码登录（仅允许密钥登录，默认 N 保留）？[y/N]: ' > /dev/tty
        ans=""
        IFS= read -r ans < /dev/tty || true
        case "$ans" in
            [yY]|[yY][eE][sS])
                DISABLE_PASSWORD=1
                ;;
            *)
                DISABLE_PASSWORD=0
                ;;
        esac
    else
        DISABLE_PASSWORD=0
        info "未检测到交互终端，按默认 N 保留 SSH 密码登录（如需自动移除请加 -d 参数）"
    fi
}

if [ "$TARGET_USER" != "$CURRENT_USER" ] && ! has_root_priv; then
    err "为其他用户 ($TARGET_USER) 注入公钥需要 root 权限（请使用 sudo 运行）"
    exit 1
fi

TARGET_HOME="$(resolve_user_home "$TARGET_USER" || true)"
if [ -z "$TARGET_HOME" ] || [ ! -d "$TARGET_HOME" ]; then
    err "无法找到用户 $TARGET_USER 的家目录"
    exit 1
fi

OS_NAME="$(detect_os_name)"
info "系统环境: $OS_NAME"
info "目标用户: $TARGET_USER ($TARGET_HOME)"

TMP_VALID="$(make_temp_file)"
TMP_STAGE="$(make_temp_file)"
trap 'rm -f "$TMP_VALID" "$TMP_STAGE"' EXIT HUP INT TERM

if ! fetch_valid_keys "$TMP_VALID"; then
    err "未能获取到有效的 SSH 公钥，已中止（未做任何修改）"
    exit 1
fi

SSH_DIR="$TARGET_HOME/.ssh"
AUTH_KEYS="$SSH_DIR/authorized_keys"

# 跨用户写入时借助 root 权限
USE_PRIV_FOR_KEYS=0
if [ "$TARGET_USER" != "$CURRENT_USER" ] && [ -n "$SUDO" ]; then
    USE_PRIV_FOR_KEYS=1
fi

run_key_cmd() {
    if [ "$USE_PRIV_FOR_KEYS" -eq 1 ]; then
        $SUDO "$@"
    else
        "$@"
    fi
}

umask 077
run_key_cmd mkdir -p "$SSH_DIR"
run_key_cmd chmod 700 "$SSH_DIR"
run_key_cmd touch "$AUTH_KEYS"
run_key_cmd chmod 600 "$AUTH_KEYS"

# 将现有 authorized_keys 拷贝到临时文件处理，再回写（兼容非 root + sudo 跨用户场景）
if [ "$USE_PRIV_FOR_KEYS" -eq 1 ]; then
    $SUDO cat "$AUTH_KEYS" > "$TMP_STAGE"
else
    cat "$AUTH_KEYS" > "$TMP_STAGE"
fi

# 原文件非空且末尾缺少换行符时补换行，避免拼接破坏公钥
if [ -s "$TMP_STAGE" ] && [ -n "$(tail -c 1 "$TMP_STAGE" 2>/dev/null || true)" ]; then
    printf '\n' >> "$TMP_STAGE"
fi

ADDED_COUNT=0
SKIPPED_COUNT=0

while IFS= read -r pubkey; do
    key_id="$(printf '%s\n' "$pubkey" | awk '{print $1 " " $2}')"
    if awk -v target="$key_id" '$1 " " $2 == target {found=1; exit} END {exit !found}' "$TMP_STAGE"; then
        SKIPPED_COUNT=$((SKIPPED_COUNT + 1))
    else
        printf '%s\n' "$pubkey" >> "$TMP_STAGE"
        ADDED_COUNT=$((ADDED_COUNT + 1))
    fi
done < "$TMP_VALID"

if [ "$ADDED_COUNT" -gt 0 ]; then
    if [ "$USE_PRIV_FOR_KEYS" -eq 1 ]; then
        $SUDO sh -c 'cat "$1" > "$2"' _ "$TMP_STAGE" "$AUTH_KEYS"
    else
        cat "$TMP_STAGE" > "$AUTH_KEYS"
    fi
fi

run_key_cmd chmod 600 "$AUTH_KEYS"

if [ "$CURRENT_UID" -eq 0 ] || [ "$USE_PRIV_FOR_KEYS" -eq 1 ]; then
    TARGET_GROUP="$(resolve_user_group "$TARGET_USER" || printf '%s' "$TARGET_USER")"
    run_key_cmd chown -R "$TARGET_USER:$TARGET_GROUP" "$SSH_DIR"
fi

if command -v restorecon >/dev/null 2>&1; then
    run_key_cmd restorecon -RF "$SSH_DIR" >/dev/null 2>&1 || true
fi

info "公钥注入完成: 新增 $ADDED_COUNT 条，已存在跳过 $SKIPPED_COUNT 条 ($AUTH_KEYS)"

# ========================
# sshd 配置与重载（兼容 systemd / ssh.socket / OpenRC / sysvinit / LXC & OpenVZ 容器）
# ========================
run_root() {
    if [ "$CURRENT_UID" -eq 0 ]; then
        "$@"
    else
        $SUDO "$@"
    fi
}

find_sshd_bin() {
    for p in "$(command -v sshd 2>/dev/null || true)" /usr/sbin/sshd /sbin/sshd /usr/local/sbin/sshd; do
        if [ -n "$p" ] && [ -x "$p" ]; then
            printf '%s\n' "$p"
            return 0
        fi
    done
    return 1
}

dump_sshd_effective_config() {
    sshd_bin="$1"
    user_ctx="$2"
    out=""
    if out="$(run_root "$sshd_bin" -T 2>/dev/null)"; then
        printf '%s\n' "$out"
        return 0
    fi
    # 兼容包含 Match 块的老版 OpenSSH（如 CentOS 7 / Debian 9）
    if out="$(run_root "$sshd_bin" -T -C "user=${user_ctx},host=localhost,addr=127.0.0.1" 2>/dev/null)"; then
        printf '%s\n' "$out"
        return 0
    fi
    return 1
}

test_sshd_config() {
    sshd_bin="$1"
    if err_msg="$(run_root "$sshd_bin" -t 2>&1)"; then
        return 0
    fi
    # Debian/Ubuntu 容器镜像常见 /run/sshd 缺失导致 sshd -t 失败
    case "$err_msg" in
        *"/run/sshd"*|*"/var/run/sshd"*)
            run_root mkdir -p /run/sshd 2>/dev/null || true
            run_root chmod 0755 /run/sshd 2>/dev/null || true
            if err_msg="$(run_root "$sshd_bin" -t 2>&1)"; then
                return 0
            fi
            ;;
    esac
    err "sshd -t 校验报错: $err_msg"
    return 1
}

reload_sshd() {
    # 仅在确实由 systemd 启动的宿主机/容器中使用 systemctl（避开 LXC/OpenVZ 误报）
    if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
        if run_root systemctl is-active --quiet sshd.service 2>/dev/null; then
            run_root systemctl reload sshd.service 2>/dev/null || run_root systemctl restart sshd.service
            return 0
        elif run_root systemctl is-active --quiet ssh.service 2>/dev/null; then
            run_root systemctl reload ssh.service 2>/dev/null || run_root systemctl restart ssh.service
            return 0
        elif run_root systemctl is-active --quiet ssh.socket 2>/dev/null; then
            # Ubuntu 22.10+ / 24.04 默认 socket activation，新连接自动加载最新 sshd_config
            run_root systemctl reload-or-restart ssh.service 2>/dev/null || run_root systemctl daemon-reload 2>/dev/null || true
            return 0
        elif run_root systemctl is-enabled --quiet sshd.service 2>/dev/null; then
            run_root systemctl restart sshd.service
            return 0
        elif run_root systemctl is-enabled --quiet ssh.service 2>/dev/null; then
            run_root systemctl restart ssh.service
            return 0
        fi
    fi

    # Alpine OpenRC
    if command -v rc-service >/dev/null 2>&1; then
        if run_root rc-service sshd status >/dev/null 2>&1; then
            run_root rc-service sshd reload 2>/dev/null || run_root rc-service sshd restart
            return 0
        fi
    fi

    # SysV init (CentOS 6 / 老版 Debian / Ubuntu / OpenVZ)
    if command -v service >/dev/null 2>&1; then
        if run_root service sshd reload 2>/dev/null || run_root service ssh reload 2>/dev/null || \
           run_root service sshd restart 2>/dev/null || run_root service ssh restart 2>/dev/null; then
            return 0
        fi
    fi

    if [ -x /etc/init.d/sshd ]; then
        run_root /etc/init.d/sshd reload 2>/dev/null || run_root /etc/init.d/sshd restart
        return 0
    elif [ -x /etc/init.d/ssh ]; then
        run_root /etc/init.d/ssh reload 2>/dev/null || run_root /etc/init.d/ssh restart
        return 0
    fi

    # 极简容器/NAT 机兜底：仅向主 sshd PID 发 HUP，绝不误杀当前会话子进程
    for pid_file in /run/sshd.pid /var/run/sshd.pid; do
        if [ -r "$pid_file" ]; then
            sshd_pid="$(cat "$pid_file" 2>/dev/null || true)"
            if [ -n "$sshd_pid" ] && run_root kill -0 "$sshd_pid" 2>/dev/null; then
                run_root kill -HUP "$sshd_pid"
                return 0
            fi
        fi
    done

    return 1
}

set_sshd_option_in_file() {
    file="$1"
    key="$2"
    val="$3"
    tmp_edit="$(make_temp_file)"

    if run_root grep -Eq "^[[:space:]]*#?[[:space:]]*${key}[[:space:]]+" "$file"; then
        # 仅替换首个匹配项（OpenSSH 遵循 first-match-wins），并注释后续同名激活项
        run_root awk -v k="$key" -v v="$val" '
            BEGIN { replaced = 0 }
            $0 ~ "^[[:space:]]*#?[[:space:]]*" k "[[:space:]]+" {
                if (!replaced) {
                    print k " " v
                    replaced = 1
                } else if ($0 ~ "^[[:space:]]*" k "[[:space:]]+") {
                    print "# " $0
                } else {
                    print $0
                }
                next
            }
            { print $0 }
        ' "$file" > "$tmp_edit"
    else
        # 插入到文件顶部，避免落入末尾可能存在的 Match 块
        {
            printf '%s %s\n' "$key" "$val"
            run_root cat "$file"
        } > "$tmp_edit"
    fi

    run_root cp "$tmp_edit" "$file"
    rm -f "$tmp_edit"
}

detect_ssh_ports() {
    sshd_cfg="$1"
    effective_dump="$2"
    ports=""

    if [ -n "$effective_dump" ]; then
        ports="$(printf '%s\n' "$effective_dump" | awk '$1 == "port" {print $2}' | tr '\n' ' ' | sed 's/[[:space:]]*$//')"
    fi
    if [ -z "$ports" ] && [ -r "$sshd_cfg" ]; then
        ports="$(awk '/^[[:space:]]*Port[[:space:]]+/ {print $2}' "$sshd_cfg" 2>/dev/null | tr '\n' ' ' | sed 's/[[:space:]]*$//')"
    fi
    if [ -z "$ports" ]; then
        ports="22"
    fi
    printf '%s\n' "$ports"
}

is_private_ipv4() {
    ip="$1"
    case "$ip" in
        10.*|127.*|169.254.*|192.168.*) return 0 ;;
        172.1[6-9].*|172.2[0-9].*|172.3[0-1].*) return 0 ;;
        100.6[4-9].*|100.[7-9][0-9].*|100.1[0-1][0-9].*|100.12[0-7].*) return 0 ;;
        *) return 1 ;;
    esac
}

print_connection_hints() {
    sshd_cfg="$1"
    effective_dump="$2"
    ports="$(detect_ssh_ports "$sshd_cfg" "$effective_dump")"

    ipv4_list=""
    ipv6_list=""
    if command -v ip >/dev/null 2>&1; then
        # 不使用 -o 参数，确保同时兼容 iproute2 与 Alpine BusyBox ip
        ipv4_list="$(ip -4 addr show scope global 2>/dev/null | awk '$1 == "inet" {sub(/\/.*/,"",$2); print $2}' || true)"
        ipv6_list="$(ip -6 addr show scope global 2>/dev/null | awk '$1 == "inet6" {sub(/\/.*/,"",$2); print $2}' | grep -Ev '^(fc|fd|fe80)' || true)"
    elif command -v ifconfig >/dev/null 2>&1; then
        ipv4_list="$(ifconfig 2>/dev/null | awk '/inet / {sub(/^addr:/,"",$2); if ($2 !~ /^127\./) print $2}' || true)"
    elif command -v hostname >/dev/null 2>&1; then
        ipv4_list="$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+\.' || true)"
    fi

    has_public_v4=0
    has_private_v4=0
    for ip in $ipv4_list; do
        if is_private_ipv4 "$ip"; then
            has_private_v4=1
        else
            has_public_v4=1
        fi
    done

    info "当前 sshd 监听端口: $ports（脚本未修改原有端口配置）"
    if [ "$has_private_v4" -eq 1 ] && [ "$has_public_v4" -eq 0 ]; then
        info "检测到本机 IPv4 为内网/NAT 地址，请使用服务商分配的【公网 NAT IP + 映射端口】连接测试"
    fi
    if [ -z "$ipv4_list" ] && [ -n "$ipv6_list" ]; then
        info "检测到本机为 IPv6-only 环境，请使用 IPv6 地址连接测试"
    fi
}

configure_sshd() {
    SSHD_CONFIG="/etc/ssh/sshd_config"
    if [ ! -f "$SSHD_CONFIG" ]; then
        if [ -d /etc/dropbear ]; then
            warn "检测到 Dropbear SSH 环境（无 $SSHD_CONFIG）；公钥已写入 $AUTH_KEYS，Dropbear 如需使用请同步至 /etc/dropbear/authorized_keys"
        else
            warn "未找到 $SSHD_CONFIG，跳过 sshd 配置"
        fi
        return 0
    fi

    SSHD_BIN="$(find_sshd_bin || true)"
    if [ -z "$SSHD_BIN" ]; then
        warn "未找到 sshd 可执行文件，跳过 sshd 配置"
        return 0
    fi

    EFFECTIVE_BEFORE="$(dump_sshd_effective_config "$SSHD_BIN" "$TARGET_USER" || true)"

    # 检查是否支持 KbdInteractiveAuthentication（OpenSSH 8.7+）
    SUPPORTS_KBD=0
    if [ -n "$EFFECTIVE_BEFORE" ] && printf '%s\n' "$EFFECTIVE_BEFORE" | grep -qi '^kbdinteractiveauthentication '; then
        SUPPORTS_KBD=1
    fi

    # 若目标用户为 root 且当前显式禁止了 root 登录，自动允许 root 密钥登录（without-password 兼容 OpenSSH 5.3 ~ 9.x）
    FIX_ROOT_LOGIN=0
    if [ "$TARGET_USER" = "root" ] && [ -n "$EFFECTIVE_BEFORE" ]; then
        if printf '%s\n' "$EFFECTIVE_BEFORE" | grep -qi '^permitrootlogin no$'; then
            FIX_ROOT_LOGIN=1
        fi
    fi

    # 优先判断 sshd_config 是否在首条有效指令处 Include /etc/ssh/sshd_config.d/*.conf
    USE_DROPIN=0
    DROPIN_DIR="/etc/ssh/sshd_config.d"
    DROPIN_FILE="$DROPIN_DIR/00-ssh-key-login.conf"
    if [ -d "$DROPIN_DIR" ] && run_root grep -Eq '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' "$SSHD_CONFIG"; then
        first_line="$(run_root awk '/^[[:space:]]*$/ || /^[[:space:]]*#/ {next} {print; exit}' "$SSHD_CONFIG")"
        case "$first_line" in
            Include*"/etc/ssh/sshd_config.d/*.conf"*)
                USE_DROPIN=1
                ;;
        esac
    fi

    if [ "$USE_DROPIN" -eq 1 ]; then
        BACKUP_FILE=""
        if [ -f "$DROPIN_FILE" ]; then
            BACKUP_FILE="${DROPIN_FILE}.bak.$(date +%Y%m%d%H%M%S)"
            run_root cp -p "$DROPIN_FILE" "$BACKUP_FILE"
        fi

        TMP_DROPIN="$(make_temp_file)"
        {
            printf '# Managed by some-script/ssh_key/install.sh\n'
            printf 'PubkeyAuthentication yes\n'
            if [ "$FIX_ROOT_LOGIN" -eq 1 ]; then
                printf 'PermitRootLogin without-password\n'
            fi
            if [ "$DISABLE_PASSWORD" -eq 1 ]; then
                printf 'PasswordAuthentication no\n'
                if [ "$SUPPORTS_KBD" -eq 1 ]; then
                    printf 'KbdInteractiveAuthentication no\n'
                else
                    printf 'ChallengeResponseAuthentication no\n'
                fi
            fi
        } > "$TMP_DROPIN"

        run_root cp "$TMP_DROPIN" "$DROPIN_FILE"
        rm -f "$TMP_DROPIN"
        run_root chmod 600 "$DROPIN_FILE"

        if ! test_sshd_config "$SSHD_BIN"; then
            err "sshd 配置校验失败，正在回滚 $DROPIN_FILE"
            if [ -n "$BACKUP_FILE" ]; then
                run_root mv "$BACKUP_FILE" "$DROPIN_FILE"
            else
                run_root rm -f "$DROPIN_FILE"
            fi
            exit 1
        fi
        [ -n "$BACKUP_FILE" ] && run_root rm -f "$BACKUP_FILE"
        info "已写入 sshd 配置: $DROPIN_FILE"
    else
        BACKUP_FILE="${SSHD_CONFIG}.bak.$(date +%Y%m%d%H%M%S)"
        run_root cp -p "$SSHD_CONFIG" "$BACKUP_FILE"

        set_sshd_option_in_file "$SSHD_CONFIG" "PubkeyAuthentication" "yes"
        if [ "$FIX_ROOT_LOGIN" -eq 1 ]; then
            set_sshd_option_in_file "$SSHD_CONFIG" "PermitRootLogin" "without-password"
        fi
        if [ "$DISABLE_PASSWORD" -eq 1 ]; then
            set_sshd_option_in_file "$SSHD_CONFIG" "PasswordAuthentication" "no"
            if [ "$SUPPORTS_KBD" -eq 1 ]; then
                set_sshd_option_in_file "$SSHD_CONFIG" "KbdInteractiveAuthentication" "no"
            else
                set_sshd_option_in_file "$SSHD_CONFIG" "ChallengeResponseAuthentication" "no"
            fi
        fi

        if ! test_sshd_config "$SSHD_BIN"; then
            err "sshd 配置校验失败，正在回滚 $SSHD_CONFIG"
            run_root mv "$BACKUP_FILE" "$SSHD_CONFIG"
            exit 1
        fi
        info "已更新 $SSHD_CONFIG（原备份: $BACKUP_FILE）"
    fi

    if [ "$FIX_ROOT_LOGIN" -eq 1 ]; then
        info "检测到目标用户为 root 且原配置禁止 root 登录，已调整为 PermitRootLogin without-password（仅允许密钥）"
    fi

    if reload_sshd; then
        info "sshd 已重载生效"
    else
        warn "未能自动重载 sshd，请手动执行重启/重载命令（如 systemctl reload sshd / service ssh reload / rc-service sshd reload）"
    fi

    EFFECTIVE_AFTER="$(dump_sshd_effective_config "$SSHD_BIN" "$TARGET_USER" || true)"
    if [ -n "$EFFECTIVE_AFTER" ]; then
        eff_pub="$(printf '%s\n' "$EFFECTIVE_AFTER" | awk '$1 == "pubkeyauthentication" {print $2; exit}')"
        eff_pwd="$(printf '%s\n' "$EFFECTIVE_AFTER" | awk '$1 == "passwordauthentication" {print $2; exit}')"
        info "当前 sshd 生效状态: PubkeyAuthentication=${eff_pub:-unknown}, PasswordAuthentication=${eff_pwd:-unknown}"
        if [ "$DISABLE_PASSWORD" -eq 1 ] && [ "${eff_pwd:-}" = "yes" ]; then
            warn "检测到 PasswordAuthentication 实际仍为 yes，可能被其他高优先级配置覆盖，请检查 /etc/ssh/sshd_config.d/ 及 $SSHD_CONFIG"
        fi
    fi

    print_connection_hints "$SSHD_CONFIG" "$EFFECTIVE_AFTER"
}

if [ "$SKIP_SSHD" -eq 1 ]; then
    info "已指定 --no-sshd，跳过 sshd 配置"
elif ! has_root_priv; then
    if [ "$DISABLE_PASSWORD" = "1" ]; then
        warn "当前非 root 且无免密 sudo，无法修改 sshd 配置以禁用密码登录；请使用 sudo 重新运行"
    else
        info "当前非 root 且无免密 sudo，已跳过 sshd 配置（公钥已注入；如需修改/禁用密码登录请用 sudo 重新运行）"
    fi
else
    ask_disable_password
    configure_sshd
fi

if [ "$DISABLE_PASSWORD" = "1" ] && has_root_priv && [ "$SKIP_SSHD" -eq 0 ]; then
    warn "已移除 SSH 密码登录！请保持当前终端不断开，另开新窗口确认密钥登录成功后再退出。"
fi
