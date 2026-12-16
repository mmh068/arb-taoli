#!/usr/bin/env bash
# 从已下载的源码构建并安装 arb-web（Ubuntu / Debian + systemd）。
set -euo pipefail

cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."

if (( EUID == 0 )); then
    echo '请用有 sudo 权限的普通用户运行 bash deploy/install.sh；不要对整个脚本使用 sudo。' >&2
    exit 1
fi
if ! command -v sudo >/dev/null || ! command -v apt-get >/dev/null ||
   ! command -v systemctl >/dev/null || [[ ! -d /run/systemd/system ]]; then
    echo '本脚本需要 Ubuntu / Debian、sudo 和正在运行的 systemd。' >&2
    exit 1
fi

sudo -v
if ! command -v cc >/dev/null || ! command -v curl >/dev/null ||
   [[ ! -s /etc/ssl/certs/ca-certificates.crt ]]; then
    sudo apt-get update
    sudo apt-get install -y build-essential curl ca-certificates
fi

export PATH="$HOME/.cargo/bin:$PATH"
if ! command -v cargo >/dev/null; then
    echo '==> 安装 Rust（当前用户）'
    curl --proto '=https' --tlsv1.2 -fsSL https://sh.rustup.rs |
        sh -s -- -y --profile minimal --default-toolchain none --no-modify-path
fi

echo '==> 构建 arb-web（构建成功后才更新服务）'
cargo build --locked --release --package arb-web --bin arb-web --target-dir target

if ! getent group arb >/dev/null; then
    sudo groupadd --system arb
fi
if ! id -u arb >/dev/null 2>&1; then
    sudo useradd --system --gid arb --home-dir /opt/arb-bot --shell /usr/sbin/nologin arb
fi
sudo install -d -o root -g arb -m 0750 /opt/arb-bot
sudo install -d -o arb -g arb -m 0750 /var/lib/arb-bot

# 不导入源码目录中的 .env，避免首次部署意外启动实盘。
if ! sudo test -e /etc/arb-bot.env; then
    sudo install -o root -g root -m 0600 .env.example /etc/arb-bot.env
fi

# 只读取签名库路径，不 source 含凭据的 systemd EnvironmentFile。
signer_config=$(sudo awk '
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
    checksum=$(sudo sha256sum -- "$1") || return 1
    [[ "${checksum%% *}" == "$signer_sha256" ]]
}
if sudo test -e "$signer_path" || sudo test -L "$signer_path"; then
    if ! sudo test -f "$signer_path" || ! verify_signer "$signer_path"; then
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
    sudo install -D -o root -g root -m 0644 -- "$signer_download" "$signer_path"
    rm -f -- "$signer_download"
    trap - EXIT
fi
if ! sudo -u arb test -r "$signer_path"; then
    echo "服务用户 arb 无法读取 Lighter 签名库：$signer_path" >&2
    exit 1
fi
if [[ -z "$signer_config" ]]; then
    printf '\nARB_LIGHTER_SIGNER_LIB=%s\n' "$signer_path" | sudo tee -a /etc/arb-bot.env >/dev/null
fi

# 先在目标目录准备文件，再原子替换；正在运行的进程可以继续排空。
staged_binary=$(sudo mktemp /opt/arb-bot/.arb-web.XXXXXX)
trap 'sudo rm -f -- "$staged_binary"' EXIT
sudo install -o root -g root -m 0755 target/release/arb-web "$staged_binary"
sudo mv -fT -- "$staged_binary" /opt/arb-bot/arb-web
trap - EXIT

sudo install -o root -g root -m 0644 deploy/arb-web.service /etc/systemd/system/arb-web.service
sudo systemctl daemon-reload
if ! sudo systemctl enable arb-web || ! sudo systemctl restart arb-web; then
    echo '服务启动失败，请查看：sudo journalctl -u arb-web -n 100 --no-pager' >&2
    exit 1
fi

echo '==> 已安装并请求启动 arb-web。默认地址：http://127.0.0.1:8080'
echo '状态：sudo systemctl status arb-web；日志：sudo journalctl -u arb-web -f'
