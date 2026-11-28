#!/usr/bin/env bash
# shellcheck disable=SC2329  # Test functions and cleanup are invoked indirectly via run_test/trap
set -euo pipefail

# Self-contained mock-AWS test suite for s3-deploy.sh.
# Compatible with macOS Bash 3.2 and Linux Bash 4/5.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
DEPLOY_SCRIPT="${REPO_ROOT}/s3-deploy.sh"

TMPDIR_ROOT=""
cleanup() {
  if [ -n "${TMPDIR_ROOT:-}" ] && [ -d "$TMPDIR_ROOT" ]; then
    rm -rf "$TMPDIR_ROOT"
  fi
}
trap cleanup EXIT

TMPDIR_ROOT="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/s3-deploy-test.XXXXXX")" && pwd)"
MOCK_BIN_DIR="${TMPDIR_ROOT}/bin"
mkdir -p "$MOCK_BIN_DIR"

# Create mock aws CLI in $TMPDIR_ROOT/bin/aws
cat <<'EOF' > "${MOCK_BIN_DIR}/aws"
#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -lt 2 ]; then
  echo "mock aws: insufficient arguments" >&2
  exit 2
fi

service="$1"
subcmd="$2"
shift 2

case "${service}:${subcmd}" in
  s3api:list-objects-v2)
    if [ -n "${MOCK_S3_INVENTORY:-}" ] && [ -s "$MOCK_S3_INVENTORY" ]; then
      cat "$MOCK_S3_INVENTORY"
    else
      printf 'None\n'
    fi
    ;;
  s3:cp)
    src=""
    dst=""
    cache_ctrl=""
    content_type=""
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --cache-control)
          cache_ctrl="${2:-}"
          shift 2
          ;;
        --cache-control=*)
          cache_ctrl="${1#*=}"
          shift
          ;;
        --content-type)
          content_type="${2:-}"
          shift 2
          ;;
        --content-type=*)
          content_type="${1#*=}"
          shift
          ;;
        --region|--profile|--acl|--metadata-directive|--endpoint-url)
          shift 2
          ;;
        --only-show-errors|--no-progress|--quiet)
          shift
          ;;
        --*)
          shift
          ;;
        *)
          if [ -z "$src" ]; then
            src="$1"
          elif [ -z "$dst" ]; then
            dst="$1"
          fi
          shift
          ;;
      esac
    done
    if [ -n "${MOCK_AWS_LOG:-}" ]; then
      printf 'CP\ts3 cp\t%s\t%s\t%s\n' "$dst" "$cache_ctrl" "$content_type" >> "$MOCK_AWS_LOG"
    fi
    ;;
  s3:rm)
    dst=""
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --region|--profile|--endpoint-url)
          shift 2
          ;;
        --only-show-errors|--quiet|--recursive)
          shift
          ;;
        --*)
          shift
          ;;
        *)
          if [ -z "$dst" ]; then
            dst="$1"
          fi
          shift
          ;;
      esac
    done
    if [ -n "${MOCK_AWS_LOG:-}" ]; then
      printf 'RM\ts3 rm\t%s\n' "$dst" >> "$MOCK_AWS_LOG"
    fi
    ;;
  cloudfront:create-invalidation)
    dist_id=""
    paths_tabbed=""
    in_paths=0
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --distribution-id)
          in_paths=0
          dist_id="${2:-}"
          shift 2
          ;;
        --distribution-id=*)
          in_paths=0
          dist_id="${1#*=}"
          shift
          ;;
        --paths)
          in_paths=1
          shift
          ;;
        --region|--profile|--endpoint-url)
          in_paths=0
          shift 2
          ;;
        --*)
          in_paths=0
          shift
          ;;
        *)
          if [ "$in_paths" -eq 1 ]; then
            paths_tabbed="${paths_tabbed}$(printf '\t%s' "$1")"
          fi
          shift
          ;;
      esac
    done
    if [ "${MOCK_AWS_FAIL_CF:-0}" = "1" ]; then
      echo "mock aws: simulated CloudFront invalidation failure" >&2
      exit 1
    fi
    if [ -n "${MOCK_AWS_LOG:-}" ]; then
      printf 'CF\t%s%s\n' "$dist_id" "$paths_tabbed" >> "$MOCK_AWS_LOG"
    fi
    ;;
  *)
    echo "mock aws: unsupported command '${service} ${subcmd}'" >&2
    exit 2
    ;;
