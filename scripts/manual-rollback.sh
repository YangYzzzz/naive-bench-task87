#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=ci-common.sh
source "$SCRIPT_DIR/ci-common.sh"

usage() {
  cat <<'USAGE'
Usage:
  scripts/manual-rollback.sh --environment test|prod --release <release-id>
  scripts/manual-rollback.sh --environment test|prod --known-good
  scripts/manual-rollback.sh --environment test|prod --list

List successful releases or roll a target host to a release recorded by the
CI workflow.  The command is intentionally CLI-only and uses the supplied
environment SSH credentials.
USAGE
}

environment=
target_release=
known_good=0
list_only=0
while (($#)); do
  case "$1" in
    --environment)
      [[ $# -ge 2 ]] || { usage >&2; exit 2; }
      environment=$2
      shift 2
      ;;
    --release)
      [[ $# -ge 2 ]] || { usage >&2; exit 2; }
      target_release=$2
      shift 2
      ;;
    --known-good)
      known_good=1
      shift
      ;;
    --list)
      list_only=1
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

[[ -n "$environment" ]] || { usage >&2; exit 2; }
if [[ "$list_only" -eq 1 ]]; then
  [[ -z "$target_release" && "$known_good" -eq 0 ]] ||
    { usage >&2; exit 2; }
elif [[ $(( ${target_release:+1} + $known_good )) -eq 1 ]]; then
  if [[ -n "$target_release" ]]; then
    [[ "$target_release" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] ||
      { printf 'release id contains unsafe characters\n' >&2; exit 2; }
  fi
else
  usage >&2
  exit 2
fi

setup_ssh_target "$environment"
trap cleanup_ssh_target EXIT

helper=$(install_remote_helper "$SCRIPT_DIR/remote-deploy.sh")
remote_args=(--mode)
if [[ "$list_only" -eq 1 ]]; then
  remote_args+=(list --root /srv/microblog --environment "$environment")
else
  remote_args+=(rollback --root /srv/microblog --environment "$environment")
  if [[ -n "$target_release" ]]; then
    remote_args+=(--release-id "$target_release")
  else
    remote_args+=(--known-good)
  fi
fi

printf 'Target: %s (%s)\n' "$environment" "$(remote_url)"
ssh "${DEPLOY_SSH_ARGS[@]}" "$(remote_url)" "$helper ${remote_args[*]}"
