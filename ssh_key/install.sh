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
#   -d, --disable-password    确认已用密钥登录后，全局禁用 SSH 密码登录
#   -p, --keep-password       保持当前密码认证设置（跳过交互询问）
#   --allow-root              允许原本被禁止的 root 使用密钥登录（仅限目标为 root）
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

DEFAULT_FP="SHA256:K5+FE2YlGJLTnU4+MLdRmPlt28zNfrSP+QgZmEXM4Ek"
ALLOW_ROOT=0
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
  -d, --disable-password    确认已用密钥登录后，全局禁用 SSH 密码登录（跳过询问）
  -p, --keep-password       保持当前密码认证设置（跳过交互确认，默认行为）
  --allow-root              允许原本被禁止的 root 使用密钥登录（仅限目标为 root）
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
        --allow-root)
            ALLOW_ROOT=1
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

if [ "$ALLOW_ROOT" = 1 ] && [ "$TARGET_USER" != root ]; then
    err "--allow-root 仅适用于 root"
    exit 1
fi
if [ "$SKIP_SSHD" = 1 ] || ! has_root_priv; then
    if [ "$DISABLE_PASSWORD" = 1 ] || [ "$ALLOW_ROOT" = 1 ]; then
        err "修改登录策略需要 root 或免密 sudo，且不能与 --no-sshd 同用"
        exit 1
    fi
fi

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
        curl -fsSL --connect-timeout 8 --max-time 20 -- "$url" 2>/dev/null
    elif command -v wget >/dev/null 2>&1; then
        wget -qO- -T 15 -- "$url" 2>/dev/null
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
    # 只校验实际将被 sshd 读取的类型和密钥，避免将注释中的公钥误判为有效。
    details="$(printf '%s %s\n' "$key_type" "$key_body" | ssh-keygen -lf - 2>/dev/null)" || return 1
    if [ "$CUSTOM_URL" = 0 ] && [ "$(printf '%s\n' "$details" | awk '{print $2}')" != "$DEFAULT_FP" ]; then
        err "默认公钥指纹不匹配，拒绝安装"
        return 1
    fi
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
        printf '\033[1;33m[?]\033[0m 请先在新窗口验证密钥登录。已验证并确认全局禁用密码和键盘交互认证吗（默认 N 不变）？[y/N]: ' > /dev/tty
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
        info "未检测到交互终端，按默认 N 保持当前密码认证设置（如需自动移除请加 -d 参数）"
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

umask 077
command -v ssh-keygen >/dev/null 2>&1 || { err "需要 ssh-keygen 校验公钥"; exit 1; }
TMP_FILE="$(mktemp)"
trap 'rm -f "$TMP_FILE"' EXIT
trap 'exit 1' HUP INT TERM

if ! fetch_valid_keys "$TMP_FILE"; then
    err "未能获取到有效的 SSH 公钥，已中止（未做任何修改）"
    exit 1
fi

# 文件操作始终以目标用户身份执行，避免 root 跟随用户控制的链接。
install_keys() {
    if [ "$TARGET_USER" = "$CURRENT_USER" ]; then
        sh -s -- "$@"
    elif [ -n "$SUDO" ]; then
        sudo -n -u "$TARGET_USER" -- sh -s -- "$@"
    elif command -v runuser >/dev/null 2>&1; then
        runuser -u "$TARGET_USER" -- sh -s -- "$@"
    else
        su -s /bin/sh -c 'exec sh -s -- "$1" "$2"' "$TARGET_USER" sh "$@"
    fi
}

install_keys "$TARGET_HOME" "$(cat "$TMP_FILE")" <<'INSTALL_KEYS'
set -eu
umask 077
cd "$1"
if [ -L .ssh ] || [ -L .ssh/authorized_keys ]; then
    echo "拒绝写入符号链接" >&2
    exit 1
fi
mkdir -p .ssh
cd .ssh
chmod 700 .
stage="$(mktemp ./.authorized_keys.XXXXXXXX)"
trap 'rm -f "$stage"' EXIT
trap 'exit 1' HUP INT TERM
if [ -e authorized_keys ]; then
    [ -f authorized_keys ] || exit 1
    cat authorized_keys > "$stage"
    if [ -s "$stage" ] && [ -n "$(tail -c 1 "$stage")" ]; then
        printf '\n' >> "$stage"
    fi
fi