esac
EOF
chmod +x "${MOCK_BIN_DIR}/aws"

export PATH="${MOCK_BIN_DIR}:${PATH}"

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  COLOR_GREEN="$(printf '\033[0;32m')"
  COLOR_RED="$(printf '\033[0;31m')"
  COLOR_RESET="$(printf '\033[0m')"
else
  COLOR_GREEN=""
  COLOR_RED=""
  COLOR_RESET=""
fi

PASSED_COUNT=0
FAILED_COUNT=0
TOTAL_COUNT=0
FAIL_REASON=""

file_md5() {
  local target="$1"
  if command -v md5sum >/dev/null 2>&1; then
    md5sum "$target" | awk '{print $1}'
  elif command -v md5 >/dev/null 2>&1; then
    md5 -q "$target"
  else
    echo "Error: neither md5sum nor md5 is available" >&2
    return 1
  fi
}

file_size() {
  local target="$1"
  wc -c < "$target" | tr -d '[:space:]'
}

reset_deploy_env() {
  unset S3_BUCKET CLOUDFRONT_DISTRIBUTION_ID IMMUTABLE_PREFIXES MAX_INVALIDATION_PATHS \
    SYNC_PARALLEL_JOBS DRY_RUN NO_DELETE SKIP_INVALIDATION FORCE_MUTABLE_RESYNC \
    FORCE_IMMUTABLE_RESYNC MOCK_S3_INVENTORY MOCK_AWS_LOG MOCK_AWS_FAIL_CF || true
}

create_file() {
  local path="$1"
  local content="$2"
  mkdir -p "$(dirname "$path")"
  printf '%s' "$content" > "$path"
}

add_inventory_entry() {
  local inv_file="$1"
  local key="$2"
  local src_file="$3"
  local custom_etag="${4:-}"
  local etag
  local size
  if [ -n "$custom_etag" ]; then
    etag="$custom_etag"
  else
    etag="$(file_md5 "$src_file")"
  fi
  size="$(file_size "$src_file")"
  printf '%s\t%s\t%s\n' "$key" "$etag" "$size" >> "$inv_file"
}

count_log_type() {
  local log_file="$1"
  local rec_type="$2"
  if [ ! -f "$log_file" ]; then
    printf '0\n'
    return 0
  fi
  awk -F'\t' -v t="$rec_type" '$1 == t { c++ } END { print c + 0 }' "$log_file"
}

get_cp_field() {
  local log_file="$1"
  local uri="$2"
  local field_idx="$3"
  if [ ! -f "$log_file" ]; then
    return 0
  fi
  awk -F'\t' -v u="$uri" -v idx="$field_idx" '$1 == "CP" && $3 == u { print $idx; exit }' "$log_file"
}

cf_has_path() {
  local log_file="$1"
  local target_path="$2"
  if [ ! -f "$log_file" ]; then
    return 1
  fi
  awk -F'\t' -v p="$target_path" '
    $1 == "CF" {
      for (i = 3; i <= NF; i++) {
        if ($i == p) {
          found = 1
          exit
        }
      }
    }
    END { exit (found ? 0 : 1) }
  ' "$log_file"
}

cf_path_count() {
  local log_file="$1"
  if [ ! -f "$log_file" ]; then
    printf '0\n'
    return 0
  fi
  awk -F'\t' '$1 == "CF" { print NF - 2; exit }' "$log_file"
}

