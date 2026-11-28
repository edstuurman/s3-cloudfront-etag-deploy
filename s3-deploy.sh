#!/usr/bin/env bash
set -euo pipefail

# Incremental MD5/ETag-verified AWS S3 deployment and targeted CloudFront invalidation.
# Compatible with macOS Bash 3.2+ and Linux Bash 4/5+ using only standard POSIX/BSD/GNU CLI tools.

VERSION="1.1.0"

usage() {
  printf '%s\n' \
    "Usage: s3-deploy.sh [OPTIONS] [DIST_DIR]" \
    "" \
    "Incremental MD5/ETag-verified AWS S3 deployment and targeted CloudFront invalidation." \
    "" \
    "Arguments:" \
    "  DIST_DIR                          Build directory to deploy (default: ./dist, or env DIST_DIR)" \
    "" \
    "Options:" \
    "  --bucket <name>                   Target S3 bucket name (env: S3_BUCKET, required)" \
    "  --distribution-id <id>            CloudFront distribution ID (env: CLOUDFRONT_DISTRIBUTION_ID)" \
    "  --immutable-prefixes <csv>        Comma-separated immutable key prefixes" \
    "                                    (default: _astro/,_next/static/,assets/,yt-thumbs/)" \
    "  --max-invalidation-paths <N>      Collapse to /* above N changed paths (default: 25)" \
    "  --concurrency <N>                 Parallel upload/delete jobs (default: 16)" \
    "  --dry-run                         Compute diff and print planned actions without modifying AWS" \
    "  --no-delete                       Skip deleting obsolete remote S3 objects" \
    "  --skip-invalidation               Skip CloudFront invalidation (env: SKIP_INVALIDATION=1)" \
    "  --force-mutable                   Re-upload all mutable files regardless of ETag" \
    "  --force-immutable                 Re-upload all immutable files and invalidate /*" \
    "  --version                         Print version and exit" \
    "  -h, --help                        Show this help message and exit" \
    "" \
    "Environment Variables:" \
    "  S3_BUCKET                         Target S3 bucket name" \
    "  CLOUDFRONT_DISTRIBUTION_ID        CloudFront distribution ID (required unless skipping invalidation)" \
    "  DIST_DIR                          Build directory (default: ./dist)" \
    "  IMMUTABLE_PREFIXES                Comma-separated immutable prefixes" \
    "  MAX_INVALIDATION_PATHS            Max paths before /* wildcard invalidation (default: 25)" \
    "  SYNC_PARALLEL_JOBS                Parallel xargs workers (default: 16)" \
    "  DRY_RUN=1                         Enable dry-run mode" \
    "  NO_DELETE=1                       Skip deleting obsolete remote objects" \
    "  SKIP_INVALIDATION=1               Skip CloudFront invalidation" \
    "  FORCE_MUTABLE_RESYNC=1            Force re-upload of mutable objects" \
    "  FORCE_IMMUTABLE_RESYNC=1          Force re-upload of immutable objects" \
    "" \
    "Example:" \
    "  S3_BUCKET=my-static-site-bucket CLOUDFRONT_DISTRIBUTION_ID=E1234567890ABC ./s3-deploy.sh ./dist"
}

validate_positive_int() {
  local name val
  name="$1"
  val="$2"
  case "$val" in
    ''|*[!0-9]*)
      echo "Error: ${name} must be a positive integer (got '${val}')." >&2
      exit 1
      ;;
  esac
  if [ "$val" -le 0 ]; then
    echo "Error: ${name} must be a positive integer (got '${val}')." >&2
    exit 1
  fi
}

