#!/usr/bin/env bash
# Re-vendor OpenReplay Helm charts from upstream and apply openreplay/patches/*.patch.
#
# Usage:
#   scripts/sync-openreplay.sh <tag-or-sha> [<chart-version> | <openreplay-version> <databases-version>]
#   scripts/sync-openreplay.sh --check
#   scripts/sync-openreplay.sh --dry-run <tag-or-sha>
#
# Examples:
#   scripts/sync-openreplay.sh v1.28.0 0.3.0
#   scripts/sync-openreplay.sh v1.28.0 0.2.4 0.2.3
#   scripts/sync-openreplay.sh --check
#   scripts/sync-openreplay.sh --dry-run v1.28.0

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
UPSTREAM_FILE="${REPO_ROOT}/openreplay/UPSTREAM"
PATCH_DIR="${REPO_ROOT}/openreplay/patches"
TEST_VALUES="${REPO_ROOT}/openreplay/test-values.yaml"

die() {
  echo "error: $*" >&2
  exit 1
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "missing required command: $1"
}

load_upstream() {
  [[ -f "${UPSTREAM_FILE}" ]] || die "missing ${UPSTREAM_FILE}"
  # shellcheck disable=SC1090
  source "${UPSTREAM_FILE}"
  [[ -n "${REPO:-}" ]] || die "REPO not set in ${UPSTREAM_FILE}"
}

set_chart_field() {
  local file="$1" key="$2" value="$3"
  local tmp="${file}.tmp.$$"
  awk -v k="$key" -v v="$value" '
    !done && $0 ~ ("^" k ":") { print k ": " v; done = 1; next }
    { print }
    END { if (!done) exit 1 }
  ' "$file" > "$tmp" || { rm -f "$tmp"; die "failed to set ${key} in ${file}"; }
  mv "$tmp" "$file"
}

read_chart_version() {
  local file="$1"
  awk '/^version:/ { print $2; exit }' "$file"
}

fetch_upstream() {
  local dest="$1" repo="$2" ref="$3"
  mkdir -p "$dest"
  git -C "$dest" init -q
  git -C "$dest" remote add origin "$repo"
  git -C "$dest" sparse-checkout init --cone
  git -C "$dest" sparse-checkout set scripts/helmcharts/openreplay scripts/helmcharts/databases
  if [[ "$ref" =~ ^[0-9a-f]{40}$ ]]; then
    git -C "$dest" fetch -q --depth=1 --filter=blob:none origin "$ref"
  else
    git -C "$dest" fetch -q --depth=1 --filter=blob:none origin "refs/tags/${ref}:refs/tags/${ref}"
  fi
  git -C "$dest" checkout -q FETCH_HEAD
  git -C "$dest" rev-parse HEAD
}

install_pristine_charts() {
  local upstream_dir="$1" target_root="$2"
  local src_or="${upstream_dir}/scripts/helmcharts/openreplay"
  local src_db="${upstream_dir}/scripts/helmcharts/databases"
  [[ -d "$src_or" && -d "$src_db" ]] || die "upstream checkout missing openreplay or databases charts"

  mkdir -p "${target_root}/charts"
  rm -rf "${target_root}/charts/openreplay" "${target_root}/charts/openreplay-databases"
  cp -a "$src_or" "${target_root}/charts/openreplay"
  cp -a "$src_db" "${target_root}/charts/openreplay-databases"
}

