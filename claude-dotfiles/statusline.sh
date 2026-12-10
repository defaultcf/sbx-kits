#!/usr/bin/env bash
# Claude Code の statusLine 用。stdin に Claude Code から statusLine 用の JSON が渡される。
# 以前使っていた ccstatusline の 2 行構成をベースに、レートリミットの消費率を足したもの。
#
#   1 行目: model (effort) | Ctx ⡀ 9% | 5h ⣀ 23% 2h13m | 7d ⠀ 0% 3d4h | 100t/s
#   2 行目: owner/repo | ⎇𖠰 main
#
# 各 segment_* 関数は表示する文字列を出力し、表示するものが無ければ何も出力しない。
# 1 つの segment の失敗で全体が空にならないよう、set -e / pipefail は使わず
# 各コマンドを個別に握りつぶす。

# 色は THEME.md の方針どおり ANSI 16 色のみ使い、端末のテーマ（Gruvbox / Catppuccin）に追従させる。
readonly C_CYAN=$'\033[36m'
readonly C_GREEN=$'\033[32m'
readonly C_YELLOW=$'\033[33m'
readonly C_RED=$'\033[31m'
readonly C_BRIGHT_BLUE=$'\033[94m'
readonly C_GRAY=$'\033[90m'
readonly C_RESET=$'\033[39m'

readonly SEPARATOR="${C_GRAY} | ${C_RESET}"

# 使用率ゲージの色のしきい値（%）。
readonly GAUGE_WARN=50
readonly GAUGE_ALERT=80

# --- 共通 --------------------------------------------------------------------

paint() {
  printf '%s%s%s' "$1" "$2" "${C_RESET}"
}

# 空でない segment を SEPARATOR でつないで 1 行出力する。全部空なら行ごと出さない。
print_line() {
  local line="" segment
  for segment in "$@"; do
    [[ -n "${segment}" ]] || continue
    line+="${line:+${SEPARATOR}}${segment}"
  done
  [[ -n "${line}" ]] && printf '%s\n' "${line}"
  return 0
}

# 秒数を 3d4h / 2h13m / 45m の形にする。
format_duration() {
  local seconds="$1"
  if ((seconds >= 86400)); then
    printf '%dd%dh' $((seconds / 86400)) $((seconds % 86400 / 3600))
  elif ((seconds >= 3600)); then
    printf '%dh%dm' $((seconds / 3600)) $((seconds % 3600 / 60))
  else
    printf '%dm' $((seconds / 60))
  fi
}

# --- 1 行目 -------------------------------------------------------------------

# $1: モデル名, $2: effort レベル（モデルが effort 非対応なら空。そのときは括弧ごと出さない）
segment_model() {
  [[ -n "$1" ]] && paint "${C_CYAN}" "$1${2:+ ($2)}"
}

# 使用率を「ラベル ⡀ 9%」の形で出す。点字 1 文字のドットを最下段の左・右、その上の段の左・右…と
# 1 つずつ下から 8 段階で積む。色は使用率に応じて緑・黄・赤。
# $1: ラベル, $2: 使用率（整数）, $3: リセット時刻の epoch 秒（省略可。残り時間を後ろに付ける）
segment_gauge() {
  local label="$1" pct="$2" resets_at="${3:-}" color level remaining
  local -a blocks=(⠀ ⡀ ⣀ ⣄ ⣤ ⣦ ⣶ ⣷ ⣿)
  [[ -n "${pct}" ]] || return 0

  if ((pct >= GAUGE_ALERT)); then
    color="${C_RED}"
  elif ((pct >= GAUGE_WARN)); then
    color="${C_YELLOW}"
  else
    color="${C_GREEN}"
  fi
  # 四捨五入して 0〜8 にする。0% 超なのに空表示にならないよう、最低 1 ドットは積む。
  level=$(((pct * 8 + 50) / 100))
  ((pct > 0 && level < 1)) && level=1
  ((level > 8)) && level=8
  ((level < 0)) && level=0
  paint "${color}" "${label} ${blocks[level]} ${pct}%"

  if [[ -n "${resets_at}" ]]; then
    remaining=$((resets_at - now))
    ((remaining > 0)) && printf ' %s' "$(paint "${C_GRAY}" "$(format_duration "${remaining}")")"
  fi
  return 0
}