BUCKET="${S3_BUCKET:-}"
DIST_ID="${CLOUDFRONT_DISTRIBUTION_ID:-}"
DIST_DIR="${DIST_DIR:-./dist}"
IMMUTABLE_PREFIXES="${IMMUTABLE_PREFIXES:-_astro/,_next/static/,assets/,yt-thumbs/}"
MAX_INVALIDATION_PATHS="${MAX_INVALIDATION_PATHS:-25}"
PARALLEL_JOBS="${SYNC_PARALLEL_JOBS:-16}"
DRY_RUN="${DRY_RUN:-0}"
NO_DELETE="${NO_DELETE:-0}"
SKIP_INVALIDATION="${SKIP_INVALIDATION:-0}"
FORCE_MUTABLE="${FORCE_MUTABLE_RESYNC:-0}"
FORCE_IMMUTABLE="${FORCE_IMMUTABLE_RESYNC:-0}"
POSITIONAL_COUNT=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    --bucket=*)
      BUCKET="${1#*=}"
      shift
      ;;
    --bucket)
      if [ "$#" -lt 2 ]; then
        echo "Error: --bucket requires a value." >&2
        exit 1
      fi
      BUCKET="$2"
      shift 2
      ;;
    --distribution-id=*)
      DIST_ID="${1#*=}"
      shift
      ;;
    --distribution-id)
      if [ "$#" -lt 2 ]; then
        echo "Error: --distribution-id requires a value." >&2
        exit 1
      fi
      DIST_ID="$2"
      shift 2
      ;;
    --immutable-prefixes=*)
      IMMUTABLE_PREFIXES="${1#*=}"
      shift
      ;;
    --immutable-prefixes)
      if [ "$#" -lt 2 ]; then
        echo "Error: --immutable-prefixes requires a value." >&2
        exit 1
      fi
      IMMUTABLE_PREFIXES="$2"
      shift 2
      ;;
    --max-invalidation-paths=*)
      MAX_INVALIDATION_PATHS="${1#*=}"
      shift
      ;;
    --max-invalidation-paths)
      if [ "$#" -lt 2 ]; then
        echo "Error: --max-invalidation-paths requires a value." >&2
        exit 1
      fi
      MAX_INVALIDATION_PATHS="$2"
      shift 2
      ;;
    --concurrency=*)
      PARALLEL_JOBS="${1#*=}"
      shift
      ;;
    --concurrency)
      if [ "$#" -lt 2 ]; then
        echo "Error: --concurrency requires a value." >&2
        exit 1
      fi
      PARALLEL_JOBS="$2"
      shift 2
      ;;
    --dry-run)
      DRY_RUN="1"
      shift
      ;;
    --no-delete)
      NO_DELETE="1"
      shift
      ;;
    --skip-invalidation)
      SKIP_INVALIDATION="1"
      shift
      ;;
    --force-mutable)
      FORCE_MUTABLE="1"
      shift
      ;;
    --force-immutable)
      FORCE_IMMUTABLE="1"
      shift
      ;;
    --version)
      echo "s3-deploy.sh ${VERSION}"
      exit 0
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --)
      shift
      while [ "$#" -gt 0 ]; do
        if [ "$POSITIONAL_COUNT" -eq 0 ]; then
          DIST_DIR="$1"
          POSITIONAL_COUNT=1
        else
          echo "Error: unexpected positional argument '$1'." >&2
          exit 1
        fi
        shift
      done
      break
      ;;
    -*)
      echo "Error: unknown option '$1'. Run with --help for usage." >&2
      exit 1
      ;;
    *)
      if [ "$POSITIONAL_COUNT" -eq 0 ]; then
        DIST_DIR="$1"
        POSITIONAL_COUNT=1
      else
        echo "Error: unexpected positional argument '$1'." >&2
        exit 1
      fi
      shift
      ;;
  esac
done

if [ -z "$BUCKET" ]; then
  echo "Error: S3 bucket is required. Set S3_BUCKET or pass --bucket <name>." >&2
  exit 1
fi

if [ "$SKIP_INVALIDATION" != "1" ] && [ -z "$DIST_ID" ]; then
  echo "Error: CloudFront distribution ID is required unless --skip-invalidation or SKIP_INVALIDATION=1 is set." >&2
  exit 1
fi

validate_positive_int "max-invalidation-paths" "$MAX_INVALIDATION_PATHS"
validate_positive_int "concurrency" "$PARALLEL_JOBS"

if [ ! -d "$DIST_DIR" ]; then
  echo "Error: build output directory '$DIST_DIR' does not exist." >&2
  exit 1
fi

