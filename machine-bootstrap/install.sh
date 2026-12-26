#!/usr/bin/env bash
set -euo pipefail

repository='NorthIsland-CQ/HomeLabRelease'
manifest_url="https://raw.githubusercontent.com/$repository/main/machine-bootstrap/latest.json"
data_home=${XDG_DATA_HOME:-"$HOME/.local/share"}
install_root="$data_home/machine-bootstrap"
bin_root="$HOME/.local/bin"
launcher="$bin_root/machine-bootstrap"
staging=''

cleanup() {
    [[ -z "$staging" ]] || rm -rf -- "$staging"
}
trap cleanup EXIT

fail() {
    printf '错误：%s\n' "$*" >&2
    exit 1
}

download() {
    local url=$1 destination=$2
    if command -v curl >/dev/null 2>&1; then
        curl --fail --location --silent --show-error --retry 3 --retry-delay 1 \
            --output "$destination" "$url"
    elif command -v wget >/dev/null 2>&1; then
        wget --quiet --output-document="$destination" "$url"
    else
        fail '需要 curl 或 wget 才能下载发布文件。'
    fi
}

configure_bash_path() {
    local bashrc="$HOME/.bashrc"
    local path_line='[[ ":$PATH:" == *":$HOME/.local/bin:"* ]] || export PATH="$HOME/.local/bin:$PATH"'

    if [[ -e "$bashrc" ]]; then
        grep -Fxq -- "$path_line" "$bashrc" && return 0
        [[ $? == 1 ]] || fail '无法读取 ~/.bashrc。'
    fi
    printf '\n%s\n' "$path_line" >> "$bashrc"
}

download_release() {
    local directory=$1 version download_root file size digest
    download "$manifest_url" "$directory/latest.json"
    version=$(python3 - "$directory" "$repository" <<'PY'
import json
import pathlib
import re
import sys

directory = pathlib.Path(sys.argv[1])
manifest = json.loads((directory / 'latest.json').read_text())
version = manifest['version']
prefix = f'https://github.com/{sys.argv[2]}/releases/download/'
allowed = (f'{prefix}machine-bootstrap-latest/install.sh',
           f'{prefix}machine-bootstrap-v{version}/install.sh')
install_url = manifest['installUrl']
if (manifest['schemaVersion'] != 1 or manifest['applicationId'] != 'machine-bootstrap'
        or not re.fullmatch(r'(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}', version)
        or install_url not in allowed
        or manifest['sha256'] != manifest['assets']['install.sh']['sha256']
        or manifest['sizeBytes'] != manifest['assets']['install.sh']['sizeBytes']):
    sys.exit('MachineBootstrap 版本清单无效。')
with (directory / 'expected').open('w') as checksums:
    for name in ('install.sh', 'machine-bootstrap.tar.gz', 'SHA256SUMS'):
        asset = manifest['assets'][name]
        if (not re.fullmatch('[0-9a-f]{64}', asset['sha256'])
                or type(asset['sizeBytes']) is not int or asset['sizeBytes'] <= 0):
            sys.exit('附件摘要或大小无效。')
        print(name, asset['sizeBytes'], asset['sha256'], file=checksums)
(directory / 'download-root').write_text(install_url.removesuffix('/install.sh'))
print(f'v{version}')
PY
    ) || fail '读取版本清单失败。'
    download_root=$(< "$directory/download-root")
    while read -r file size digest; do
        download "$download_root/$file" "$directory/$file"
        [[ $(stat -c %s "$directory/$file") == "$size" ]] || fail "$file 大小不符。"
        [[ $(sha256sum < "$directory/$file") == "$digest  -" ]] || fail "$file 校验失败。"
    done < "$directory/expected"
    (cd "$directory" && sha256sum install.sh machine-bootstrap.tar.gz | cmp -s - SHA256SUMS) \
        || fail 'SHA256SUMS 与发布文件不一致。'
    printf '%s\n' "$version" > "$directory/VERSION"
}

install_release() {
    local parent remote_dir member version
    [[ "$data_home" == /* ]] || fail 'XDG_DATA_HOME 必须是绝对路径。'
    command -v python3 >/dev/null 2>&1 || fail '需要 python3 读取版本清单。'
    command -v sha256sum >/dev/null 2>&1 || fail '需要 sha256sum。'
    command -v tar >/dev/null 2>&1 || fail '需要 tar。'
    [[ ! -L "$launcher" && ! -d "$launcher" ]] || fail '命令入口已被符号链接或目录占用。'
    parent=${install_root%/*}
    mkdir -p "$parent" "$bin_root"
    staging=$(mktemp -d "$parent/.machine-bootstrap.XXXXXX")
    remote_dir="$staging/download"
    mkdir -p "$remote_dir"

    download_release "$remote_dir"

    while IFS= read -r member; do
        [[ "$member" == scripts || "$member" == scripts/* ]] \
            || fail "归档包含意外路径：$member"
        [[ "$member" != /* && "/$member/" != *'/../'* ]] \
            || fail '归档路径不安全。'
    done < <(tar -tzf "$remote_dir/machine-bootstrap.tar.gz")
    tar -xzf "$remote_dir/machine-bootstrap.tar.gz" -C "$staging" --no-same-owner
    [[ -f "$staging/scripts/bootstrap.sh" && -f "$staging/scripts/install.sh" ]] \
        || fail '发布包缺少初始化入口。'
    cmp --silent "$remote_dir/install.sh" "$staging/scripts/install.sh" \
        || fail '安装器与归档中的安装脚本不一致。'
    cmp --silent "$remote_dir/VERSION" "$staging/scripts/VERSION" || fail '发布包与清单版本不一致。'
    version=$(cat "$remote_dir/VERSION")

    rm -rf -- "$install_root"
    mv -- "$staging/scripts" "$install_root"
    cp -- "$remote_dir/install.sh" "$launcher"
    chmod 755 "$launcher"
    configure_bash_path
    printf '已安装 %s 到 %s\n' "$version" "$install_root"
    if [[ ":$PATH:" != *":$bin_root:"* ]]; then
        printf '当前 Bash 需执行 source ~/.bashrc 或重新打开终端。\n'
    fi
    printf '运行初始化：machine-bootstrap\n'
}

case "${1:-}" in
    --install)
        [[ $# == 1 ]] || fail '用法：install.sh --install'
        install_release
        ;;
    --update)
        [[ $# == 1 ]] || fail '用法：machine-bootstrap --update'
        install_release
        printf '更新完成。\n'
        ;;
    --version)
        [[ $# == 1 ]] || fail '用法：machine-bootstrap --version'
        [[ -f "$install_root/VERSION" ]] || fail '尚未安装。'
        cat "$install_root/VERSION"
        ;;
    --help|-h)
        cat <<'EOF'
用法：
  install.sh --install       安装最新脚本
  machine-bootstrap          运行本地初始化脚本
  machine-bootstrap --update 更新本地脚本
  machine-bootstrap --version 显示已安装版本
EOF
        ;;
    '')
        [[ -f "$install_root/bootstrap.sh" ]] || fail '尚未安装，请先运行 install.sh --install。'
        exec bash "$install_root/bootstrap.sh"
        ;;
    *)
        fail "未知参数：$1。运行 --help 查看用法。"
        ;;
esac
