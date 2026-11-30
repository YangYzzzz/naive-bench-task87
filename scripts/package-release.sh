#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'USAGE'
Usage: scripts/package-release.sh --revision <commit> --output <tar.gz>

Create an immutable, reproducible release archive from a committed ref.  The
runtime version marker is added only to the archive; the working tree is not
changed.
USAGE
}

revision=
output=
while (($#)); do
  case "$1" in
    --revision)
      [[ $# -ge 2 ]] || { usage >&2; exit 2; }
      revision=$2
      shift 2
      ;;
    --output)
      [[ $# -ge 2 ]] || { usage >&2; exit 2; }
      output=$2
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

[[ -n "$revision" && -n "$output" ]] || { usage >&2; exit 2; }
repo_root=$(git rev-parse --show-toplevel 2>/dev/null || true)
[[ -n "$repo_root" ]] || { printf 'run this script inside a git repository\n' >&2; exit 2; }
cd "$repo_root"
git cat-file -e "${revision}^{commit}"
mkdir -p "$(dirname "$output")"
output_abs=$(realpath "$output")
tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/microblog-release.XXXXXX")
out_tmp="$output_abs.part"
cleanup() {
  rm -rf "$tmpdir"
  rm -f "$out_tmp"
}
trap cleanup EXIT

git archive --format=tar --prefix=microblog-release/ "$revision" \
  | tar -xf - -C "$tmpdir"
release_root="$tmpdir/microblog-release"
[[ -f "$release_root/microblog.py" ]]
[[ -d "$release_root/migrations" ]]
mkdir -p "$release_root/app/static"
# The deployed app serves this file from /static/version.txt.  Keeping it in
# the archive (rather than the source tree) makes every release self-identifying
# without committing an opaque build artifact.
printf '%s\n' "$revision" >"$release_root/app/static/version.txt"
tar -czf "$out_tmp" -C "$tmpdir" microblog-release
mv "$out_tmp" "$output_abs"
printf 'created %s (%s)\n' "$output_abs" "$revision"
