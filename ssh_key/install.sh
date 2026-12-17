#!/usr/bin/env sh
# 一键注入 SSH 公钥并启用密钥登录
#
# 用法:
#   curl -fsSL https://raw.githubusercontent.com/kazeyo666/some-script/main/ssh_key/install.sh | sh
#   curl -fsSL https://raw.githubusercontent.com/kazeyo666/some-script/main/ssh_key/install.sh | sh -s -- -u ubuntu -d
#
# 参数:
#   -u, --user <USER>         指定目标用户（默认当前用户）
#   -k, --url <URL>           自定义公钥 URL（默认本仓库 ssh_key/id_rsa.pub）
#   -d, --disable-password    同时禁用 SSH 密码登录（请先确认密钥可用）
#   --no-sshd                 仅写入 authorized_keys，不修改 sshd 配置
#   -h, --help                显示帮助信息

set -eu

DEFAULT_KEY_URL="https://raw.githubusercontent.com/kazeyo666/some-script/main/ssh_key/id_rsa.pub"
KEY_URL="$DEFAULT_KEY_URL"
TARGET_USER=""
DISABLE_PASSWORD=0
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
  -d, --disable-password    禁用 SSH 密码登录（默认保留密码登录）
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
            shift 2
            ;;
        -d|--disable-password)
            DISABLE_PASSWORD=1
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

if [ -z "$TARGET_USER" ]; then
    TARGET_USER="$CURRENT_USER"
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

resolve_user_group() {
    user="$1"
    id -gn "$user" 2>/dev/null || return 1
}

fetch_url() {
    url="$1"
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --connect-timeout 10 --max-time 30 "$url"
    elif command -v wget >/dev/null 2>&1; then
        wget -qO- --timeout=20 "$url"
    else
        err "未找到 curl 或 wget，无法下载公钥"
        return 1
    fi
}

