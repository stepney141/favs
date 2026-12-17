#!/usr/bin/env bash
#ssh -o ServerAliveInterval=30 -f -N -D 55555 stepney141@vultr

set -Euo pipefail          # エラー即終了 & 未定義変数検出
shopt -s lastpipe

ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT"

source .env
if [[ -f "${HOME}/.config/infra/monitor.env" ]]; then
  set -a
  # shellcheck disable=SC1091
  source "${HOME}/.config/infra/monitor.env"
  set +a
fi

TASK_FILE="tasks.json"
FAILED_FILE=".failed_tasks"
LOG_DIR="$ROOT/.logs"; mkdir -p "$LOG_DIR"

DISCORD_MENTION_STRING="<@!${DISCORD_USER_ID_TO_MENTION}>"

# options
ONLY_FAILED=0; PARALLEL=""
while [[ $# -gt 0 ]]; do
  case $1 in
    --only-failed) ONLY_FAILED=1 ;;
    --max-jobs) PARALLEL=$2; shift ;;
  esac; shift
done

# --- 自動コミット ---
discord_and_commit_and_push() {
   local task_exit_status=$?
   local git_exit_status=0
   local current_datetime

   trap - EXIT
   set +e

   # Discord 通知 (タスク失敗時)
   if [[ -s "$FAILED_FILE" ]]; then
     echo "Some tasks failed:"
     cat "$FAILED_FILE"
     if [[ -n "${DISCORD_WEBHOOK_URL:-}" ]]; then
       local fail_list
       fail_list=$(paste -sd "," "$FAILED_FILE")
       jq -n --arg content "${DISCORD_MENTION_STRING} Favorites Updater ‼️ Failed task(s): $fail_list" '{content:$content}' | curl -fsSL --max-time 15 -H "Content-Type: application/json" -d @- "$DISCORD_WEBHOOK_URL" || true
     fi
   fi

   current_datetime=$(TZ=Asia/Tokyo date --iso-8601=minutes)
   if ! git add -A; then
     git_exit_status=1
   elif ! git diff --cached --quiet; then
     if ! git commit -m "auto-updated: $current_datetime"; then
       git_exit_status=1
     fi
   fi

   if [[ "$git_exit_status" -eq 0 ]]; then
     if ! git push; then
       git_exit_status=1
     fi
   fi

   if [[ "$git_exit_status" -ne 0 ]]; then
     echo "Git commit or push failed." >&2
     if [[ -n "${DISCORD_WEBHOOK_URL:-}" ]]; then
       jq -n --arg content "${DISCORD_MENTION_STRING} Favorites Updater ‼️ git commit/push failed" '{content:$content}' | curl -fsSL --max-time 15 -H "Content-Type: application/json" -d @- "$DISCORD_WEBHOOK_URL" || true
     fi
   fi

   if [[ "$task_exit_status" -eq 0 && ! -s "$FAILED_FILE" && "$git_exit_status" -eq 0 ]]; then
     if [[ -n "${HEARTBEAT_FAVS:-}" ]]; then
       curl -fsS --max-time 15 "${HEARTBEAT_FAVS}?status=up&msg=OK" >/dev/null || echo "Warning: failed to send favs heartbeat" >&2
     fi
     exit 0
   fi

   if [[ "$task_exit_status" -ne 0 ]]; then
     exit "$task_exit_status"
   fi
   if [[ -s "$FAILED_FILE" ]]; then
     exit 1
   fi
   exit "$git_exit_status"
}
trap discord_and_commit_and_push EXIT

# 1) 読み込むタスクリスト
list_tasks() {
  local filter='.tasks[]'
  (( ONLY_FAILED )) && filter=".tasks[] | select(.name as $n | (input_filename==\"${FAILED_FILE}\" and (.tasks[]|.name==$n)))"
  jq -cr "$filter | @base64" "$TASK_FILE"
}

# 2) ベース64デコード→実行
run_job() {
  local encoded=$1
  local json ; json=$(echo "$encoded" | base64 -d)
  local name dir cmd
  name=$(jq -r '.name' <<<"$json")
  dir=$( jq -r '.dir'  <<<"$json")
  cmd=$( jq -r '.cmd'  <<<"$json")

  echo "[`date +%F' '%T`] start  $name"
  ( cd "$dir" && eval "$cmd" ) &> "$LOG_DIR/$name.log"
  if [[ $? -ne 0 ]]; then
     echo "$name" >> "$FAILED_FILE"
     return 1
  fi
  echo "[`date +%F' '%T`] done   $name"
}

export -f run_job
export LOG_DIR FAILED_FILE

: > "$FAILED_FILE"               # 失敗記録を初期化

MAX_PARALLEL=$(jq -r '.max_parallel // 4' "$TASK_FILE")
[[ -n "$PARALLEL" ]] && MAX_PARALLEL=$PARALLEL

# 3) 並列実行 (xargs -P)
list_tasks | xargs -I{} -P "$MAX_PARALLEL" bash -c 'run_job "$@"' _ {}
EXIT=$?
exit "$EXIT"

