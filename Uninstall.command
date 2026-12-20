#!/bin/bash
set -euo pipefail
# Run as the current user. Never execute untrusted code as administrator.
if [[ "$(/usr/bin/uname -s)" != Darwin || "$EUID" == 0 || -z "${HOME:-}" || "$HOME" == / ]]; then
  echo "Mac にログインしている利用者として実行してください。"; exit 1
fi
if /usr/bin/pgrep -x Nivrelune >/dev/null; then
  echo "先にメニューバーから Nivrelune を終了してください。"; exit 1
fi
app=/Applications/Nivrelune.app
driver=/Library/Audio/Plug-Ins/HAL/Nivrelune.driver
data="$HOME/Library/Application Support/jp.nivrelune.app"
check_target() {
  local location=$1 expected=$2
  [[ ! -e "$location" && ! -L "$location" ]] && return 0
  if [[ -L "$location" || ! -d "$location" || -L "$location/Contents" || -L "$location/Contents/Info.plist" ||
        "$(/usr/bin/plutil -extract CFBundleIdentifier raw "$location/Contents/Info.plist" 2>/dev/null)" != "$expected" ]]; then
    echo "削除対象が通常の Nivrelune と一致しません。中止しました。" >&2
    exit 1
  fi
}
check_target "$app" jp.nivrelune.app
check_target "$driver" jp.nivrelune.driver
if [[ -L "$data" || -L "$HOME/Library/Application Support" || -L "$HOME/Library" ]]; then
  echo "データ保存先のリンクを確認してください。処理を中止しました。"; exit 1
fi
echo "全ユーザーのアプリと仮想マイク、現在のユーザーの声の登録・開発用録音・鍵・設定・ログを削除します。"
read -r -p "続けるには DELETE を入力してください。 " answer
[[ "$answer" == DELETE ]] || exit 0
/usr/bin/sudo /bin/rm -rf -- /Applications/Nivrelune.app /Library/Audio/Plug-Ins/HAL/Nivrelune.driver
if /usr/sbin/pkgutil --pkg-info jp.nivrelune.pkg >/dev/null 2>&1; then
  /usr/bin/sudo /usr/sbin/pkgutil --forget jp.nivrelune.pkg
fi
/bin/rm -rf -- "$data"
/usr/bin/defaults delete jp.nivrelune.app 2>/dev/null || true
rc=0
delete_key() {
  local service=$1 account=$2 rc=0
  /usr/bin/security delete-generic-password -s "$service" -a "$account" >/dev/null 2>&1 || rc=$?
  # The security CLI maps errSecItemNotFound (-25300) to its low byte.
  if [[ $rc != 0 && $rc != 44 ]]; then
    echo "鍵の削除を確認できません。キーチェーンアクセスで $service を確認してください。" >&2
    return 1
  fi
}
delete_key jp.nivrelune.app.voice v2
delete_key jp.nivrelune.app.development enrollment
delete_key jp.nivrelune.app.development comparison
echo "削除しました。Tests/e2e.sh check-uninstalled で残存状態を確認してください。"
