#!/usr/bin/env bash
# 从已下载的源码构建并安装 arb-web（Ubuntu / Debian + systemd）。
set -euo pipefail

cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."

if ! command -v apt-get >/dev/null ||
   ! command -v systemctl >/dev/null || [[ ! -d /run/systemd/system ]]; then
    echo '本脚本需要 Ubuntu / Debian 和正在运行的 systemd。' >&2
    exit 1
fi

if (( EUID == 0 )); then
    run_root() { "$@"; }
    run_as_arb() {
        if command -v runuser >/dev/null; then
            runuser -u arb -- "$@"
        elif command -v sudo >/dev/null; then
            sudo -u arb -- "$@"
        else
            su -s /bin/sh arb -c 'exec "$@"' -- sh "$@"
        fi
    }
else
    if ! command -v sudo >/dev/null; then
        echo '当前非 root 用户，需要 sudo 权限才能运行本脚本（或直接切换为 root 运行）。' >&2
        exit 1
    fi
    sudo -v
    run_root() { sudo "$@"; }
    run_as_arb() { sudo -u arb -- "$@"; }
fi

if ! command -v cc >/dev/null || ! command -v curl >/dev/null ||
   [[ ! -s /etc/ssl/certs/ca-certificates.crt ]]; then
    run_root env DEBIAN_FRONTEND=noninteractive apt-get update
    run_root env DEBIAN_FRONTEND=noninteractive apt-get install -y build-essential curl ca-certificates
fi

export PATH="${HOME:-/root}/.cargo/bin:$PATH"
if ! command -v cargo >/dev/null; then
    echo '==> 安装 Rust（当前用户）'
    curl --proto '=https' --tlsv1.2 -fsSL https://sh.rustup.rs |
        sh -s -- -y --profile minimal --default-toolchain none --no-modify-path
fi

echo '==> 构建 arb-web（构建成功后才更新服务）'
cargo build --locked --release --package arb-web --bin arb-web --target-dir target

if ! getent group arb >/dev/null; then
    run_root groupadd --system arb
fi
if ! id -u arb >/dev/null 2>&1; then
    run_root useradd --system --gid arb --home-dir /opt/arb-bot --shell /usr/sbin/nologin arb
fi
run_root install -d -o root -g arb -m 0750 /opt/arb-bot
run_root install -d -o arb -g arb -m 0750 /var/lib/arb-bot

# 不导入源码目录中的 .env，避免首次部署意外启动实盘。
if ! run_root test -e /etc/arb-bot.env; then
    run_root install -o root -g root -m 0600 .env.example /etc/arb-bot.env
fi

# 只读取签名库路径，不 source 含凭据的 systemd EnvironmentFile。
signer_config=$(run_root awk '
    /^[[:space:]]*ARB_LIGHTER_SIGNER_LIB[[:space:]]*=/ {
        sub(/^[^=]*=[[:space:]]*/, "")
        sub(/[[:space:]]+$/, "")
        path = $0
    }
    END { print path }
' /etc/arb-bot.env)
case "$signer_config" in
    \"*\") signer_config=${signer_config:1:-1} ;;
    \'*\') signer_config=${signer_config:1:-1} ;;
esac
signer_path=${signer_config:-/opt/lighter/lighter-signer-linux-amd64.so}
if [[ "$signer_path" != /* || "$signer_path" == */ || "$signer_path" == *[\"\'\\]* ]]; then
    echo '请在 /etc/arb-bot.env 中将 ARB_LIGHTER_SIGNER_LIB 设为普通绝对文件路径。' >&2
    exit 1
fi
signer_url='https://github.com/elliottech/lighter-go/releases/download/v1.0.10/lighter-signer-linux-amd64.so'
signer_sha256='1022a277cbb8fb9647886a611bc02151ad28cdbc5a02f7ac6416faa2898be392'
verify_signer() {
    local checksum
    checksum=$(run_root sha256sum -- "$1") || return 1
    [[ "${checksum%% *}" == "$signer_sha256" ]]
}
if run_root test -e "$signer_path" || run_root test -L "$signer_path"; then
    if ! run_root test -f "$signer_path" || ! verify_signer "$signer_path"; then
        echo "已有 Lighter 签名库不是预期的 v1.0.10 文件，未覆盖：$signer_path" >&2
        exit 1
    fi
else
    if [[ $(uname -m) != x86_64 ]]; then
        echo '当前 Lighter 签名库仅支持 Linux x86_64；无法自动安装。' >&2
        exit 1
    fi
    echo "==> 安装 Lighter v1.0.10 签名库：$signer_path"
    signer_download=$(mktemp)
    trap 'rm -f -- "$signer_download"' EXIT
    curl --proto '=https' --tlsv1.2 -fsSL "$signer_url" -o "$signer_download"
    if ! verify_signer "$signer_download"; then
        echo 'Lighter 签名库 SHA-256 校验失败，未安装。' >&2
        exit 1
    fi
    run_root install -D -o root -g root -m 0644 -- "$signer_download" "$signer_path"
    rm -f -- "$signer_download"
    trap - EXIT
fi
if ! run_as_arb test -r "$signer_path"; then
    echo "服务用户 arb 无法读取 Lighter 签名库：$signer_path" >&2
    exit 1
fi
if [[ -z "$signer_config" ]]; then
    printf '\nARB_LIGHTER_SIGNER_LIB=%s\n' "$signer_path" | run_root tee -a /etc/arb-bot.env >/dev/null
fi

# 先在目标目录准备文件，再原子替换；正在运行的进程可以继续排空。
staged_binary=$(run_root mktemp /opt/arb-bot/.arb-web.XXXXXX)
trap 'run_root rm -f -- "$staged_binary"' EXIT
run_root install -o root -g root -m 0755 target/release/arb-web "$staged_binary"
run_root mv -fT -- "$staged_binary" /opt/arb-bot/arb-web
trap - EXIT

run_root install -o root -g root -m 0644 deploy/arb-web.service /etc/systemd/system/arb-web.service
run_root systemctl daemon-reload
if ! run_root systemctl enable arb-web || ! run_root systemctl restart arb-web; then
    echo '服务启动失败，请查看：journalctl -u arb-web -n 100 --no-pager' >&2
    exit 1
fi

echo '==> 已安装并请求启动 arb-web。默认地址：http://127.0.0.1:8080'
echo '状态：systemctl status arb-web；日志：journalctl -u arb-web -f'