# セッション平均のトークン速度（input + output tokens / 応答待ち時間の合計）を整数で出す。
# user レコードから次の assistant レコードまでを 1 区間とし、重なる区間はマージする。
# 応答待ち時間が 0（まだ応答が無い等）なら空文字を出す。
readonly SPEED_JQ='
  # 小数秒付きの ISO 8601 を epoch ミリ秒にする（fromdateiso8601 は小数秒を扱えないため）。
  def epoch_ms:
    (capture("^(?<base>[^.]+?)(\\.(?<frac>[0-9]+))?Z$")
      | ((.base + "Z") | fromdateiso8601) * 1000 + (((.frac // "") + "000")[0:3] | tonumber))? // null;

  def merge_intervals:
    sort_by(.[0])
    | reduce .[] as $i ([];
        if length > 0 and $i[0] <= .[-1][1]
        then .[-1][1] = ([.[-1][1], $i[1]] | max)
        else . + [$i] end);

  reduce (inputs | fromjson? | objects | select((.isApiErrorMessage // false | not) and .isSidechain != true)) as $r (
    {last_user: null, tokens: 0, intervals: []};
    ($r.timestamp | epoch_ms) as $ts
    | if $r.type == "user" then
        if $ts != null then .last_user = $ts else . end
      elif $r.type == "assistant" and $r.message.usage != null then
        .tokens += ($r.message.usage.input_tokens // 0) + ($r.message.usage.output_tokens // 0)
        | if $ts != null and .last_user != null and $ts > .last_user
          then .intervals += [[.last_user, $ts]] else . end
      else . end
  )
  | (.intervals | merge_intervals | map(.[1] - .[0]) | add // 0) as $duration_ms
  | if $duration_ms == 0 then "" else .tokens / ($duration_ms / 1000) | floor end
'

# statusLine は頻繁に呼ばれ transcript は数十 MB になり得るので、サイズが変わったときだけ再計算する。
token_speed() {
  local transcript="$1" cache_file key cached_key cached_speed speed
  cache_file="${TMPDIR:-/tmp}/claude-statusline-speed-$(printf '%s' "${transcript}" | cksum | cut -d' ' -f1)"
  key="${transcript}:$(wc -c <"${transcript}" 2>/dev/null | tr -d ' ')"

  if { IFS= read -r cached_key && IFS= read -r cached_speed; } 2>/dev/null <"${cache_file}" \
    && [[ "${cached_key}" == "${key}" ]]; then
    printf '%s' "${cached_speed}"
    return 0
  fi

  speed="$(jq -nrR "${SPEED_JQ}" <"${transcript}" 2>/dev/null)"
  printf '%s\n%s\n' "${key}" "${speed}" >"${cache_file}" 2>/dev/null
  printf '%s' "${speed}"
}

segment_speed() {
  local transcript="$1" speed
  [[ -n "${transcript}" && -f "${transcript}" ]] || return 0
  speed="$(token_speed "${transcript}")"
  paint "${C_CYAN}" "${speed:-—}${speed:+t/s}"
}

# --- 2 行目 -------------------------------------------------------------------

# origin remote があれば owner/repo を、無ければパスを fish 風に圧縮して出す（~/g/f/bar）。
segment_location() {
  local dir="$1" url path out i last
  local -a parts
  [[ -n "${dir}" ]] || return 0

  url="$(git -C "${dir}" --no-optional-locks remote get-url origin 2>/dev/null)"
  if [[ -n "${url}" ]]; then
    # https://host/owner/repo(.git) / git@host:owner/repo(.git) / ssh://git@host/owner/repo(.git)
    path="${url%.git}"
    path="${path#*://}"
    path="${path/:/\/}"
    path="${path#*@}"
    IFS='/' read -r -a parts <<<"${path}"
    if ((${#parts[@]} >= 2)); then
      paint "${C_BRIGHT_BLUE}" "${parts[${#parts[@]} - 2]}/${parts[${#parts[@]} - 1]}"
      return 0
    fi
  fi

  path="${dir}"
  [[ "${path}" == "${HOME}"* ]] && path="~${path#"${HOME}"}"
  IFS='/' read -r -a parts <<<"${path}"
  last=$((${#parts[@]} - 1))
  out=""
  for i in "${!parts[@]}"; do
    [[ -n "${parts[i]}" ]] || continue
    if ((i == last)) || [[ "${parts[i]}" == "~" ]]; then
      out+="${parts[i]}/"
    else
      out+="${parts[i]:0:1}/"
    fi
  done
  out="${out%/}"
  [[ "${dir}" == /* && "${out}" != "~"* ]] && out="/${out}"
  paint "${C_BRIGHT_BLUE}" "${out}"
}

# メインの作業ツリーなら main、git worktree 内ならその worktree 名を出す。
# Claude Code の worktree モード中は ⎇ を前置する（ccstatusline の worktree-mode + git-worktree）。
# $1: 判定するディレクトリ, $2: worktree モード中なら空でない値
segment_worktree() {
  local dir="$1" worktree_mode="$2" git_dir name
  [[ -n "${dir}" ]] || return 0

  git_dir="$(git -C "${dir}" --no-optional-locks rev-parse --git-dir 2>/dev/null)"
  case "${git_dir}" in
    "") name="no git" ;;
    .git | */.git) name="main" ;;
    *.git/worktrees/*) name="${git_dir##*.git/worktrees/}" ;;
    */worktrees/*) name="${git_dir##*/worktrees/}" ;;
    *) name="no git" ;;
  esac
  paint "${C_BRIGHT_BLUE}" "${worktree_mode:+⎇}𖠰 ${name}"
}

# --- main ---------------------------------------------------------------------

# 数値はここで整数に切り捨てておく（パーセント・速度とも小数点以下は表示しない）。
IFS=$'\x1f' read -r model effort ctx_pct five_hour_pct five_hour_resets_at seven_day_pct seven_day_resets_at \
  project_dir worktree_mode worktree_path transcript < <(
  jq -r '
    def int: if type == "number" then floor | tostring else "" end;
    [
      ((.model | if type == "string" then . else (.display_name // .id) end) // "" | sub("\\s*\\(.*\\)$"; "")),
      (.effort.level // ""),
      # Ctx はモデルのコンテキストウィンドウ全体に対する割合にする。v2.1.336 以降 used_percentage は
      # auto-compact までの割合になったが、auto-compact までの残りは Claude Code が別途表示するため。
      # total_input_tokens は最初の応答前は 0 なので、そのときは used_percentage と同様に表示しない。
      (.context_window
        | if (.context_window_size // 0) > 0 and (.total_input_tokens // 0) > 0
          then .total_input_tokens * 100 / .context_window_size else null end
        | int),
      (.rate_limits.five_hour.used_percentage | int),
      (.rate_limits.five_hour.resets_at | int),
      (.rate_limits.seven_day.used_percentage | int),
      (.rate_limits.seven_day.resets_at | int),
      (.workspace.project_dir // .cwd // .workspace.current_dir // ""),
      (if .worktree != null then "1" else "" end),
      (.worktree.path // ""),
      (.transcript_path // "")
    ] | join("\u001f")
  ' 2>/dev/null
)

now="$(date +%s)"

# 5h / 7d はサブスクリプションのレートリミット。Claude Code が rate_limits を渡さない
# （API キー利用時やセッション最初の応答前など）場合は表示しない。
print_line \
  "$(segment_model "${model}" "${effort}")" \
  "$(segment_gauge Ctx "${ctx_pct}")" \
  "$(segment_gauge 5h "${five_hour_pct}" "${five_hour_resets_at}")" \
  "$(segment_gauge 7d "${seven_day_pct}" "${seven_day_resets_at}")" \
  "$(segment_speed "${transcript}")"
# 2 行目は cd で頻繁に変わる cwd ではなく、Claude Code を起動した project_dir を基準にする。
# worktree モードで移動したときは worktree.path に移動先が入るので、worktree 名はそちらを優先する。
print_line \
  "$(segment_location "${project_dir}")" \
  "$(segment_worktree "${worktree_path:-${project_dir}}" "${worktree_mode}")"
