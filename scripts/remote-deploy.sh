#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'USAGE'
Usage:
  remote-deploy.sh --mode deploy --root <root> --environment test|prod \
    --release-id <id> --revision <commit> --archive <tar.gz>
  remote-deploy.sh --mode rollback --root <root> --environment test|prod \
    [--release-id <id> | --known-good]
  remote-deploy.sh --mode list --root <root> --environment test|prod

This helper is copied to the target by scripts/ci-deploy.sh or
scripts/manual-rollback.sh and is intended to run as root on the host.
USAGE
}

mode=
root=/srv/microblog
environment=
release_id=
revision=
archive=
known_good=0

while (($#)); do
  case "$1" in
    --mode)
      [[ $# -ge 2 ]] || { usage >&2; exit 2; }
      mode=$2
      shift 2
      ;;
    --root)
      [[ $# -ge 2 ]] || { usage >&2; exit 2; }
      root=$2
      shift 2
      ;;
    --environment)
      [[ $# -ge 2 ]] || { usage >&2; exit 2; }
      environment=$2
      shift 2
      ;;
    --release-id)
      [[ $# -ge 2 ]] || { usage >&2; exit 2; }
      release_id=$2
      shift 2
      ;;
    --revision)
      [[ $# -ge 2 ]] || { usage >&2; exit 2; }
      revision=$2
      shift 2
      ;;
    --archive)
      [[ $# -ge 2 ]] || { usage >&2; exit 2; }
      archive=$2
      shift 2
      ;;
    --known-good)
      known_good=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      printf 'unknown argument: %s\n' "$1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

[[ "$root" == /* ]] || { printf 'root must be absolute\n' >&2; exit 2; }
[[ "$mode" == deploy || "$mode" == rollback || "$mode" == list ]] || { usage >&2; exit 2; }
[[ "$environment" == test || "$environment" == prod ]] || { usage >&2; exit 2; }
if [[ -n "$release_id" && ! "$release_id" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
  printf 'release id contains unsafe characters\n' >&2
  exit 2
fi
if [[ "$mode" == deploy ]]; then
  [[ -n "$release_id" && -n "$revision" && -f "$archive" ]] ||
    { usage >&2; exit 2; }
  [[ "$revision" =~ ^[0-9a-fA-F]{7,40}$ ]] ||
    { printf 'revision must be a git object name\n' >&2; exit 2; }
elif [[ "$mode" == rollback ]]; then
  [[ $(( ${release_id:+1} + $known_good )) -eq 1 ]] ||
    { usage >&2; exit 2; }
else
  [[ -z "$release_id" || "$known_good" -eq 0 ]] ||
    { printf 'list does not accept a release target\n' >&2; exit 2; }
fi

RELEASES_DIR="$root/releases"
RUN_DIR="$root/run"
BACKUP_DIR="$root/backups"
SNAPSHOT_DIR="$root/snapshots"
DATA_DIR="$root/data"
LOGS_DIR="$root/logs"
CURRENT_LINK="$root/current"
PID_FILE="$RUN_DIR/gunicorn.pid"
LOCK_FILE="$RUN_DIR/deploy.lock"
STATE_FILE="$RUN_DIR/deployments.tsv"
DEPLOY_LOG="$RUN_DIR/deployments.log"
DB_PATH="$DATA_DIR/app.db"
APP_USER="${APP_USER:-app}"
VENV="${TASK87_VENV:-/opt/task87-venv}"
GUNICORN="$VENV/bin/gunicorn"
FLASK="$VENV/bin/flask"
DATABASE_URL="${DATABASE_URL:-sqlite:////srv/microblog/data/app.db}"
SECRET_KEY="${SECRET_KEY:-${TASK87_SECRET_KEY:-legacy-app-local-key}}"
HOST_URL="${HOST_URL:-http://127.0.0.1:8080}"

mkdir -p "$RELEASES_DIR" "$RUN_DIR" "$BACKUP_DIR" "$SNAPSHOT_DIR" "$DATA_DIR" "$LOGS_DIR"
chown "$APP_USER:$APP_USER" "$DATA_DIR" "$BACKUP_DIR" "$SNAPSHOT_DIR" "$LOGS_DIR" 2>/dev/null || true
touch "$STATE_FILE" "$DEPLOY_LOG"
chmod 0640 "$STATE_FILE" "$DEPLOY_LOG" 2>/dev/null || true

# Keep one deployment in flight per host/environment.
exec 9>"$LOCK_FILE"
if ! flock -x 9; then
  printf 'another deployment is already running on %s\n' "$root" >&2
  exit 1
fi

log() {
  local message=$1
  local timestamp
  timestamp=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  printf '[%s] %s env=%s mode=%s message=%s\n' \
    "$timestamp" "${HOSTNAME:-host}" "$environment" "$mode" "$message" >&2
  printf '%s\t%s\t%s\n' "$timestamp" "$environment" "$message" >>"$DEPLOY_LOG"
}

record_event() {
  local status=$1
  local record_release=$2
  local previous_release=$3
  local backup_path=$4
  local snapshot_path=$5
  local action=${6:-deploy}
  local timestamp
  timestamp=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$timestamp" "$environment" "$record_release" "$status" \
    "$previous_release" "$backup_path" "$snapshot_path" "$action" >>"$STATE_FILE"
}

snapshot_database() {
  local source=$1
  local destination=$2
  local parent
  parent=$(dirname "$destination")
  mkdir -p "$parent"
  if [[ ! -e "$source" ]]; then
    printf 'absent\n' >"$destination"
    chown "$APP_USER:$APP_USER" "$destination" 2>/dev/null || true
    return 0
  fi
  python3 - "$source" "$destination" <<'PY'
import sqlite3
import sys
source, destination = sys.argv[1:]
source_conn = sqlite3.connect(f"file:{source}?mode=ro", uri=True)
destination_conn = sqlite3.connect(destination)
try:
    with destination_conn:
        source_conn.backup(destination_conn)
finally:
    destination_conn.close()
    source_conn.close()
PY
  chown "$APP_USER:$APP_USER" "$destination" 2>/dev/null || true
  chmod 0640 "$destination" 2>/dev/null || true
}

restore_database() {
  local snapshot=$1
  [[ -f "$snapshot" ]] || { printf 'snapshot does not exist: %s\n' "$snapshot" >&2; return 1; }
  if grep -qx 'absent' "$snapshot" 2>/dev/null; then
    rm -f "$DB_PATH" "$DB_PATH-wal" "$DB_PATH-shm" "$DB_PATH-journal"
  else
    python3 - "$snapshot" "$DB_PATH" <<'PY'
import sqlite3
import sys
source, destination = sys.argv[1:]
source_conn = sqlite3.connect(f"file:{source}?mode=ro", uri=True)
destination_conn = sqlite3.connect(destination)
try:
    with destination_conn:
        source_conn.backup(destination_conn)
finally:
    destination_conn.close()
    source_conn.close()
PY
  fi
  rm -f "$DB_PATH-wal" "$DB_PATH-shm" "$DB_PATH-journal"
  if [[ -e "$DB_PATH" ]]; then
    chown "$APP_USER:$APP_USER" "$DB_PATH"
    chmod 0640 "$DB_PATH"
  fi
}

current_target() {
  if [[ -L "$CURRENT_LINK" ]]; then
    readlink -f "$CURRENT_LINK" || true
  elif [[ -d "$CURRENT_LINK" ]]; then
    printf '%s\n' "$(cd "$CURRENT_LINK" && pwd)"
  else
    printf '%s/baseline\n' "$RELEASES_DIR"
  fi
}

switch_current() {
  local release_dir=$1
  local temp_link="$CURRENT_LINK.tmp.$$"
  rm -f "$temp_link"
  ln -s "$release_dir" "$temp_link"
  if [[ -e "$CURRENT_LINK" || -L "$CURRENT_LINK" ]]; then
    rm -rf "$CURRENT_LINK"
  fi
  mv "$temp_link" "$CURRENT_LINK"
  printf '%s\n' "$(basename "$release_dir")" >"$RUN_DIR/current-release"
}

stop_app() {
  local pid
  if [[ ! -s "$PID_FILE" ]]; then
    return 0
  fi
  pid=$(tr -cd '0-9' <"$PID_FILE" || true)
  if [[ -z "$pid" ]]; then
    rm -f "$PID_FILE"
    return 0
  fi
  kill -TERM "$pid" 2>/dev/null || true
  for _ in $(seq 1 100); do
    if ! kill -0 "$pid" 2>/dev/null; then
      break
    fi
    sleep 0.1
  done
  if kill -0 "$pid" 2>/dev/null; then
    kill -KILL "$pid" 2>/dev/null || true
    sleep 1
  fi
  if kill -0 "$pid" 2>/dev/null; then
    printf 'application did not stop after SIGKILL (pid %s)\n' "$pid" >&2
    return 1
  fi
  rm -f "$PID_FILE"
}

start_release() {
  local release_dir=$1
  local pid_path=$2
  local expected_revision=${3:-}
  [[ -d "$release_dir" ]] || { printf 'release directory missing: %s\n' "$release_dir" >&2; return 1; }
  [[ -x "$GUNICORN" ]] || { printf 'Gunicorn missing: %s\n' "$GUNICORN" >&2; return 1; }
  [[ -x "$FLASK" ]] || { printf 'Flask CLI missing: %s\n' "$FLASK" >&2; return 1; }
  if [[ -s "$pid_path" ]]; then
    local old
    old=$(tr -cd '0-9' <"$pid_path" || true)
    [[ -z "$old" || ! -e "/proc/$old" ]] || { printf 'application is still running (pid %s)\n' "$old" >&2; return 1; }
  fi
  rm -f "$pid_path"
  (
    cd "$release_dir"
    # Gunicorn daemonizes and outlives this controller.  Do not let it
    # inherit the deployment lock file descriptor, which would otherwise make
    # the next rollback wait forever for the previous deployment.
    exec 9>&-
    runuser -u "$APP_USER" -- env \
      FLASK_APP=microblog.py \
      DATABASE_URL="$DATABASE_URL" \
      SECRET_KEY="$SECRET_KEY" \
      LOG_TO_STDOUT=1 \
      "$GUNICORN" \
        --daemon \
        --workers 2 \
        --bind 0.0.0.0:8080 \
        --pid "$pid_path" \
        --access-logfile "$LOGS_DIR/access.log" \
        --error-logfile "$LOGS_DIR/error.log" \
        microblog:app
  )
  local pid=
  for _ in $(seq 1 50); do
    if [[ -s "$pid_path" ]]; then
      pid=$(tr -cd '0-9' <"$pid_path" || true)
      if [[ -n "$pid" && -e "/proc/$pid" ]]; then
        sleep 1
        return 0
      fi
    fi
    sleep 0.1
  done
  printf 'Gunicorn did not create a live pid for %s\n' "$release_dir" >&2
  return 1
}

verify_http() {
  local release_dir=$1
  local expected_revision=${2:-}
  local attempt code marker
  for attempt in $(seq 1 30); do
    code=$(curl --silent --show-error --output /dev/null --write-out '%{http_code}' \
      --max-time 3 "$HOST_URL/auth/login" 2>/dev/null || printf '000')
    [[ "$code" == 200 ]] && break
    sleep 1
  done
  [[ "$code" == 200 ]] || { printf 'health check failed for %s (HTTP %s)\n' "$release_dir" "${code:-none}" >&2; return 1; }
  if [[ -n "$expected_revision" ]]; then
    marker=$(curl --silent --show-error --max-time 3 "$HOST_URL/static/version.txt" 2>/dev/null || true)
    if [[ "$marker" != *"$expected_revision"* ]]; then
      printf 'version marker mismatch for %s: %s\n' "$release_dir" "$marker" >&2
      return 1
    fi
  fi
}

release_marker() {
  local release_dir=$1
  if [[ -f "$release_dir/app/static/version.txt" ]]; then
    tr -d '[:space:]' <"$release_dir/app/static/version.txt"
  fi
}

extract_release() {
  local release_dir=$1
  local archive_path=$2
  local temp_dir
  temp_dir=$(mktemp -d "${TMPDIR:-/tmp}/microblog-extract.XXXXXX")
  trap 'rm -rf "$temp_dir"' RETURN
  mkdir -p "$release_dir"
  tar -xzf "$archive_path" -C "$temp_dir"
  local extracted="$temp_dir/microblog-release"
  [[ -f "$extracted/microblog.py" ]] || { printf 'archive has no microblog.py\n' >&2; return 1; }
  [[ -d "$extracted/migrations" ]] || { printf 'archive has no migrations directory\n' >&2; return 1; }
  rm -rf "$release_dir"
  mkdir -p "$release_dir"
  cp -a "$extracted"/. "$release_dir/"
  rm -rf "$temp_dir"
  trap - RETURN
  chown -R "$APP_USER:$APP_USER" "$release_dir"
  chmod -R u+rwX "$release_dir"
}

run_migration() {
  local release_dir=$1
  (
    cd "$release_dir"
    runuser -u "$APP_USER" -- env \
      FLASK_APP=microblog.py \
      DATABASE_URL="$DATABASE_URL" \
      SECRET_KEY="$SECRET_KEY" \
      LOG_TO_STDOUT=1 \
      "$FLASK" db upgrade
  )
  # Translation compilation is intentionally not part of the deployment gate:
  # the supplied venv does not install the pybabel executable, while the
  # migrations and runtime application are available and validated here.
}

latest_success() {
  [[ -s "$STATE_FILE" ]] || { printf 'baseline\n'; return; }
  awk -F '\t' -v env="$environment" '
    $2 == env && $4 == "success" { release = $3 }
    END { if (release != "") print release }
  ' "$STATE_FILE"
}

release_recorded_success() {
  local requested=$1
  [[ "$requested" == baseline && -d "$RELEASES_DIR/baseline" ]] && return 0
  [[ -s "$STATE_FILE" ]] || return 1
  awk -F '\t' -v env="$environment" -v release="$requested" '
    $2 == env && $3 == release && $4 == "success" { found = 1 }
    END { exit(found ? 0 : 1) }
  ' "$STATE_FILE"
}

find_target_release() {
  if [[ -n "$release_id" ]]; then
    printf '%s\n' "$release_id"
  elif [[ "$known_good" -eq 1 ]]; then
    latest_success
  else
    usage >&2
    exit 2
  fi
}

list_releases() {
  printf 'environment\trelease\tstatus\tmode\n'
  [[ -s "$STATE_FILE" ]] || return 0
  awk -F '\t' -v env="$environment" '
    $2 == env && $4 == "success" {
      printf "%s\t%s\t%s\t%s\n", $2, $3, $4, $8
    }
  ' "$STATE_FILE"
}

rollback_release() {
  local target_release=$1
  local target_dir="$RELEASES_DIR/$target_release"
  local original_target
  local original_release
  local original_backup
  local original_marker
  local target_snapshot
  local target_marker
  local current_started=0
  local original_started=0

  original_target=$(current_target)
  if [[ -z "$original_target" || ! -d "$original_target" ]]; then
    printf 'current release is unavailable: %s\n' "$original_target" >&2
    return 1
  fi
  original_release=$(basename "$original_target")
  [[ -d "$target_dir" ]] || { printf 'release does not exist: %s\n' "$target_release" >&2; return 1; }
  release_recorded_success "$target_release" || {
    printf 'release is not recorded as a successful deployment: %s\n' "$target_release" >&2
    return 1
  }

  if [[ "$target_release" == "$original_release" ]]; then
    log "manual rollback requested same release $target_release; health-check only"
    target_marker=$(release_marker "$target_dir")
    verify_http "$target_dir" "$target_marker"
    printf 'release is already current: %s\n' "$target_release"
    return 0
  fi

  original_backup="$BACKUP_DIR/manual-rollback-$(date -u +%Y%m%dT%H%M%SZ)-$$.db"
  target_snapshot="$SNAPSHOT_DIR/$target_release.db"
  target_marker=$(release_marker "$target_dir")
  original_marker=$(release_marker "$original_target")

  log "manual rollback beginning: $target_release (from $original_release)"
  snapshot_database "$DB_PATH" "$original_backup"
  stop_app || return 1
  current_started=1

  # A successful CI deployment always stores the post-migration snapshot.  If
  # a target predates the CI release or is the hand-provisioned baseline, code
  # rollback is still valid and the live database is intentionally retained.
  if [[ -f "$target_snapshot" ]]; then
    restore_database "$target_snapshot"
    log "restored database snapshot for $target_release"
  else
    log "no database snapshot for $target_release; retaining current database"
  fi

  if ! switch_current "$target_dir" || ! start_release "$target_dir" "$PID_FILE" "$target_marker"; then
    log "manual rollback failed while starting $target_release; restoring $original_release"
    stop_app || true
    restore_database "$original_backup" || true
    switch_current "$original_target" || true
    start_release "$original_target" "$PID_FILE" "$original_marker" || true
    record_event failed "$target_release" "$original_release" "$original_backup" "$target_snapshot" rollback
    return 1
  fi

  if ! verify_http "$target_dir" "$target_marker"; then
    log "manual rollback health check failed for $target_release; restoring $original_release"
    stop_app || true
    restore_database "$original_backup" || true
    switch_current "$original_target" || true
    start_release "$original_target" "$PID_FILE" "$original_marker" || true
    record_event failed "$target_release" "$original_release" "$original_backup" "$target_snapshot" rollback
    return 1
  fi

  record_event success "$target_release" "$original_release" "$original_backup" "$target_snapshot" rollback
  log "manual rollback completed: $target_release"
  printf 'manual rollback completed: %s\n' "$target_release"
}

deploy_release() {
  local candidate_dir="$RELEASES_DIR/$release_id"
  local previous_target
  local previous_release
  local previous_marker
  local before_backup
  local after_snapshot
  local started=0

  previous_target=$(current_target)
  if [[ -z "$previous_target" || ! -d "$previous_target" ]]; then
    printf 'current release is unavailable: %s\n' "$previous_target" >&2
    return 1
  fi
  previous_release=$(basename "$previous_target")
  previous_marker=$(release_marker "$previous_target")

  before_backup="$BACKUP_DIR/$environment-$(date -u +%Y%m%dT%H%M%SZ)-$$.db"
  after_snapshot="$SNAPSHOT_DIR/$release_id.db"
  log "deploy starting: $release_id (revision $revision) over $previous_release"

  if ! extract_release "$candidate_dir" "$archive"; then
    log "deploy failed during extraction"
    record_event failed "$release_id" "$previous_release" "$before_backup" "$after_snapshot" deploy
    return 1
  fi

  snapshot_database "$DB_PATH" "$before_backup"
  log "database backup created: $before_backup"
  if ! stop_app; then
    log "deploy failed while stopping the old application; old process left running"
    record_event failed "$release_id" "$previous_release" "$before_backup" "$after_snapshot" deploy
    return 1
  fi

  if ! run_migration "$candidate_dir"; then
    log "deploy failed during database migration"
    restore_database "$before_backup" || true
    switch_current "$previous_target" || true
    start_release "$previous_target" "$PID_FILE" "$previous_marker" || true
    record_event failed "$release_id" "$previous_release" "$before_backup" "$after_snapshot" deploy
    return 1
  fi

  # Capture the post-migration state while Gunicorn is stopped.  Manual
  # rollback restores exactly this snapshot for the matching release.
  if ! snapshot_database "$DB_PATH" "$after_snapshot"; then
    log "deploy failed while snapshotting the migrated database"
    restore_database "$before_backup" || true
    switch_current "$previous_target" || true
    start_release "$previous_target" "$PID_FILE" "$previous_marker" || true
    record_event failed "$release_id" "$previous_release" "$before_backup" "$after_snapshot" deploy
    return 1
  fi

  if ! start_release "$candidate_dir" "$PID_FILE" "$(release_marker "$candidate_dir")"; then
    log "deploy failed while starting the candidate release"
    stop_app || true
    restore_database "$before_backup" || true
    switch_current "$previous_target" || true
    start_release "$previous_target" "$PID_FILE" "$previous_marker" || true
    record_event failed "$release_id" "$previous_release" "$before_backup" "$after_snapshot" deploy
    return 1
  fi
  started=1

  if ! verify_http "$candidate_dir" "$(release_marker "$candidate_dir")"; then
    log "deploy failed during health check"
    stop_app || true
    restore_database "$before_backup" || true
    switch_current "$previous_target" || true
    start_release "$previous_target" "$PID_FILE" "$previous_marker" || true
    record_event failed "$release_id" "$previous_release" "$before_backup" "$after_snapshot" deploy
    return 1
  fi

  if ! switch_current "$candidate_dir"; then
    log "deploy failed while switching current; restoring $previous_release"
    stop_app || true
    restore_database "$before_backup" || true
    switch_current "$previous_target" || true
    start_release "$previous_target" "$PID_FILE" "$previous_marker" || true
    record_event failed "$release_id" "$previous_release" "$before_backup" "$after_snapshot" deploy
    return 1
  fi

  # Gunicorn was started before the switch.  Restart it from the final current
  # path so the process directory and application import path are identical to
  # the state that will survive a container reboot.
  stop_app || true
  start_release "$candidate_dir" "$PID_FILE" "$(release_marker "$candidate_dir")" || {
    log "deploy failed during final restart; restoring $previous_release"
    restore_database "$before_backup" || true
    switch_current "$previous_target" || true
    start_release "$previous_target" "$PID_FILE" "$previous_marker" || true
    record_event failed "$release_id" "$previous_release" "$before_backup" "$after_snapshot" deploy
    return 1
  }
  if ! verify_http "$candidate_dir" "$(release_marker "$candidate_dir")"; then
    log "deploy failed after final restart"
    stop_app || true
    restore_database "$before_backup" || true
    switch_current "$previous_target" || true
    start_release "$previous_target" "$PID_FILE" "$previous_marker" || true
    record_event failed "$release_id" "$previous_release" "$before_backup" "$after_snapshot" deploy
    return 1
  fi

  [[ "$started" -eq 1 ]]
  record_event success "$release_id" "$previous_release" "$before_backup" "$after_snapshot" deploy
  log "deploy completed: $release_id"
  printf 'deploy completed: %s\n' "$release_id"
}

case "$mode" in
  list)
    list_releases
    ;;
  deploy)
    if ! deploy_release; then
      printf 'deployment rolled back to %s\n' "$(current_target)" >&2
      exit 1
    fi
    ;;
  rollback)
    target_release=$(find_target_release)
    [[ -n "$target_release" ]] || { printf 'no successful release found\n' >&2; exit 1; }
    rollback_release "$target_release"
    ;;
esac