cf_dist_id() {
  local log_file="$1"
  if [ ! -f "$log_file" ]; then
    return 0
  fi
  awk -F'\t' '$1 == "CF" { print $2; exit }' "$log_file"
}

rm_has_uri() {
  local log_file="$1"
  local uri="$2"
  if [ ! -f "$log_file" ]; then
    return 1
  fi
  awk -F'\t' -v u="$uri" '$1 == "RM" && $3 == u { found = 1; exit } END { exit (found ? 0 : 1) }' "$log_file"
}

assert_eq() {
  local expected="$1"
  local actual="$2"
  local label="$3"
  if [ "$expected" != "$actual" ]; then
    FAIL_REASON="${label}: expected '${expected}', got '${actual}'"
    return 1
  fi
}

assert_contains() {
  local haystack="$1"
  local needle="$2"
  local label="$3"
  case "$haystack" in
    *"$needle"*) return 0 ;;
    *)
      FAIL_REASON="${label}: expected output to contain '${needle}'"
      return 1
      ;;
  esac
}

assert_cf_has_path() {
  local log_file="$1"
  local target_path="$2"
  if ! cf_has_path "$log_file" "$target_path"; then
    FAIL_REASON="expected CloudFront invalidation to include '${target_path}'"
    return 1
  fi
}

assert_cf_not_has_path() {
  local log_file="$1"
  local target_path="$2"
  if cf_has_path "$log_file" "$target_path"; then
    FAIL_REASON="expected CloudFront invalidation NOT to include '${target_path}'"
    return 1
  fi
}

