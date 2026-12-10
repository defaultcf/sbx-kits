#!/usr/bin/env bash
# chezmoi で管理している Claude Code の settings.json から、claude-dotfiles kit に入れる
# managed settings を生成し、statusline.sh も取り込む。
#
#   scripts/gen-claude-dotfiles.sh            # 生成して claude-dotfiles/ を更新する
#   scripts/gen-claude-dotfiles.sh --check    # 手元の claude-dotfiles/ が chezmoi の最新と一致するか確認する
#
# settings.json はマシンごとの設定（machineType によるプラグインやマーケットプレイス）を含むので
# コミットせず（.gitignore 済み）、kit を使うマシンでこのスクリプトを実行して作る。
#
# machineType は既定でこのマシンの chezmoi 設定（chezmoi data）から取る。MACHINE_TYPE で上書きできる。
# chezmoi のソースディレクトリは CHEZMOI_SOURCE_DIR で変えられる（既定は ~/.local/share/chezmoi）。
#
# テンプレートは --override-data で必要なデータだけを渡し、空の設定・空のソースディレクトリで評価する。
# settings.json.tmpl は .chezmoitemplates を参照しないので、標準入力から渡すテンプレート単体で評価でき、
# ソースディレクトリ全体を走査させずに済む。
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
kit_dir="${repo_root}/claude-dotfiles"
chezmoi_src="${CHEZMOI_SOURCE_DIR:-${HOME}/.local/share/chezmoi}"
machine_type="${MACHINE_TYPE:-$(chezmoi data --format json | jq -r '.machineType // empty')}"
if [[ -z "${machine_type}" ]]; then
  echo "machineType を chezmoi data から取得できなかった。MACHINE_TYPE=work|personal を指定すること。" >&2
  exit 1
fi

# kit 内でスクリプトを置く場所。spec.yaml の COPY 先と合わせること。
readonly SHARE_DIR=/usr/local/share/claude-dotfiles

check=false
[[ "${1:-}" == "--check" ]] && check=true

work="$(mktemp -d "${TMPDIR:-/tmp}/gen-claude-dotfiles.XXXXXX")"
trap 'rm -rf "${work}"' EXIT
mkdir "${work}/src"
: >"${work}/chezmoi.toml"

chezmoi \
  --source "${work}/src" \
  --config "${work}/chezmoi.toml" \
  --persistent-state "${work}/state.boltdb" \
  execute-template \
  --override-data "$(jq -cn --arg m "${machine_type}" '{machineType: $m, isDarwin: false, isWSL: false}')" \
  <"${chezmoi_src}/dot_claude/settings.json.tmpl" \
  >"${work}/rendered.json"

# 持ち込むキーを列挙する（allowlist）。chezmoi 側にホスト専用のキーが増えても kit に紛れ込まないように、
# 「消すキー」ではなく「残すキー」を書く。
#
# 持ち込まないもの:
#   hooks       ホスト側のスクリプト（herdr, read-secret-guard）を指していて、kit には入れていない。
#               managed に書かなければ sbx が ~/.claude/settings.json に入れる hook がそのまま動く。
#   sandbox     Docker サンドボックス内でさらに Claude Code の Bash サンドボックスを重ねることになる。
#   statusLine  ホストのパスを指しているので、下で kit 内のラッパーに差し替える。
#   voice 系    サンドボックスにマイクは無い。
#   remoteControlAtStartup / agentPushNotifEnabled  ホストの Claude Code に任せる。
jq \
  --arg statusline "sh ${SHARE_DIR}/statusline-wrapper.sh" \
  '
  [
    "cleanupPeriodDays",
    "env",
    "permissions",
    "model",
    "enabledPlugins",
    "extraKnownMarketplaces",
    "language",
    "modelSettings",
    "advisorModel",
    "promptSuggestionEnabled",
    "tui",
    "timeFormat",
    "theme",
    "editorMode",
    "preferredNotifChannel",
    "idleCompaction",
    "switchModelsOnFlag",
    "autoScrollEnabled",
    "fileCheckpointingEnabled",
    "teammateMode"
  ] as $keep
  | ["Bash(creds:*)", "Bash(chezmoi apply)", "Edit(~/.config/**)"] as $host_only_deny
  | with_entries(select(.key | IN($keep[])))
  # ホストの AWS プロファイルや credsd ソケットはサンドボックスに無いので、Claude Code 自身の変数だけ残す。
  | .env |= with_entries(select(.key | startswith("CLAUDE_CODE_")))
  # ベース kit は --dangerously-skip-permissions で起動するので allow / ask / defaultMode は意味が無い。
  # additionalDirectories や block*OutsideWorkingDirectories もホストのディレクトリ構成前提なので落とす。
  # deny のうち chezmoi や creds などホスト固有のものだけ外す。
  | .permissions = {deny: (.permissions.deny | map(select(IN($host_only_deny[]) | not)))}
  | .statusLine = {type: "command", command: $statusline}
  ' \
  "${work}/rendered.json" >"${work}/settings.json"

cp "${chezmoi_src}/dot_claude/executable_statusline.sh" "${work}/statusline.sh"

if "${check}"; then
  status=0
  for f in settings.json statusline.sh; do
    if ! diff -u "${kit_dir}/${f}" "${work}/${f}"; then
      status=1
    fi
  done
  exit "${status}"
fi

cp "${work}/settings.json" "${kit_dir}/settings.json"
cp "${work}/statusline.sh" "${kit_dir}/statusline.sh"
chmod 755 "${kit_dir}/statusline.sh"
echo "updated: ${kit_dir}/settings.json ${kit_dir}/statusline.sh"
