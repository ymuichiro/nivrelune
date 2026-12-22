#!/bin/bash
# Linux x86_64 CI. Extract only the named executable, after SHA-256 verification.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $(uname -s)-$(uname -m) == Linux-x86_64 ]] || exit 2
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
tool() {
  local exe=$1 url=$2 sha=$3
  curl -q --proto '=https' --proto-redir '=https' --fail --silent --show-error --location \
    --max-time 120 --retry 3 "$url" -o "$work/$exe.tar.gz"
  printf '%s  %s\n' "$sha" "$work/$exe.tar.gz" | sha256sum --check --status
  tar -xzOf "$work/$exe.tar.gz" "$exe" > "$work/$exe"
  chmod 700 "$work/$exe"
}
tool gitleaks https://github.com/gitleaks/gitleaks/releases/download/v8.30.1/gitleaks_8.30.1_linux_x64.tar.gz \
  551f6fc83ea457d62a0d98237cbad105af8d557003051f41f3e7ca7b3f2470eb
tool actionlint https://github.com/rhysd/actionlint/releases/download/v1.7.12/actionlint_1.7.12_linux_amd64.tar.gz \
  8aca8db96f1b94770f1b0d72b6dddcb1ebb8123cb3712530b08cc387b349a3d8
"$work/actionlint" .github/workflows/*.yml
shellcheck -S warning build.sh Uninstall.command Packaging/*.sh Updates/*.sh Scripts/*.sh Driver/*.sh Core/*.sh Tests/*.sh Tests/MLX/*.sh Worker/*.sh
"$work/gitleaks" dir --no-banner --redact=100 .
if [[ -d .git ]] && git rev-parse --verify HEAD >/dev/null 2>&1; then
  "$work/gitleaks" git --no-banner --redact=100 --log-opts="--all" .
fi