# 1. Empty bucket initial deploy
test_empty_bucket_initial_deploy() {
  reset_deploy_env
  local work_dir="${TMPDIR_ROOT}/t1"
  local dist_dir="${work_dir}/dist"
  local log_file="${work_dir}/aws.log"
  local inv_file="${work_dir}/inventory.tsv"
  mkdir -p "$dist_dir"
  : > "$inv_file"

  create_file "${dist_dir}/_astro/app.js" "console.log('app');"
  create_file "${dist_dir}/assets/logo.webp" "RIFFWEBP"
  create_file "${dist_dir}/og/cover.png" "PNGDATA"
  create_file "${dist_dir}/sitemap-0.xml" "<urlset></urlset>"
  create_file "${dist_dir}/robots.txt" "User-agent: *"
  create_file "${dist_dir}/index.html" "<html>home</html>"
  create_file "${dist_dir}/blog/index.html" "<html>blog</html>"
  create_file "${dist_dir}/blog/post with spaces.html" "<html>spaces</html>"

  export MOCK_S3_INVENTORY="$inv_file"
  export MOCK_AWS_LOG="$log_file"

  local rc=0
  local output
  output="$("$DEPLOY_SCRIPT" --bucket test-bucket --distribution-id ETEST123 "$dist_dir" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "exit code" || return 1
  assert_contains "$output" "8 uploaded, 0 deleted" "sync summary" || return 1

  assert_eq "8" "$(count_log_type "$log_file" "CP")" "CP call count" || return 1
  assert_eq "0" "$(count_log_type "$log_file" "RM")" "RM call count" || return 1
  assert_eq "1" "$(count_log_type "$log_file" "CF")" "CF call count" || return 1

  # 4-tier Cache-Control & Content-Type checks
  assert_eq "public, max-age=31536000, immutable" \
    "$(get_cp_field "$log_file" "s3://test-bucket/_astro/app.js" 4)" "_astro/app.js Cache-Control" || return 1
  assert_eq "application/javascript; charset=utf-8" \
    "$(get_cp_field "$log_file" "s3://test-bucket/_astro/app.js" 5)" "_astro/app.js Content-Type" || return 1

  assert_eq "image/webp" \
    "$(get_cp_field "$log_file" "s3://test-bucket/assets/logo.webp" 5)" "assets/logo.webp Content-Type" || return 1

  assert_eq "public, max-age=86400, s-maxage=31536000, stale-while-revalidate=86400" \
    "$(get_cp_field "$log_file" "s3://test-bucket/og/cover.png" 4)" "og/cover.png Cache-Control" || return 1
  assert_eq "image/png" \
    "$(get_cp_field "$log_file" "s3://test-bucket/og/cover.png" 5)" "og/cover.png Content-Type" || return 1

  assert_eq "public, max-age=3600, s-maxage=86400" \
    "$(get_cp_field "$log_file" "s3://test-bucket/sitemap-0.xml" 4)" "sitemap-0.xml Cache-Control" || return 1

  assert_eq "public, max-age=3600, s-maxage=86400" \
    "$(get_cp_field "$log_file" "s3://test-bucket/robots.txt" 4)" "robots.txt Cache-Control" || return 1
  assert_eq "text/plain; charset=utf-8" \
    "$(get_cp_field "$log_file" "s3://test-bucket/robots.txt" 5)" "robots.txt Content-Type" || return 1

  assert_eq "public, max-age=0, s-maxage=31536000, must-revalidate" \
    "$(get_cp_field "$log_file" "s3://test-bucket/index.html" 4)" "index.html Cache-Control" || return 1
  assert_eq "text/html; charset=utf-8" \
    "$(get_cp_field "$log_file" "s3://test-bucket/index.html" 5)" "index.html Content-Type" || return 1

  assert_eq "text/html; charset=utf-8" \
    "$(get_cp_field "$log_file" "s3://test-bucket/blog/post with spaces.html" 5)" "spaced html Content-Type" || return 1

  # CloudFront invalidations: immutable prefixes excluded, mutable routes & percent-encoded spaces included
  assert_eq "ETEST123" "$(cf_dist_id "$log_file")" "CF distribution id" || return 1
  assert_cf_not_has_path "$log_file" "/_astro/app.js" || return 1
  assert_cf_not_has_path "$log_file" "/assets/logo.webp" || return 1
  assert_cf_has_path "$log_file" "/" || return 1
  assert_cf_has_path "$log_file" "/index.html" || return 1
  assert_cf_has_path "$log_file" "/blog/" || return 1
  assert_cf_has_path "$log_file" "/blog/index.html" || return 1
  assert_cf_has_path "$log_file" "/blog/post%20with%20spaces.html" || return 1
}

# 2. Unchanged files (matching MD5 === remote ETag)
test_unchanged_files_skipped() {
  reset_deploy_env
  local work_dir="${TMPDIR_ROOT}/t2"
  local dist_dir="${work_dir}/dist"
  local log_file="${work_dir}/aws.log"
  local inv_file="${work_dir}/inventory.tsv"
  mkdir -p "$dist_dir"
  : > "$inv_file"

  create_file "${dist_dir}/_astro/app.js" "console.log('same');"
  create_file "${dist_dir}/og/cover.png" "PNGSAME"
  create_file "${dist_dir}/index.html" "<html>same</html>"
  create_file "${dist_dir}/blog/index.html" "<html>same-blog</html>"

  add_inventory_entry "$inv_file" "_astro/app.js" "${dist_dir}/_astro/app.js"
  add_inventory_entry "$inv_file" "og/cover.png" "${dist_dir}/og/cover.png"
  add_inventory_entry "$inv_file" "index.html" "${dist_dir}/index.html"
  add_inventory_entry "$inv_file" "blog/index.html" "${dist_dir}/blog/index.html"

  export MOCK_S3_INVENTORY="$inv_file"
  export MOCK_AWS_LOG="$log_file"

  local rc=0
  local output
  output="$("$DEPLOY_SCRIPT" --bucket test-bucket --distribution-id ETEST123 "$dist_dir" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "exit code" || return 1
  assert_contains "$output" "0 uploaded, 0 deleted" "sync summary" || return 1
  assert_eq "0" "$(count_log_type "$log_file" "CP")" "CP call count" || return 1
  assert_eq "0" "$(count_log_type "$log_file" "RM")" "RM call count" || return 1
  assert_eq "0" "$(count_log_type "$log_file" "CF")" "CF call count" || return 1
}