added=0
skipped=0
while IFS= read -r pubkey; do
    body="$(printf '%s\n' "$pubkey" | awk '{print $2}')"
    # 带 from=、command= 等选项的密钥也算已存在，不追加无约束副本。
    if awk -v body="$body" '
        /^[[:space:]]*#/ {next}
        {for (i=2; i<=NF; i++) if ($i == body && $(i-1) ~ /^(ssh-|ecdsa-|sk-)/) {found=1; exit}}
        END {exit !found}' "$stage"; then
        skipped=$((skipped + 1))
    else
        printf '%s\n' "$pubkey" >> "$stage"
        added=$((added + 1))
    fi
done <<KEYS
$2
KEYS
if [ "$added" -gt 0 ]; then
    chmod 600 "$stage"
    mv -f "$stage" authorized_keys
else
    chmod 600 authorized_keys
fi
if command -v restorecon >/dev/null 2>&1; then
    restorecon . authorized_keys 2>/dev/null || true
fi
printf '公钥写入完成：新增 %s 条，跳过 %s 条\n' "$added" "$skipped"
INSTALL_KEYS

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
    addr="${SSH_CONNECTION:-}"
    addr="${addr%% *}"
    addr="${addr:-127.0.0.1}"
    run_root "$sshd_bin" -T -C "user=${user_ctx},host=$addr,addr=$addr"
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
    if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
        for unit in sshd.service ssh.service; do
            if run_root systemctl is-active --quiet "$unit" 2>/dev/null; then
                run_root systemctl reload "$unit"
                return $?
            fi
        done
        if run_root systemctl is-active --quiet ssh.socket 2>/dev/null; then
            # 服务尚未启动，下一次连接才会读取配置。
            info "ssh.socket 已激活，新连接将加载配置"
            return 0
        fi
        return 1
    fi

    if command -v rc-service >/dev/null 2>&1 && run_root rc-service sshd status >/dev/null 2>&1; then
        run_root rc-service sshd reload
        return $?
    fi
    if command -v service >/dev/null 2>&1; then
        run_root service sshd reload 2>/dev/null || run_root service ssh reload
        return $?
    fi
    for init in /etc/init.d/sshd /etc/init.d/ssh; do
        if [ -x "$init" ]; then
            run_root "$init" reload
            return $?
        fi
    done

    # 极简容器/NAT 机兜底：仅向主 sshd PID 发 HUP，绝不误杀当前会话子进程
    for pid_file in /run/sshd.pid /var/run/sshd.pid; do
        if [ -r "$pid_file" ]; then
            sshd_pid="$(cat "$pid_file" 2>/dev/null || true)"
            case "$sshd_pid" in ""|*[!0-9]*|0|1) continue ;; esac
            if [ "$(cat "/proc/$sshd_pid/comm" 2>/dev/null)" = sshd ]; then
                run_root kill -HUP "$sshd_pid"
                return $?
            fi
        fi
    done

    return 1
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

check_login_policy() {
    effective="$(dump_sshd_effective_config "$SSHD_BIN" "$TARGET_USER")" || return 1
    printf '%s\n' "$effective" | awk -v disable="$DISABLE_PASSWORD" -v root="$TARGET_USER" -v home="$TARGET_HOME" '
        $1=="pubkeyauthentication" {pub=$2}
        $1=="passwordauthentication" {pwd=$2}
        $1=="kbdinteractiveauthentication" || $1=="challengeresponseauthentication" {kbd=$2}
        $1=="permitrootlogin" {permit=$2}
        $1=="authorizedkeysfile" {
            for (i=2; i<=NF; i++)
                if ($i==".ssh/authorized_keys" || $i=="%h/.ssh/authorized_keys" || $i==home "/.ssh/authorized_keys") path=1
        }
        $1=="authenticationmethods" {
            for (i=2; i<=NF; i++) if ($i=="any" || $i=="publickey") single=1
        }
        END {
            if (pub!="yes" || !path || (root=="root" && (permit=="no" || permit=="forced-commands-only"))) exit 1
            if (disable && (pwd!="no" || kbd!="no" || !single)) exit 1
        }'
}

rollback_config() {
    if [ -n "$backup" ]; then
        run_root mv -f "$backup" "$dest" || { err "回滚失败，备份位于 $backup"; return 1; }
    else
        run_root rm -f "$dest" || return 1
    fi
    err "已撤销对 $dest 的修改"
}

