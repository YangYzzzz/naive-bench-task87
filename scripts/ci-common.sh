#!/usr/bin/env bash
# Shared SSH target handling for the CI and manual CLI wrappers.
# This file is sourced; it intentionally contains no commands at the top level.

setup_ssh_target() {
  local environment=${1:?environment required}

  case "$environment" in
    test)
      DEPLOY_TARGET_HOST=${DEPLOY_HOST:-${TEST_HOST:-test-server}}
      DEPLOY_TARGET_USER=${DEPLOY_USER:-${TEST_USER:-root}}
      ;;
    prod)
      DEPLOY_TARGET_HOST=${DEPLOY_HOST:-${PROD_HOST:-prod-server}}
      DEPLOY_TARGET_USER=${DEPLOY_USER:-${PROD_USER:-root}}
      ;;
    *)
      printf 'unsupported environment: %s\n' "$environment" >&2
      return 2
      ;;
  esac

  [[ "$DEPLOY_TARGET_HOST" =~ ^[A-Za-z0-9._:-]+$ ]] ||
    { printf 'invalid deployment host\n' >&2; return 2; }
  [[ "$DEPLOY_TARGET_USER" =~ ^[A-Za-z0-9._-]+$ ]] ||
    { printf 'invalid deployment user\n' >&2; return 2; }

  DEPLOY_TARGET_KEY=${DEPLOY_SSH_KEY:-${TASK87_SSH_KEY:-}}
  DEPLOY_KEY_TEMP=
  DEPLOY_KEY_PATH=
  if [[ -n "$DEPLOY_TARGET_KEY" && -f "$DEPLOY_TARGET_KEY" ]]; then
    DEPLOY_KEY_PATH=$DEPLOY_TARGET_KEY
  elif [[ -n "$DEPLOY_TARGET_KEY" ]]; then
    DEPLOY_KEY_PATH=$(mktemp "${TMPDIR:-/tmp}/microblog-deploy-key.XXXXXX")
    printf '%s\n' "$DEPLOY_TARGET_KEY" >"$DEPLOY_KEY_PATH"
    chmod 600 "$DEPLOY_KEY_PATH"
    DEPLOY_KEY_TEMP=$DEPLOY_KEY_PATH
  elif [[ -f "${HOME:-/root}/.ssh/id_ed25519" ]]; then
    DEPLOY_KEY_PATH=${HOME:-/root}/.ssh/id_ed25519
  fi

  DEPLOY_SSH_ARGS=(
    -o BatchMode=yes
    -o ConnectTimeout=15
    -o StrictHostKeyChecking=no
    -o UserKnownHostsFile=/dev/null
  )
  if [[ -n "$DEPLOY_KEY_PATH" ]]; then
    DEPLOY_SSH_ARGS+=(-i "$DEPLOY_KEY_PATH")
  fi
}

cleanup_ssh_target() {
  if [[ -n "${DEPLOY_KEY_TEMP:-}" && -f "$DEPLOY_KEY_TEMP" ]]; then
    rm -f "$DEPLOY_KEY_TEMP"
  fi
}

remote_url() {
  printf '%s@%s' "$DEPLOY_TARGET_USER" "$DEPLOY_TARGET_HOST"
}

install_remote_helper() {
  local helper=$1
  local remote_dir=/srv/microblog/.ci
  local remote_file="$remote_dir/$(basename "$helper")"
  [[ -f "$helper" ]] || { printf 'helper missing: %s\n' "$helper" >&2; return 1; }
  ssh "${DEPLOY_SSH_ARGS[@]}" "$(remote_url)" \
    "mkdir -p '$remote_dir' && install -m 0700 /dev/null '$remote_file'"
  scp "${DEPLOY_SSH_ARGS[@]}" "$helper" "$(remote_url):$remote_file"
  printf '%s\n' "$remote_file"
}