# 3. Delta update + obsolete deletion
test_delta_update_and_delete() {
  reset_deploy_env
  local work_dir="${TMPDIR_ROOT}/t3"
  local dist_dir="${work_dir}/dist"
  local log_file="${work_dir}/aws.log"
  local inv_file="${work_dir}/inventory.tsv"
  mkdir -p "$dist_dir"
  : > "$inv_file"

  create_file "${dist_dir}/_astro/app.js" "console.log('v1');"
  create_file "${dist_dir}/og/cover.png" "PNGV1"
  create_file "${dist_dir}/index.html" "<html>v2-modified</html>"
  create_file "${dist_dir}/blog/index.html" "<html>blog-v1</html>"

  add_inventory_entry "$inv_file" "_astro/app.js" "${dist_dir}/_astro/app.js"
  add_inventory_entry "$inv_file" "og/cover.png" "${dist_dir}/og/cover.png"
  add_inventory_entry "$inv_file" "index.html" "${dist_dir}/index.html" "00000000000000000000000000000000"
  add_inventory_entry "$inv_file" "blog/index.html" "${dist_dir}/blog/index.html"
  printf 'old-page/index.html\t11111111111111111111111111111111\t42\n' >> "$inv_file"

  export MOCK_S3_INVENTORY="$inv_file"
  export MOCK_AWS_LOG="$log_file"

  local rc=0
  local output
  output="$("$DEPLOY_SCRIPT" --bucket test-bucket --distribution-id ETEST123 "$dist_dir" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "exit code" || return 1
  assert_contains "$output" "1 uploaded, 1 deleted" "sync summary" || return 1
  assert_eq "1" "$(count_log_type "$log_file" "CP")" "CP call count" || return 1
  assert_eq "1" "$(count_log_type "$log_file" "RM")" "RM call count" || return 1
  assert_eq "1" "$(count_log_type "$log_file" "CF")" "CF call count" || return 1

  assert_eq "public, max-age=0, s-maxage=31536000, must-revalidate" \
    "$(get_cp_field "$log_file" "s3://test-bucket/index.html" 4)" "uploaded index.html Cache-Control" || return 1
  if ! rm_has_uri "$log_file" "s3://test-bucket/old-page/index.html"; then
    FAIL_REASON="expected deletion of s3://test-bucket/old-page/index.html"
    return 1
  fi

  assert_cf_has_path "$log_file" "/" || return 1
  assert_cf_has_path "$log_file" "/index.html" || return 1
  assert_cf_has_path "$log_file" "/old-page/index.html" || return 1
  assert_cf_not_has_path "$log_file" "/blog/index.html" || return 1
}