apply_patches() {
  local target_root="$1" continue_on_error="${2:-false}" quiet="${3:-false}"
  local failed=0
  local patch name subject
  shopt -s nullglob
  local patches=("${PATCH_DIR}"/*.patch)
  shopt -u nullglob

  for patch in "${patches[@]}"; do
    name="$(basename "$patch")"
    subject="$(awk '/^Subject: / { sub(/^Subject: /, ""); print; exit }' "$patch")"
    local apply_rc=0
    if [[ "$quiet" == "true" ]]; then
      git -C "$target_root" apply --3way "$patch" >/dev/null 2>&1 || apply_rc=$?
    else
      git -C "$target_root" apply --3way "$patch" || apply_rc=$?
    fi
    if [[ "$apply_rc" -eq 0 ]]; then
      git -C "$target_root" add -A
      if git -C "$target_root" diff --cached --quiet; then
        if [[ "$quiet" != "true" ]]; then
          echo "already upstream (drop patch) ${name}: ${subject}"
        fi
      else
        if [[ "$quiet" != "true" ]]; then
          echo "applied ${name}: ${subject}"
        fi
        git -C "$target_root" commit -q --no-verify --no-gpg-sign -m "$name"
      fi
    else
      if [[ "$quiet" != "true" ]]; then
        echo "CONFLICT in ${name}: ${subject}" >&2
      fi
      if [[ "$continue_on_error" == "true" ]]; then
        failed=$((failed + 1))
        git -C "$target_root" reset -q --hard HEAD
        git -C "$target_root" clean -qfd
      else
        die "patch failed: ${name} (${subject})"
      fi
    fi
  done
  return "$failed"
}

prepare_patch_repo() {
  local tmp_dir="$1" upstream_dir="$2" target_commit="$3"
  local build_dir="${tmp_dir}/build"
  mkdir -p "$build_dir"

  # Seed the scratch repo with pinned base and intermediate blobs so git apply --3way can merge cleanly.
  if [[ -n "${COMMIT:-}" && "$target_commit" != "$COMMIT" ]]; then
    fetch_upstream "${tmp_dir}/pinned" "$REPO" "$COMMIT" >/dev/null
    install_pristine_charts "${tmp_dir}/pinned" "$build_dir"
    init_temp_git "$build_dir"
    apply_patches "$build_dir" "false" "true"
    install_pristine_charts "$upstream_dir" "$build_dir"
    git -C "$build_dir" add -A
    git -C "$build_dir" commit -q --allow-empty --no-verify --no-gpg-sign -m "upstream ${target_commit}"
  else
    install_pristine_charts "$upstream_dir" "$build_dir"
    init_temp_git "$build_dir"
  fi
}

apply_release_metadata() {
  local target_root="$1" or_ver="$2" db_ver="$3"
  set_chart_field "${target_root}/charts/openreplay/Chart.yaml" "version" "$or_ver"
  set_chart_field "${target_root}/charts/openreplay-databases/Chart.yaml" "name" "openreplay-databases"
  set_chart_field "${target_root}/charts/openreplay-databases/Chart.yaml" "version" "$db_ver"
}

needs_dep_build() {
  local chart_dir="$1"
  [[ -f "${chart_dir}/Chart.lock" ]] && return 0
  local dep
  while IFS= read -r dep; do
    [[ -n "$dep" && ! -d "${chart_dir}/charts/${dep}" ]] && return 0
  done < <(awk '/^dependencies:/{in_deps=1; next} in_deps && /^[^ ]/{in_deps=0} in_deps && /^  - name:/{print $3}' "${chart_dir}/Chart.yaml")
  return 1
}

check_openreplay_lint() {
  local lint_out="$1" lint_rc="$2"
  [[ "$lint_rc" -eq 0 ]] && return 0

  # Helm v4 errors on vendored charts/* dirs absent from Chart.yaml; accept only that exact error.
  local error_lines unexpected_lines unexpected_fatal
  error_lines="$(printf '%s\n' "$lint_out" | grep '^\[ERROR\]' || true)"
  [[ -n "$error_lines" ]] || die "helm lint failed on openreplay with no [ERROR] diagnostic"
  printf '%s\n' "$error_lines" | grep -q '^\[ERROR\] .*: chart metadata is missing these dependencies:' \
    || die "helm lint failed on openreplay"
  unexpected_lines="$(printf '%s\n' "$error_lines" | grep -v '^\[ERROR\] .*: chart metadata is missing these dependencies:' || true)"
  [[ -z "$unexpected_lines" ]] || die "helm lint failed on openreplay"
  unexpected_fatal="$(printf '%s\n' "$lint_out" | grep '^Error:' | grep -v '^Error: 1 chart(s) linted, 1 chart(s) failed$' || true)"
  [[ -z "$unexpected_fatal" ]] || die "helm lint failed on openreplay"
}

validate_charts() {
  local target_root="$1"
  local or_dir="${target_root}/charts/openreplay"
  local db_dir="${target_root}/charts/openreplay-databases"

  for dir in "$or_dir" "$db_dir"; do
    if needs_dep_build "$dir"; then
      helm dependency build --skip-refresh "$dir"
    fi
  done

  helm lint "$db_dir" -f "$TEST_VALUES"

  local lint_out lint_rc=0
  lint_out="$(helm lint "$or_dir" -f "$TEST_VALUES" 2>&1)" || lint_rc=$?
  echo "$lint_out"
  check_openreplay_lint "$lint_out" "$lint_rc"

  helm template databases "$db_dir" -f "$TEST_VALUES" >/dev/null
  helm template openreplay "$or_dir" -f "$TEST_VALUES" >/dev/null
  echo "validated openreplay and openreplay-databases (lint + template)"
}

init_temp_git() {
  local dir="$1"
  git -C "$dir" init -q
  git -C "$dir" config user.name "sync-openreplay"
  git -C "$dir" config user.email "sync-openreplay@localhost"
  git -C "$dir" add -A
  git -C "$dir" commit -q --no-verify --no-gpg-sign -m "upstream"
}

TMP_DIR=""
cleanup() {
  [[ -n "${TMP_DIR}" ]] && rm -rf "${TMP_DIR}"
}

main() {
  require_cmd git
  require_cmd helm
  require_cmd awk
  load_upstream

  [[ $# -ge 1 ]] || die "usage: $0 <tag-or-sha> [<chart-version> | <openreplay-version> <databases-version>] | --check | --dry-run <tag-or-sha>"

  TMP_DIR="$(mktemp -d)"
  trap cleanup EXIT
  local tmp_dir="$TMP_DIR"

  if [[ "$1" == "--check" ]]; then
    [[ -n "${COMMIT:-}" ]] || die "COMMIT not set in ${UPSTREAM_FILE}"
    local or_ver="${OPENREPLAY_CHART_VERSION:-$(read_chart_version "${REPO_ROOT}/charts/openreplay/Chart.yaml")}"
    local db_ver="${DATABASES_CHART_VERSION:-$(read_chart_version "${REPO_ROOT}/charts/openreplay-databases/Chart.yaml")}"

    fetch_upstream "${tmp_dir}/upstream" "$REPO" "$COMMIT" >/dev/null
    mkdir -p "${tmp_dir}/build"
    install_pristine_charts "${tmp_dir}/upstream" "${tmp_dir}/build"
    init_temp_git "${tmp_dir}/build"
    apply_patches "${tmp_dir}/build"
    apply_release_metadata "${tmp_dir}/build" "$or_ver" "$db_ver"
    validate_charts "${tmp_dir}/build"

    local diff_rc=0
    git diff --no-index --exit-code "${tmp_dir}/build/charts/openreplay" "${REPO_ROOT}/charts/openreplay" || diff_rc=1
    git diff --no-index --exit-code "${tmp_dir}/build/charts/openreplay-databases" "${REPO_ROOT}/charts/openreplay-databases" || diff_rc=1
    [[ "$diff_rc" -eq 0 ]] || die "committed charts differ from UPSTREAM (${COMMIT}) + openreplay/patches"
    echo "check passed: charts match UPSTREAM (${TAG:-$COMMIT} @ ${COMMIT}) + patches"
    return 0
  fi

  if [[ "$1" == "--dry-run" ]]; then
    [[ $# -eq 2 ]] || die "usage: $0 --dry-run <tag-or-sha>"
    local ref="$2"
    local commit
    commit="$(fetch_upstream "${tmp_dir}/upstream" "$REPO" "$ref")"
    echo "dry-run against ${ref} (${commit})"
    prepare_patch_repo "$tmp_dir" "${tmp_dir}/upstream" "$commit"
    local or_ver="${OPENREPLAY_CHART_VERSION:-$(read_chart_version "${REPO_ROOT}/charts/openreplay/Chart.yaml")}"
    local db_ver="${DATABASES_CHART_VERSION:-$(read_chart_version "${REPO_ROOT}/charts/openreplay-databases/Chart.yaml")}"
    if apply_patches "${tmp_dir}/build" "true"; then
      apply_release_metadata "${tmp_dir}/build" "$or_ver" "$db_ver"
      validate_charts "${tmp_dir}/build"
      echo "dry-run succeeded with 0 conflicts"
    else
      die "dry-run completed with patch conflicts against ${ref} (${commit})"
    fi
    return 0
  fi

  local ref="$1"
  local or_ver db_ver
  if [[ $# -eq 1 ]]; then
    or_ver="${OPENREPLAY_CHART_VERSION:-$(read_chart_version "${REPO_ROOT}/charts/openreplay/Chart.yaml")}"
    db_ver="${DATABASES_CHART_VERSION:-$(read_chart_version "${REPO_ROOT}/charts/openreplay-databases/Chart.yaml")}"
  elif [[ $# -eq 2 ]]; then
    or_ver="$2"
    db_ver="$2"
  elif [[ $# -eq 3 ]]; then
    or_ver="$2"
    db_ver="$3"
  else
    die "too many arguments"
  fi

  local commit new_tag
  commit="$(fetch_upstream "${tmp_dir}/upstream" "$REPO" "$ref")"
  if [[ "$ref" =~ ^[0-9a-f]{40}$ ]]; then
    new_tag="${TAG:-$ref}"
  else
    new_tag="$ref"
  fi

  prepare_patch_repo "$tmp_dir" "${tmp_dir}/upstream" "$commit"
  apply_patches "${tmp_dir}/build"
  apply_release_metadata "${tmp_dir}/build" "$or_ver" "$db_ver"
  validate_charts "${tmp_dir}/build"

  rm -rf "${REPO_ROOT}/charts/openreplay" "${REPO_ROOT}/charts/openreplay-databases"
  cp -a "${tmp_dir}/build/charts/openreplay" "${REPO_ROOT}/charts/openreplay"
  cp -a "${tmp_dir}/build/charts/openreplay-databases" "${REPO_ROOT}/charts/openreplay-databases"

  cat > "$UPSTREAM_FILE" <<EOF
REPO=${REPO}
TAG=${new_tag}
COMMIT=${commit}
OPENREPLAY_CHART_VERSION=${or_ver}
DATABASES_CHART_VERSION=${db_ver}
EOF

  echo "synced openreplay (${or_ver}) and openreplay-databases (${db_ver}) from ${new_tag} (${commit})"
}

main "$@"