REMOTE_TSV=""
LOCAL_TSV=""
PLAN_FILE=""
IMMUTABLE_FILE=""
MUTABLE_FILE=""
DELETE_FILE=""

cleanup() {
  rm -f "${REMOTE_TSV:-}" "${LOCAL_TSV:-}" "${PLAN_FILE:-}" "${IMMUTABLE_FILE:-}" "${MUTABLE_FILE:-}" "${DELETE_FILE:-}"
}
trap cleanup EXIT

cd "$DIST_DIR"

REMOTE_TSV="$(mktemp)"
LOCAL_TSV="$(mktemp)"
PLAN_FILE="$(mktemp)"
IMMUTABLE_FILE="$(mktemp)"
MUTABLE_FILE="$(mktemp)"
DELETE_FILE="$(mktemp)"

echo "==> Fetching remote object inventory from s3://${BUCKET} ..."
aws s3api list-objects-v2 \
  --bucket "$BUCKET" \
  --query 'Contents[].[Key, ETag, Size]' \
  --output text | tr -d '"' > "$REMOTE_TSV"
echo "==> Remote inventory complete."

tab="$(printf '\t')"

if command -v md5sum >/dev/null 2>&1; then
  find . -type f -exec md5sum {} + | sed -E 's|^([0-9a-fA-F]+)[[:space:]]+\./|\1'"${tab}"'|' > "$LOCAL_TSV"
else
  find . -type f -exec md5 -r {} + | sed -E 's|^([0-9a-fA-F]+)[[:space:]]+\./|\1'"${tab}"'|' > "$LOCAL_TSV"
fi

awk -F'\t' \
  -v immutable_prefixes="$IMMUTABLE_PREFIXES" \
  -v force_mutable="$FORCE_MUTABLE" \
  -v force_immutable="$FORCE_IMMUTABLE" \
  -v no_delete="$NO_DELETE" '
  BEGIN {
    n = split(immutable_prefixes, raw_prefixes, ",")
    prefix_count = 0
    for (i = 1; i <= n; i++) {
      if (raw_prefixes[i] != "") {
        prefix_count++
        prefixes[prefix_count] = raw_prefixes[i]
      }
    }
  }
  function is_immutable(key,    i) {
    for (i = 1; i <= prefix_count; i++) {
      if (index(key, prefixes[i]) == 1) {
        return 1
      }
    }
    return 0
  }
  NR == FNR {
    if (NF >= 2 && $1 != "" && $1 != "None") {
      remote_etag[$1] = $2
    }
    next
  }
  {
    if (NF < 2 || $2 == "") {
      next
    }
    md5 = $1
    key = $2
    local_seen[key] = 1
    imm = is_immutable(key)
    action = imm ? "UPLOAD_IMMUTABLE" : "UPLOAD_MUTABLE"

    if (!(key in remote_etag)) {
      print action "\t" key
    } else if (!imm && force_mutable == "1") {
      print action "\t" key
    } else if (imm && force_immutable == "1") {
      print action "\t" key
    } else if (remote_etag[key] != md5) {
      # Skip multipart ETag false-positives on immutable content-hashed assets
      if (imm && index(remote_etag[key], "-") > 0) {
        next
      }
      print action "\t" key
    }
  }
  END {
    if (no_delete != "1") {
      for (k in remote_etag) {
        if (!(k in local_seen)) {
          print "DELETE\t" k
        }
      }
    }
  }
' "$REMOTE_TSV" "$LOCAL_TSV" | LC_ALL=C sort > "$PLAN_FILE"

UPLOAD_COUNT=0
IMMUTABLE_COUNT=0
MUTABLE_COUNT=0
DELETE_COUNT=0
CHANGED_PATHS=()

add_changed_path() {
  local raw_path encoded_path existing
  raw_path="$1"
  encoded_path="${raw_path// /%20}"
  for existing in ${CHANGED_PATHS[@]+"${CHANGED_PATHS[@]}"}; do
    if [ "$existing" = "$encoded_path" ]; then
      return 0
    fi
  done
  CHANGED_PATHS+=("$encoded_path")
}