# 4. Multipart ETag (<md5>-2) on immutable _astro/ asset
test_multipart_etag_immutable() {
  reset_deploy_env
  local work_dir="${TMPDIR_ROOT}/t4"
  local dist_dir="${work_dir}/dist"
  local log_file_1="${work_dir}/aws1.log"
  local log_file_2="${work_dir}/aws2.log"
  local inv_file="${work_dir}/inventory.tsv"
  mkdir -p "$dist_dir"
  : > "$inv_file"

  create_file "${dist_dir}/_astro/bundle.js" "console.log('large-bundle');"
  create_file "${dist_dir}/index.html" "<html>ok</html>"

  local bundle_md5
  bundle_md5="$(file_md5 "${dist_dir}/_astro/bundle.js")"
  add_inventory_entry "$inv_file" "_astro/bundle.js" "${dist_dir}/_astro/bundle.js" "${bundle_md5}-2"
  add_inventory_entry "$inv_file" "index.html" "${dist_dir}/index.html"

  export MOCK_S3_INVENTORY="$inv_file"
  export MOCK_AWS_LOG="$log_file_1"

  local rc=0
  local output
  output="$("$DEPLOY_SCRIPT" --bucket test-bucket --distribution-id ETEST123 "$dist_dir" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "first run exit code" || return 1
  assert_contains "$output" "0 uploaded, 0 deleted" "first run summary" || return 1
  assert_eq "0" "$(count_log_type "$log_file_1" "CP")" "first run CP count" || return 1
  assert_eq "0" "$(count_log_type "$log_file_1" "CF")" "first run CF count" || return 1

  export MOCK_AWS_LOG="$log_file_2"
  rc=0
  output="$("$DEPLOY_SCRIPT" --bucket test-bucket --distribution-id ETEST123 --force-immutable "$dist_dir" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "second run exit code" || return 1
  assert_contains "$output" "1 uploaded, 0 deleted" "second run summary" || return 1
  assert_eq "1" "$(count_log_type "$log_file_2" "CP")" "second run CP count" || return 1
  assert_eq "public, max-age=31536000, immutable" \
    "$(get_cp_field "$log_file_2" "s3://test-bucket/_astro/bundle.js" 4)" "forced immutable Cache-Control" || return 1
  assert_eq "1" "$(count_log_type "$log_file_2" "CF")" "second run CF count" || return 1
  assert_eq "1" "$(cf_path_count "$log_file_2")" "second run CF path count" || return 1
  assert_cf_has_path "$log_file_2" "/*" || return 1
}

# 5. --dry-run
test_dry_run() {
  reset_deploy_env
  local work_dir="${TMPDIR_ROOT}/t5"
  local dist_dir="${work_dir}/dist"
  local log_file="${work_dir}/aws.log"
  local inv_file="${work_dir}/inventory.tsv"
  mkdir -p "$dist_dir"
  : > "$inv_file"

  create_file "${dist_dir}/index.html" "<html>new</html>"
  printf 'stale.html\t11111111111111111111111111111111\t10\n' >> "$inv_file"

  export MOCK_S3_INVENTORY="$inv_file"
  export MOCK_AWS_LOG="$log_file"

  local rc=0
  local output
  output="$("$DEPLOY_SCRIPT" --bucket test-bucket --distribution-id ETEST123 --dry-run "$dist_dir" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "exit code" || return 1
  assert_contains "$output" "[dry-run]" "dry-run output marker" || return 1
  assert_eq "0" "$(count_log_type "$log_file" "CP")" "dry-run CP count" || return 1
  assert_eq "0" "$(count_log_type "$log_file" "RM")" "dry-run RM count" || return 1
  assert_eq "0" "$(count_log_type "$log_file" "CF")" "dry-run CF count" || return 1
}

# 6. --no-delete
test_no_delete() {
  reset_deploy_env
  local work_dir="${TMPDIR_ROOT}/t6"
  local dist_dir="${work_dir}/dist"
  local log_file="${work_dir}/aws.log"
  local inv_file="${work_dir}/inventory.tsv"
  mkdir -p "$dist_dir"
  : > "$inv_file"

  create_file "${dist_dir}/index.html" "<html>keep</html>"
  add_inventory_entry "$inv_file" "index.html" "${dist_dir}/index.html"
  printf 'obsolete.html\t11111111111111111111111111111111\t10\n' >> "$inv_file"

  export MOCK_S3_INVENTORY="$inv_file"
  export MOCK_AWS_LOG="$log_file"

  local rc=0
  local output
  output="$("$DEPLOY_SCRIPT" --bucket test-bucket --distribution-id ETEST123 --no-delete "$dist_dir" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "exit code" || return 1
  assert_contains "$output" "0 uploaded, 0 deleted" "no-delete summary" || return 1
  assert_eq "0" "$(count_log_type "$log_file" "RM")" "no-delete RM count" || return 1
}