configure_sshd() {
    SSHD_CONFIG="/etc/ssh/sshd_config"
    SSHD_BIN="$(find_sshd_bin || true)"
    if [ ! -f "$SSHD_CONFIG" ] || [ -z "$SSHD_BIN" ]; then
        warn "未找到 OpenSSH 服务或配置，仅写入了公钥"
        if [ "$DISABLE_PASSWORD" = 1 ] || [ "$ALLOW_ROOT" = 1 ]; then exit 1; fi
        return 0
    fi

    test_sshd_config "$SSHD_BIN"
    before="$(dump_sshd_effective_config "$SSHD_BIN" "$TARGET_USER")"
    if [ "$TARGET_USER" = root ] && printf '%s\n' "$before" | grep -q '^permitrootlogin no$'; then
        if [ "$ALLOW_ROOT" != 1 ]; then
            err "当前禁止 root 登录，已保留原策略。若确认允许 root 密钥登录，请加 --allow-root"
            exit 1
        fi
        enable_root=1
    else
        enable_root=0
    fi

    dest="$SSHD_CONFIG"
    first="$(run_root awk 'NF && $1 !~ /^#/ {print $1, $2; exit}' "$SSHD_CONFIG")"
    if [ "$first" = 'Include /etc/ssh/sshd_config.d/*.conf' ] && [ -d /etc/ssh/sshd_config.d ]; then
        dest="/etc/ssh/sshd_config.d/00-ssh-key-login.conf"
    fi
    if run_root test -L "$dest"; then
        err "拒绝覆盖符号链接 $dest"
        exit 1
    fi

    # 只在全局配置开头添加缺少的策略。保留此前的配置及所有 Match 块。
    marker='# Managed by some-script/ssh_key/install.sh'
    options="PubkeyAuthentication yes"
    if [ "$enable_root" = 1 ]; then
        options="$options
PermitRootLogin without-password"
    fi
    if [ "$DISABLE_PASSWORD" = 1 ]; then
        kbd=ChallengeResponseAuthentication
        if printf '%s\n' "$before" | grep -q '^kbdinteractiveauthentication '; then
            kbd=KbdInteractiveAuthentication
        fi
        options="$options
PasswordAuthentication no
$kbd no"
    fi

    backup=""
    if run_root test -f "$dest"; then
        backup="$(run_root mktemp "$dest.bak.XXXXXXXX")"
        run_root cp -p "$dest" "$backup"
    fi
    tmp="$(run_root mktemp "$dest.tmp.XXXXXXXX")"
    trap 'run_root rm -f "$tmp"; rm -f "$TMP_FILE"' EXIT
    # 复用旧版脚本生成的开头，保留之前设置的禁用密码和 root 登录策略。
    if [ -n "$backup" ]; then
        run_root cp -p "$backup" "$tmp"
    fi
    run_root awk -v marker="$marker" -v options="$options" '
        function emit( i) {
            if (!header) return
            print marker
            for (i=1; i<=n; i++) if (!seen[lines[i]]) print lines[i]
            printf "%s", saved
            header=0
        }
        BEGIN {n=split(options, lines, "\n"); header=1}
        NR==1 && $0==marker {next}
        header && /^(PubkeyAuthentication yes|PermitRootLogin without-password|PasswordAuthentication no|KbdInteractiveAuthentication no|ChallengeResponseAuthentication no)$/ {
            seen[$0]=1; saved=saved $0 "\n"; next
        }
        {emit(); print}
        END {emit()}' "${backup:-/dev/null}" > "$TMP_FILE"
    run_root sh -c 'cat > "$1"' _ "$tmp" < "$TMP_FILE"
    run_root mv -f "$tmp" "$dest"
    if command -v restorecon >/dev/null 2>&1; then
        run_root restorecon "$dest" 2>/dev/null || true
    fi
    trap 'rollback_config; exit 1' HUP INT TERM
    if ! test_sshd_config "$SSHD_BIN" || ! check_login_policy; then
        err "配置校验失败，请检查 Match、认证方式和 AuthorizedKeysFile"
        rollback_config
        exit 1
    fi
    if ! reload_sshd; then
        err "sshd 重载失败"
        rollback_config
        reload_sshd || err "旧配置已恢复到磁盘，无法确认服务状态，请保持当前会话并检查 sshd"
        exit 1
    fi
    trap 'exit 1' HUP INT TERM
    if [ -n "$backup" ]; then run_root rm -f "$backup"; fi
    info "已验证目标用户 $TARGET_USER 的 sshd 配置：$dest"
    print_connection_hints "$SSHD_CONFIG" "$effective"
}

if [ "$SKIP_SSHD" = 1 ] || ! has_root_priv; then
    info "仅写入公钥，未修改 sshd 配置"
else
    ask_disable_password
    configure_sshd
fi
if [ "$DISABLE_PASSWORD" = 1 ]; then
    warn "已配置禁用密码和键盘交互认证，请保持当前会话并另开窗口验证密钥登录。"
fi
