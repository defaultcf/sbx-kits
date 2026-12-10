#!/bin/sh
# Claude Code の statusLine は 1 つしか指定できず、managed settings に書くと sbx が
# ~/.claude/settings.json に入れる statusLine（sbx-claude-hook claude-status）を上書きしてしまう。
# そこで stdin の JSON を両方に流す。
#
#   sbx-claude-hook claude-status  Docker Sandboxes のデスクトップアプリへセッション情報を送る。
#                                  通信は自分でバックグラウンドに回してすぐ返り、何も出力しない。
#   statusline.sh                  chezmoi で管理している自作のステータスライン。端末に表示されるのはこちら。

input=$(cat)

sbx_hook=/usr/local/bin/sbx-claude-hook
if [ -x "${sbx_hook}" ]; then
  printf '%s' "${input}" | "${sbx_hook}" claude-status >/dev/null 2>&1
fi

printf '%s' "${input}" | bash "$(dirname "$0")/statusline.sh"