# 7. --max-invalidation-paths 3
test_max_invalidation_paths() {
  reset_deploy_env
  local work_dir="${TMPDIR_ROOT}/t7"
  local dist_dir="${work_dir}/dist"
  local log_file="${work_dir}/aws.log"
  local inv_file="${work_dir}/inventory.tsv"
  mkdir -p "$dist_dir"
  : > "$inv_file"

  create_file "${dist_dir}/a.html" "<html>a</html>"
  create_file "${dist_dir}/b.html" "<html>b</html>"
  create_file "${dist_dir}/c.html" "<html>c</html>"
  create_file "${dist_dir}/d.html" "<html>d</html>"

  export MOCK_S3_INVENTORY="$inv_file"
  export MOCK_AWS_LOG="$log_file"

  local rc=0
  local output
  output="$("$DEPLOY_SCRIPT" --bucket test-bucket --distribution-id ETEST123 --max-invalidation-paths 3 "$dist_dir" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "exit code" || return 1
  assert_contains "$output" "4 uploaded, 0 deleted" "sync summary" || return 1
  assert_eq "4" "$(count_log_type "$log_file" "CP")" "CP count" || return 1
  assert_eq "1" "$(count_log_type "$log_file" "CF")" "CF count" || return 1
  assert_eq "1" "$(cf_path_count "$log_file")" "CF path count" || return 1
  assert_cf_has_path "$log_file" "/*" || return 1
}

# 8. Custom --immutable-prefixes _next/static/,custom/ + --skip-invalidation
test_custom_immutable_prefixes_and_skip_invalidation() {
  reset_deploy_env
  local work_dir="${TMPDIR_ROOT}/t8"
  local dist_dir="${work_dir}/dist"
  local log_file="${work_dir}/aws.log"
  local inv_file="${work_dir}/inventory.tsv"
  mkdir -p "$dist_dir"
  : > "$inv_file"

  create_file "${dist_dir}/_next/static/main.js" "console.log('next');"
  create_file "${dist_dir}/custom/chunk.js" "console.log('custom');"
  create_file "${dist_dir}/index.html" "<html>home</html>"

  export MOCK_S3_INVENTORY="$inv_file"
  export MOCK_AWS_LOG="$log_file"

  local rc=0
  local output
  output="$("$DEPLOY_SCRIPT" --bucket test-bucket --immutable-prefixes "_next/static/,custom/" --skip-invalidation "$dist_dir" 2>&1)" || rc=$?
  assert_eq "0" "$rc" "exit code" || return 1
  assert_contains "$output" "3 uploaded, 0 deleted" "sync summary" || return 1
  assert_eq "3" "$(count_log_type "$log_file" "CP")" "CP count" || return 1
  assert_eq "0" "$(count_log_type "$log_file" "CF")" "CF count with --skip-invalidation" || return 1

  assert_eq "public, max-age=31536000, immutable" \
    "$(get_cp_field "$log_file" "s3://test-bucket/_next/static/main.js" 4)" "_next/static/main.js Cache-Control" || return 1
  assert_eq "public, max-age=31536000, immutable" \
    "$(get_cp_field "$log_file" "s3://test-bucket/custom/chunk.js" 4)" "custom/chunk.js Cache-Control" || return 1
  assert_eq "public, max-age=0, s-maxage=31536000, must-revalidate" \
    "$(get_cp_field "$log_file" "s3://test-bucket/index.html" 4)" "index.html Cache-Control" || return 1
}