is_valid_pubkey() {
    line="$1"
    # 提取前两列：<type> <base64_key>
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

if [ "$TARGET_USER" != "$CURRENT_USER" ] && [ "$CURRENT_UID" -ne 0 ]; then
    err "为其他用户 ($TARGET_USER) 注入公钥需要 root 权限（请使用 sudo 运行）"
    exit 1
fi

TARGET_HOME="$(resolve_user_home "$TARGET_USER" || true)"
if [ -z "$TARGET_HOME" ] || [ ! -d "$TARGET_HOME" ]; then
    err "无法找到用户 $TARGET_USER 的家目录"
    exit 1
fi

info "目标用户: $TARGET_USER ($TARGET_HOME)"
info "拉取公钥: $KEY_URL"

RAW_KEYS="$(fetch_url "$KEY_URL")" || { err "公钥下载失败"; exit 1; }

# 过滤有效公钥行
TMP_VALID="$(mktemp)"
trap 'rm -f "$TMP_VALID"' EXIT HUP INT TERM

printf '%s\n' "$RAW_KEYS" | tr -d '\r' | while IFS= read -r line; do
    # 去掉首尾空白
    trimmed="$(printf '%s' "$line" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
    case "$trimmed" in
        ""|\#*) continue ;;
    esac
    if is_valid_pubkey "$trimmed"; then
        printf '%s\n' "$trimmed" >> "$TMP_VALID"
    else
        warn "跳过无效公钥行: $(printf '%.40s' "$trimmed")..."
    fi
done

if [ ! -s "$TMP_VALID" ]; then
    err "下载内容中未发现有效的 SSH 公钥，已中止（未做任何修改）"
    exit 1
fi

SSH_DIR="$TARGET_HOME/.ssh"
AUTH_KEYS="$SSH_DIR/authorized_keys"

umask 077
mkdir -p "$SSH_DIR"
chmod 700 "$SSH_DIR"
touch "$AUTH_KEYS"
chmod 600 "$AUTH_KEYS"

# 如果原文件非空且末尾缺少换行符，补一个换行防止公钥拼接损坏
if [ -s "$AUTH_KEYS" ] && [ -n "$(tail -c 1 "$AUTH_KEYS")" ]; then
    printf '\n' >> "$AUTH_KEYS"
fi

ADDED_COUNT=0
SKIPPED_COUNT=0

while IFS= read -r pubkey; do
    key_id="$(printf '%s\n' "$pubkey" | awk '{print $1 " " $2}')"
    if awk -v target="$key_id" '$1 " " $2 == target {found=1; exit} END {exit !found}' "$AUTH_KEYS"; then
        SKIPPED_COUNT=$((SKIPPED_COUNT + 1))
    else
        printf '%s\n' "$pubkey" >> "$AUTH_KEYS"
        ADDED_COUNT=$((ADDED_COUNT + 1))
    fi
done < "$TMP_VALID"

chmod 600 "$AUTH_KEYS"

if [ "$CURRENT_UID" -eq 0 ]; then
    TARGET_GROUP="$(resolve_user_group "$TARGET_USER" || printf '%s' "$TARGET_USER")"
    chown -R "$TARGET_USER:$TARGET_GROUP" "$SSH_DIR"
fi

if command -v restorecon >/dev/null 2>&1; then
    restorecon -RF "$SSH_DIR" >/dev/null 2>&1 || true
fi

info "公钥注入完成: 新增 $ADDED_COUNT 条，已存在跳过 $SKIPPED_COUNT 条 ($AUTH_KEYS)"

# ========================
# sshd 配置处理
# ========================
find_sshd_bin() {
    for p in "$(command -v sshd 2>/dev/null || true)" /usr/sbin/sshd /sbin/sshd /usr/local/sbin/sshd; do
        if [ -n "$p" ] && [ -x "$p" ]; then
            printf '%s\n' "$p"
            return 0
        fi
    done
    return 1
}

reload_sshd() {
    if command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files >/dev/null 2>&1; then
        if systemctl is-active --quiet sshd 2>/dev/null; then
            systemctl reload sshd 2>/dev/null || systemctl restart sshd
            return 0
        elif systemctl is-active --quiet ssh 2>/dev/null; then
            systemctl reload ssh 2>/dev/null || systemctl restart ssh
            return 0
        fi
    fi
    if command -v rc-service >/dev/null 2>&1; then
        rc-service sshd reload 2>/dev/null || rc-service sshd restart
        return 0
    fi
    if command -v service >/dev/null 2>&1; then
        service sshd reload 2>/dev/null || service ssh reload 2>/dev/null || \
        service sshd restart 2>/dev/null || service ssh restart
        return 0
    fi
    if [ -x /etc/init.d/sshd ]; then
        /etc/init.d/sshd reload 2>/dev/null || /etc/init.d/sshd restart
        return 0
    elif [ -x /etc/init.d/ssh ]; then
        /etc/init.d/ssh reload 2>/dev/null || /etc/init.d/ssh restart
        return 0
    fi
    return 1
}

set_sshd_option_in_file() {
    file="$1"
    key="$2"
    val="$3"
    if grep -Eq "^[[:space:]]*#?[[:space:]]*${key}[[:space:]]+" "$file"; then
        # 仅替换首个匹配项（OpenSSH 遵循 first-match-wins），并注释后续同名激活项避免混淆
        awk -v k="$key" -v v="$val" '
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
        ' "$file" > "${file}.tmp.$$" && mv "${file}.tmp.$$" "$file"
    else
        # 插入到文件顶部，避免被文件末尾可能存在的 Match 块吞掉
        {
            printf '%s %s\n' "$key" "$val"
            cat "$file"
        } > "${file}.tmp.$$" && mv "${file}.tmp.$$" "$file"
    fi
}

configure_sshd() {
    SSHD_CONFIG="/etc/ssh/sshd_config"
    if [ ! -f "$SSHD_CONFIG" ]; then
        warn "未找到 $SSHD_CONFIG，跳过 sshd 配置"
        return 0
    fi

    SSHD_BIN="$(find_sshd_bin || true)"
    if [ -z "$SSHD_BIN" ]; then
        warn "未找到 sshd 可执行文件，跳过 sshd 配置"
        return 0
    fi

    # 检查是否支持 KbdInteractiveAuthentication（OpenSSH 8.7+）
    SUPPORTS_KBD=0
    if "$SSHD_BIN" -T >/dev/null 2>&1; then
        if "$SSHD_BIN" -T 2>/dev/null | grep -qi '^kbdinteractiveauthentication '; then
            SUPPORTS_KBD=1
        fi
    fi

    # 优先判断 sshd_config 是否启用了 sshd_config.d drop-in 且位于首个非注释配置之前
    USE_DROPIN=0
    DROPIN_DIR="/etc/ssh/sshd_config.d"
    DROPIN_FILE="$DROPIN_DIR/00-ssh-key-login.conf"
    if [ -d "$DROPIN_DIR" ] && grep -Eq '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' "$SSHD_CONFIG"; then
        first_line="$(awk '/^[[:space:]]*$/ || /^[[:space:]]*#/ {next} {print; exit}' "$SSHD_CONFIG")"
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
            cp -a "$DROPIN_FILE" "$BACKUP_FILE"
        fi
        {
            printf '# Managed by some-script/ssh_key/install.sh\n'
            printf 'PubkeyAuthentication yes\n'
            if [ "$DISABLE_PASSWORD" -eq 1 ]; then
                printf 'PasswordAuthentication no\n'
                if [ "$SUPPORTS_KBD" -eq 1 ]; then
                    printf 'KbdInteractiveAuthentication no\n'
                else
                    printf 'ChallengeResponseAuthentication no\n'
                fi
            fi
        } > "$DROPIN_FILE"
        chmod 600 "$DROPIN_FILE"

        if ! "$SSHD_BIN" -t >/dev/null 2>&1; then
            err "sshd 配置校验失败，正在回滚 $DROPIN_FILE"
            if [ -n "$BACKUP_FILE" ]; then
                mv "$BACKUP_FILE" "$DROPIN_FILE"
            else
                rm -f "$DROPIN_FILE"
            fi
            exit 1
        fi
        [ -n "$BACKUP_FILE" ] && rm -f "$BACKUP_FILE"
        info "已写入 sshd 配置: $DROPIN_FILE"
    else
        BACKUP_FILE="${SSHD_CONFIG}.bak.$(date +%Y%m%d%H%M%S)"
        cp -a "$SSHD_CONFIG" "$BACKUP_FILE"

        set_sshd_option_in_file "$SSHD_CONFIG" "PubkeyAuthentication" "yes"
        if [ "$DISABLE_PASSWORD" -eq 1 ]; then
            set_sshd_option_in_file "$SSHD_CONFIG" "PasswordAuthentication" "no"
            if [ "$SUPPORTS_KBD" -eq 1 ]; then
                set_sshd_option_in_file "$SSHD_CONFIG" "KbdInteractiveAuthentication" "no"
            else
                set_sshd_option_in_file "$SSHD_CONFIG" "ChallengeResponseAuthentication" "no"
            fi
        fi

        if ! "$SSHD_BIN" -t >/dev/null 2>&1; then
            err "sshd 配置校验失败，正在回滚 $SSHD_CONFIG"
            mv "$BACKUP_FILE" "$SSHD_CONFIG"
            exit 1
        fi
        info "已更新 $SSHD_CONFIG（原备份: $BACKUP_FILE）"
    fi

    if reload_sshd; then
        info "sshd 已重载生效"
    else
        warn "未能自动重载 sshd，请手动执行: systemctl reload sshd（或 service ssh reload）"
    fi
}

if [ "$SKIP_SSHD" -eq 1 ]; then
    info "已指定 --no-sshd，跳过 sshd 配置"
elif [ "$CURRENT_UID" -ne 0 ]; then
    if [ "$DISABLE_PASSWORD" -eq 1 ]; then
        warn "当前非 root 用户，无法修改 sshd 配置以禁用密码登录；如需修改请使用 sudo 重新运行"
    else
        info "当前非 root 用户，已跳过 sshd 配置检查（大多数系统默认已启用 PubkeyAuthentication）"
    fi
else
    configure_sshd
fi

if [ "$DISABLE_PASSWORD" -eq 1 ] && [ "$CURRENT_UID" -eq 0 ] && [ "$SKIP_SSHD" -eq 0 ]; then
    warn "已禁用 SSH 密码登录！请保持当前终端不要断开，先另开一个窗口验证密钥登录成功后再退出。"
fi