record_invalidation_paths() {
  local key
  key="$1"
  case "$key" in
    index.html)
      add_changed_path "/"
      add_changed_path "/index.html"
      ;;
    */index.html)
      add_changed_path "/${key%index.html}"
      add_changed_path "/${key}"
      ;;
    *)
      add_changed_path "/${key}"
      ;;
  esac
}

while IFS="$tab" read -r action key; do
  [ -z "${action:-}" ] && continue
  case "$action" in
    UPLOAD_IMMUTABLE)
      UPLOAD_COUNT=$((UPLOAD_COUNT + 1))
      IMMUTABLE_COUNT=$((IMMUTABLE_COUNT + 1))
      printf '%s\0' "$key" >> "$IMMUTABLE_FILE"
      ;;
    UPLOAD_MUTABLE)
      UPLOAD_COUNT=$((UPLOAD_COUNT + 1))
      MUTABLE_COUNT=$((MUTABLE_COUNT + 1))
      printf '%s\0' "$key" >> "$MUTABLE_FILE"
      record_invalidation_paths "$key"
      ;;
    DELETE)
      DELETE_COUNT=$((DELETE_COUNT + 1))
      printf '%s\0' "$key" >> "$DELETE_FILE"
      record_invalidation_paths "$key"
      ;;
  esac
done < "$PLAN_FILE"

echo "==> Plan: ${UPLOAD_COUNT} upload(s) (${IMMUTABLE_COUNT} immutable, ${MUTABLE_COUNT} mutable), ${DELETE_COUNT} delete(s)."

if [ "$DRY_RUN" = "1" ]; then
  if [ -s "$IMMUTABLE_FILE" ]; then
    while IFS= read -r -d '' key; do
      echo "[dry-run] upload (immutable): ${key}"
    done < "$IMMUTABLE_FILE"
  fi
  if [ -s "$MUTABLE_FILE" ]; then
    while IFS= read -r -d '' key; do
      echo "[dry-run] upload (mutable): ${key}"
    done < "$MUTABLE_FILE"
  fi
  if [ -s "$DELETE_FILE" ]; then
    while IFS= read -r -d '' key; do
      echo "[dry-run] delete: ${key}"
    done < "$DELETE_FILE"
  fi
else
  IFS= read -r -d '' UPLOAD_WORKER <<'EOF' || true
set -euo pipefail
mode="$1"
bucket="$2"
key="$3"
key_lower="$(printf '%s' "$key" | tr '[:upper:]' '[:lower:]')"

if [ "$mode" = "immutable" ]; then
  cache_ctrl="public, max-age=31536000, immutable"