# 9. Error handling & metadata flags
test_error_handling_and_metadata_flags() {
  reset_deploy_env
  local work_dir="${TMPDIR_ROOT}/t9"
  local dist_dir="${work_dir}/dist"
  mkdir -p "$dist_dir"
  create_file "${dist_dir}/index.html" "<html>ok</html>"

  local rc=0
  local output=""

  # Missing --bucket / S3_BUCKET
  rc=0
  output="$("$DEPLOY_SCRIPT" --distribution-id ETEST123 "$dist_dir" 2>&1)" || rc=$?
  if [ "$rc" -eq 0 ]; then
    FAIL_REASON="expected non-zero exit when S3_BUCKET / --bucket is missing"
    return 1
  fi

  # Missing CLOUDFRONT_DISTRIBUTION_ID without --skip-invalidation
  rc=0
  output="$("$DEPLOY_SCRIPT" --bucket test-bucket "$dist_dir" 2>&1)" || rc=$?
  if [ "$rc" -eq 0 ]; then
    FAIL_REASON="expected non-zero exit when CLOUDFRONT_DISTRIBUTION_ID is missing without --skip-invalidation"
    return 1
  fi

  # Nonexistent DIST_DIR
  rc=0
  output="$("$DEPLOY_SCRIPT" --bucket test-bucket --distribution-id ETEST123 "${work_dir}/missing-dist" 2>&1)" || rc=$?
  if [ "$rc" -eq 0 ]; then
    FAIL_REASON="expected non-zero exit for nonexistent DIST_DIR"
    return 1
  fi

  # --help
  rc=0
  output="$("$DEPLOY_SCRIPT" --help 2>&1)" || rc=$?
  assert_eq "0" "$rc" "--help exit code" || return 1
  assert_contains "$output" "--bucket" "--help output" || return 1

  # --version
  rc=0
  output="$("$DEPLOY_SCRIPT" --version 2>&1)" || rc=$?
  assert_eq "0" "$rc" "--version exit code" || return 1
  local expected_version
  expected_version="$(sed -n 's/^VERSION="\([^"]*\)"/\1/p' "$DEPLOY_SCRIPT" | head -n 1)"
  if [ -z "$expected_version" ]; then
    FAIL_REASON="failed to parse VERSION from ${DEPLOY_SCRIPT}"
    return 1
  fi
  assert_contains "$output" "s3-deploy.sh ${expected_version}" "--version output" || return 1
}

run_test() {
  local name="$1"
  local fn="$2"
  TOTAL_COUNT=$((TOTAL_COUNT + 1))
  FAIL_REASON=""
  if "$fn"; then
    PASSED_COUNT=$((PASSED_COUNT + 1))
    printf '%s[PASS]%s %s\n' "$COLOR_GREEN" "$COLOR_RESET" "$name"
  else
    FAILED_COUNT=$((FAILED_COUNT + 1))
    if [ -n "$FAIL_REASON" ]; then
      printf '%s[FAIL]%s %s — %s\n' "$COLOR_RED" "$COLOR_RESET" "$name" "$FAIL_REASON"
    else
      printf '%s[FAIL]%s %s\n' "$COLOR_RED" "$COLOR_RESET" "$name"
    fi
  fi
}

run_test "1. Empty bucket initial deploy (4-tier Cache-Control, MIME, CF paths)" test_empty_bucket_initial_deploy
run_test "2. Unchanged files skipped (MD5 === remote ETag)" test_unchanged_files_skipped
run_test "3. Delta update + obsolete deletion" test_delta_update_and_delete
run_test "4. Multipart ETag (<md5>-2) on immutable asset & --force-immutable" test_multipart_etag_immutable
run_test "5. --dry-run prints plan and executes zero AWS mutations" test_dry_run
run_test "6. --no-delete preserves obsolete remote objects" test_no_delete
run_test "7. --max-invalidation-paths threshold triggers /* invalidation" test_max_invalidation_paths
run_test "8. Custom --immutable-prefixes and --skip-invalidation" test_custom_immutable_prefixes_and_skip_invalidation
run_test "9. Error handling and --help / --version metadata flags" test_error_handling_and_metadata_flags

printf '\nSummary: %d/%d tests passed\n' "$PASSED_COUNT" "$TOTAL_COUNT"
if [ "$FAILED_COUNT" -ne 0 ]; then
  exit 1
fi
exit 0
