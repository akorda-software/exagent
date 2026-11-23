#!/usr/bin/env bash
set -eu
# The same directory resumes the same demo across application and DB restarts.
dir=${EXAGENT_DEMO_DIR:-"${XDG_STATE_HOME:-$HOME/.local/state}/exagent-approval-demo"}
umask 077
mkdir -p "$dir"
dir=$(cd "$dir" && pwd)
socket=$(mktemp -d /tmp/exagent-review.XXXXXXXX)
trap 'rmdir "$socket"' EXIT
if [[ ! -e "$dir/db" ]]; then
  initdb -D "$dir/db" -U demo -A trust --no-locale >/dev/null
  touch "$dir/db/.exagent-approval-demo"
elif [[ ! -f "$dir/db/.exagent-approval-demo" ]]; then
  echo "Choose a new EXAGENT_DEMO_DIR or a cluster created by this demo." >&2
  exit 1
fi
pg_ctl -D "$dir/db" -l "$dir/postgres.log" -o "-h '' -p 5432 -k '$socket'" -w start >/dev/null
app_pid=
cleanup() {
  if [[ -n "$app_pid" ]]; then
    kill -TERM "$app_pid" 2>/dev/null || true
    wait "$app_pid" 2>/dev/null || true
  fi
  pg_ctl -D "$dir/db" -m fast -w stop >/dev/null
  rmdir "$socket"
}
trap cleanup EXIT
trap 'exit 0' INT TERM
export EXAGENT_DEMO_SOCKET="$socket"
elixir "$(dirname "$0")/start.exs" &
app_pid=$!
wait "$app_pid"
app_pid=