else
  case "$key_lower" in
    og/*|*.png|*.svg|*.ico|*.webp|*.avif|*.jpg|*.jpeg|*.gif)
      cache_ctrl="public, max-age=86400, s-maxage=31536000, stale-while-revalidate=86400"
      ;;
    *.xml|*.txt|*.json|*.xsl|*.webmanifest)
      cache_ctrl="public, max-age=3600, s-maxage=86400"
      ;;
    *)
      cache_ctrl="public, max-age=0, s-maxage=31536000, must-revalidate"
      ;;
  esac
fi

content_type_args=()
case "$key_lower" in
  *.webp)        content_type_args=(--content-type "image/webp") ;;
  *.avif)        content_type_args=(--content-type "image/avif") ;;
  *.png)         content_type_args=(--content-type "image/png") ;;
  *.jpg|*.jpeg)  content_type_args=(--content-type "image/jpeg") ;;
  *.gif)         content_type_args=(--content-type "image/gif") ;;
  *.svg)         content_type_args=(--content-type "image/svg+xml") ;;
  *.ico)         content_type_args=(--content-type "image/x-icon") ;;
  *.woff2)       content_type_args=(--content-type "font/woff2") ;;
  *.woff)        content_type_args=(--content-type "font/woff") ;;
  *.js|*.mjs)    content_type_args=(--content-type "application/javascript; charset=utf-8") ;;
  *.css)         content_type_args=(--content-type "text/css; charset=utf-8") ;;
  *.xml)         content_type_args=(--content-type "application/xml; charset=utf-8") ;;
  *.json)        content_type_args=(--content-type "application/json; charset=utf-8") ;;
  *.xsl)         content_type_args=(--content-type "text/xsl") ;;
  *.webmanifest) content_type_args=(--content-type "application/manifest+json") ;;
  *.txt)         content_type_args=(--content-type "text/plain; charset=utf-8") ;;
  *.html)        content_type_args=(--content-type "text/html; charset=utf-8") ;;
esac

aws s3 cp "$key" "s3://${bucket}/${key}" \
  --cache-control "$cache_ctrl" \
  ${content_type_args[@]+"${content_type_args[@]}"} \
  --only-show-errors
echo "  [uploaded] ${key}"
EOF

  if [ -s "$IMMUTABLE_FILE" ]; then
    echo "==> Uploading immutable assets in parallel (concurrency: ${PARALLEL_JOBS})..."
    xargs -0 -n 1 -P "$PARALLEL_JOBS" -I {} bash -c "$UPLOAD_WORKER" _ "immutable" "$BUCKET" {} < "$IMMUTABLE_FILE"
  fi

  if [ -s "$MUTABLE_FILE" ]; then
    echo "==> Uploading mutable routes in parallel (concurrency: ${PARALLEL_JOBS})..."
    xargs -0 -n 1 -P "$PARALLEL_JOBS" -I {} bash -c "$UPLOAD_WORKER" _ "mutable" "$BUCKET" {} < "$MUTABLE_FILE"
  fi

  if [ -s "$DELETE_FILE" ]; then
    IFS= read -r -d '' DELETE_WORKER <<'EOF' || true
set -euo pipefail
key="$1"
bucket="$2"
aws s3 rm "s3://${bucket}/${key}" --only-show-errors
echo "  [deleted]  ${key}"
EOF
    echo "==> Deleting obsolete objects in parallel (concurrency: ${PARALLEL_JOBS})..."
    xargs -0 -n 1 -P "$PARALLEL_JOBS" -I {} bash -c "$DELETE_WORKER" _ {} "$BUCKET" < "$DELETE_FILE"
  fi
fi

if [ "$DRY_RUN" = "1" ]; then
  echo "==> [dry-run] Summary: ${UPLOAD_COUNT} would upload, ${DELETE_COUNT} would delete."
else
  echo "==> Sync summary: ${UPLOAD_COUNT} uploaded, ${DELETE_COUNT} deleted."
fi

if [ "$SKIP_INVALIDATION" = "1" ]; then
  echo "==> Skipping CloudFront invalidation (--skip-invalidation)."
  exit 0
fi

if [ "$FORCE_IMMUTABLE" = "1" ] && [ -s "$IMMUTABLE_FILE" ]; then
  CHANGED_PATHS=("/*")
fi

if [ "${#CHANGED_PATHS[@]}" -eq 0 ]; then
  echo "==> No mutable routes changed; skipping CloudFront invalidation."
elif [ "${#CHANGED_PATHS[@]}" -gt "$MAX_INVALIDATION_PATHS" ]; then
  if [ "$DRY_RUN" = "1" ]; then
    echo "[dry-run] would invalidate /* on CloudFront (${DIST_ID}) (${#CHANGED_PATHS[@]} paths > ${MAX_INVALIDATION_PATHS})"
  else
    echo "==> ${#CHANGED_PATHS[@]} paths changed (>${MAX_INVALIDATION_PATHS}); invalidating /* on CloudFront (${DIST_ID})..."
    aws cloudfront create-invalidation --distribution-id "$DIST_ID" --paths "/*"
  fi
else
  if [ "$DRY_RUN" = "1" ]; then
    echo "[dry-run] would invalidate ${#CHANGED_PATHS[@]} path(s) on CloudFront (${DIST_ID}): ${CHANGED_PATHS[*]}"
  else
    echo "==> Invalidating ${#CHANGED_PATHS[@]} changed path(s) on CloudFront (${DIST_ID})..."
    aws cloudfront create-invalidation --distribution-id "$DIST_ID" --paths "${CHANGED_PATHS[@]}"
  fi
fi
