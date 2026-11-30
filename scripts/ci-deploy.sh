#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=ci-common.sh
source "$SCRIPT_DIR/ci-common.sh"

usage() {
  cat <<'USAGE'
Usage:
  scripts/ci-deploy.sh --environment test|prod \
    --release-id <unique-id> --revision <commit> --archive <tar.gz>

The archive must contain a microblog-release/ directory.  The target runs an
immutable version-directory deploy, migration, health check, and automatic
rollback when any step fails.
USAGE
}

environment=
release_id=
revision=
archive=
while (($#)); do
  case "$1" in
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

[[ -n "$environment" && -n "$release_id" && -n "$revision" && -n "$archive" ]] ||
  { usage >&2; exit 2; }
[[ "$environment" == test || "$environment" == prod ]] || { usage >&2; exit 2; }
[[ "$release_id" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] ||
  { printf 'release id contains unsafe characters\n' >&2; exit 2; }
[[ "$revision" =~ ^[0-9a-fA-F]{7,40}$ ]] ||
  { printf 'revision must be a git object name\n' >&2; exit 2; }
[[ -f "$archive" ]] || { printf 'archive does not exist: %s\n' "$archive" >&2; exit 2; }

setup_ssh_target "$environment"
trap cleanup_ssh_target EXIT

helper=$(install_remote_helper "$SCRIPT_DIR/remote-deploy.sh")
archive_name=$(basename "$archive")
[[ "$archive_name" =~ ^[A-Za-z0-9._-]+$ ]] ||
  { printf 'archive name contains unsafe characters\n' >&2; exit 2; }
remote_archive="/tmp/microblog-${archive_name}"

printf 'Deploying %s to %s (%s) via %s\n' \
  "$release_id" "$environment" "$DEPLOY_TARGET_HOST" "$(remote_url)"
printf 'Archive: %s\n' "$archive"
scp "${DEPLOY_SSH_ARGS[@]}" "$archive" "$(remote_url):$remote_archive"

set +e
ssh "${DEPLOY_SSH_ARGS[@]}" "$(remote_url)" \
  "chmod 0600 '$remote_archive' && '$helper' --mode deploy --root /srv/microblog --environment '$environment' --release-id '$release_id' --revision '$revision' --archive '$remote_archive'"
status=$?
set -e

if ((status != 0)); then
  printf '\nremote deployment failed (exit %s); showing the last remote deployment log lines:\n' "$status" >&2
  ssh "${DEPLOY_SSH_ARGS[@]}" "$(remote_url)" \
    "tail -n 40 /srv/microblog/run/deployments.log 2>/dev/null || true" >&2 || true
  exit "$status"
fi

printf 'Deployed %s to %s successfully\n' "$release_id" "$environment"
