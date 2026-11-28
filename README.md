# s3-cloudfront-etag-deploy

[![Bash >= 3.2](https://img.shields.io/badge/Bash-%3E%3D%203.2-4eaa25?style=for-the-badge&logo=gnubash&logoColor=white&labelColor=111827)](https://www.gnu.org/software/bash/)
[![Dependencies: aws-cli only](https://img.shields.io/badge/Dependencies-aws--cli_only-0284c7?style=for-the-badge&labelColor=111827)](https://aws.amazon.com/cli/)
[![AWS: S3 + CloudFront](https://img.shields.io/badge/AWS-S3_%2B_CloudFront-ff9900?style=for-the-badge&logo=amazonwebservices&logoColor=white&labelColor=111827)](https://aws.amazon.com/cloudfront/)
[![MIT License](https://img.shields.io/badge/License-MIT-10b981?style=for-the-badge&labelColor=111827)](./LICENSE)
[![CI](https://github.com/edstuurman/s3-cloudfront-etag-deploy/actions/workflows/ci.yml/badge.svg)](https://github.com/edstuurman/s3-cloudfront-etag-deploy/actions/workflows/ci.yml)

Zero-dependency Bash script for **MD5/ETag-verified incremental AWS S3 static-site deployments** with **4-tier `Cache-Control` headers**, **explicit `Content-Type` enforcement** (`X-Content-Type-Options: nosniff`-safe), and **targeted CloudFront path invalidations**.

Designed to run inside stripped CI containers (such as `registry.gitlab.com/gitlab-org/cloud-deploy/aws-base:latest`) and macOS/Linux workstations alike—requiring only `aws` CLI and standard POSIX/GNU utilities (`awk`, `find`, `md5sum`/`md5`, `xargs`, `sort`) with no Python, Node.js, or `jq` runtime dependencies.

---

## Why `aws s3 sync` Breaks Static Site Pipelines

Running `aws s3 sync` against a freshly generated static site (`Astro`, `Next.js`, `Hugo`, `Eleventy`, `Vite`) degrades both build speed and edge caching:

1. **Build-Time `mtime` Churn on Ephemeral CI Runners**: Ephemeral containers check out repositories and regenerate `dist/` from scratch on every commit. Every HTML, CSS, SVG, and image file receives a brand-new modification timestamp, tricking `aws s3 sync` into re-uploading hundreds of byte-identical objects on every deploy.
2. **S3 Cross-Region Replication (CRR) & MRAP Amplification**: Redundant `PUT` requests against a primary S3 bucket don't merely waste runner seconds—under S3 Cross-Region Replication or multi-region [S3 MRAP](https://github.com/edstuurman/terraform-aws-mrap-static-site) topologies, every unnecessary overwrite triggers cross-region replication traffic, version churn, and storage overhead across every replica bucket.
3. **Multipart ETag False Positives on Immutable Bundles**: Objects originally uploaded in multiple parts carry an S3 ETag containing a hyphen (`<md5>-<part_count>`). Naive hash comparisons treat these as permanent mismatches and endlessly re-upload already-immutable, content-hashed assets (`_astro/*`, `_next/static/*`, `assets/*`).
4. **Blanket `/*` Cache Wipes**: Issuing `aws cloudfront create-invalidation --paths "/*"` after every commit purges CloudFront edge caches globally—even when only a single HTML route or stylesheet changed—forcing origin fetches for unaffected pages and assets.

`s3-cloudfront-etag-deploy` solves all four by comparing local MD5 digests directly against remote S3 ETags, skipping multipart ETag noise on immutable paths, uploading only true content deltas across parallel workers, and invalidating only the exact public routes that changed.

---

## Architecture & Flow

```text
  ┌───────────────────────────┐       ┌─────────────────────────────────┐
  │       Local Output        │       │         Remote S3 Bucket        │
  │  find . -type f + md5sum  │       │  aws s3api list-objects-v2      │
  │   (macOS md5 fallback)    │       │   [Key, ETag, Size]             │
  └─────────────┬─────────────┘       └────────────────┬────────────────┘
                │                                      │
                └──────────────────┬───────────────────┘
                                   ▼
                ┌──────────────────────────────────────┐
                │          POSIX awk Diff Plan         │
                │  • New object           -> UPLOAD    │
                │  • MD5 != ETag          -> UPLOAD    │
                │  • Multipart immutable  -> SKIP      │
                │  • Missing locally      -> DELETE    │
                └──────────────────┬───────────────────┘
                                   │
         ┌─────────────────────────┼─────────────────────────┐
         ▼                         ▼                         ▼
┌──────────────────┐    ┌────────────────────┐    ┌────────────────────┐
│ Parallel Workers │    │  Parallel Workers  │    │  Parallel Workers  │
│    Immutable     │    │      Mutable       │    │       Delete       │
│  max-age=1 year  │    │ 4-tier Cache-Ctrl  │    │    aws s3 rm       │
│   + Content-Type │    │   + Content-Type   │    │  (unless --no-del) │
└────────┬─────────┘    └─────────┬──────────┘    └─────────┬──────────┘
         │                        │                         │
         └────────────────────────┼─────────────────────────┘
                                  ▼
                ┌──────────────────────────────────────┐
                │   Targeted CloudFront Invalidation   │
                │  • 0 mutable changes   -> Skip       │
                │  • <= 25 routes        -> Exact list │
                │  • > 25 routes         -> /*         │
                │  (maps */index.html -> /dir/ & file) │
                └──────────────────────────────────────┘
```

---

## Quick Start & Installation

### Option 1: GitHub Actions (Marketplace Action)

Use `edstuurman/s3-cloudfront-etag-deploy@v1` alongside `aws-actions/configure-aws-credentials@v4` with AWS OIDC:

```yaml
- name: Configure AWS credentials via OIDC
  uses: aws-actions/configure-aws-credentials@v4
  with:
    role-to-assume: ${{ secrets.AWS_ROLE_TO_ASSUME }}
    aws-region: ${{ vars.AWS_REGION }}

- name: Deploy to S3 and invalidate CloudFront
  uses: edstuurman/s3-cloudfront-etag-deploy@v1
  with:
    bucket: ${{ vars.S3_BUCKET }}
    distribution-id: ${{ vars.CLOUDFRONT_DISTRIBUTION_ID }}
    dist-dir: ./dist
```

<details>
<summary>All GitHub Action Inputs</summary>

| Input | Default | Description |
| :--- | :--- | :--- |
| `bucket` | *(required)* | Target S3 bucket name. |
| `distribution-id` | `""` | CloudFront distribution ID (optional if `skip-invalidation` is `'true'`). |
| `dist-dir` | `'./dist'` | Path to the built static site directory to deploy. |
| `immutable-prefixes` | `'_astro/,_next/static/,assets/,yt-thumbs/'` | Comma-separated key prefixes treated as content-hashed immutable assets. |
| `max-invalidation-paths` | `'25'` | Maximum changed paths before collapsing invalidation to `/*`. |
| `concurrency` | `'16'` | Maximum parallel `xargs` worker processes for uploads and deletions. |
| `dry-run` | `'false'` | Print planned uploads, deletions, and invalidations without modifying AWS. |
| `no-delete` | `'false'` | Skip deleting obsolete remote S3 objects missing from `dist-dir`. |
| `skip-invalidation` | `'false'` | Skip CloudFront cache invalidation after S3 sync. |
| `force-mutable` | `'false'` | Re-upload all mutable files regardless of matching remote ETags. |
| `force-immutable` | `'false'` | Re-upload all immutable files regardless of ETags and invalidate `/*`. |

</details>

### Option 2: GitLab CI/CD Component Catalog

Use the native GitLab CI/CD Component from the Catalog (`gitlab.com/edstuurman/s3-cloudfront-etag-deploy/deploy@1.2.0`):

```yaml
stages:
  - build
  - deploy

include:
  - component: gitlab.com/edstuurman/s3-cloudfront-etag-deploy/deploy@1.2.0
    inputs:
      stage: deploy
      bucket: $S3_BUCKET
      distribution_id: $CLOUDFRONT_DISTRIBUTION_ID
      dist_dir: ./dist

s3-cloudfront-deploy:
  needs:
    - job: build
      artifacts: true
  rules:
    - if: $CI_COMMIT_BRANCH == $CI_DEFAULT_BRANCH
```

<details>
<summary>All GitLab CI/CD Component Inputs</summary>

| Input | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `job_name` | `string` | `'s3-cloudfront-deploy'` | Name of the generated GitLab CI/CD deployment job. |
| `stage` | `string` | `'deploy'` | Pipeline stage for the deployment job. |
| `image` | `string` | `'registry.gitlab.com/gitlab-org/cloud-deploy/aws-base:latest'` | Container image with `aws` CLI, `bash`, `curl`, and standard POSIX/GNU tools. |
| `bucket` | `string` | `'$S3_BUCKET'` | Target AWS S3 bucket name (defaults to `$S3_BUCKET` CI/CD variable). |
| `distribution_id` | `string` | `'$CLOUDFRONT_DISTRIBUTION_ID'` | CloudFront distribution ID (defaults to `$CLOUDFRONT_DISTRIBUTION_ID`). |
| `dist_dir` | `string` | `'./dist'` | Path to the built static site directory to deploy. |
| `immutable_prefixes` | `string` | `'_astro/,_next/static/,assets/,yt-thumbs/'` | Comma-separated key prefixes treated as content-hashed immutable assets. |
| `max_invalidation_paths` | `string` | `'25'` | Maximum changed paths before collapsing CloudFront invalidation to `/*`. |
| `concurrency` | `string` | `'16'` | Maximum parallel `xargs` worker processes for uploads and deletions. |
| `dry_run` | `boolean` | `false` | Print planned uploads, deletions, and invalidations without modifying AWS. |
| `no_delete` | `boolean` | `false` | Skip deleting obsolete remote S3 objects missing from `dist_dir`. |
| `skip_invalidation` | `boolean` | `false` | Skip CloudFront cache invalidation after S3 sync. |
| `force_mutable` | `boolean` | `false` | Re-upload all mutable files regardless of matching remote ETags. |
| `force_immutable` | `boolean` | `false` | Re-upload all immutable files regardless of ETags and invalidate `/*`. |
| `script_ref` | `string` | `'1.2.0'` | Git tag, branch, or commit SHA used to fetch `s3-deploy.sh`. |
| `script_sha256` | `string` | `'ee1b3a4c82d710d9fb95597bd8ebf42e397380f161176a7755ec6511a1fbad28'` | Expected SHA-256 checksum of `s3-deploy.sh` (set to `''` to skip check for custom refs). |
| `script_base_url` | `string` | `'https://gitlab.com/edstuurman/s3-cloudfront-etag-deploy/-/raw'` | Base raw URL hosting `s3-deploy.sh` for the selected `script_ref`. |

</details>

### Option 3: Direct Script / CLI (`s3-deploy.sh`)

Download [`s3-deploy.sh`](./s3-deploy.sh) directly into your project or CI runner:

```bash
curl -fsSL https://raw.githubusercontent.com/edstuurman/s3-cloudfront-etag-deploy/v1/s3-deploy.sh -o scripts/s3-deploy.sh
chmod +x scripts/s3-deploy.sh
```

Run a dry-run preview before touching S3 or CloudFront:

```bash
./scripts/s3-deploy.sh ./dist \
  --bucket my-static-site-bucket \
  --distribution-id E1234567890ABC \
  --dry-run
```

Execute the deployment:

```bash
S3_BUCKET=my-static-site-bucket \
CLOUDFRONT_DISTRIBUTION_ID=E1234567890ABC \
./scripts/s3-deploy.sh ./dist
```

### Option 4: Run the built-in test suite

The repository includes a zero-network mock test suite verifying Bash 3.2+ compatibility, ETag delta planning, multipart skips, 4-tier cache headers, explicit MIME types, directory-index invalidation mapping, dry-run behavior, and deletion safeguards:

```bash
./tests/test-s3-deploy.sh
```

---

## CLI Options & Environment Variables

CLI flags override their corresponding environment variables when both are provided.

| CLI Option | Environment Variable | Default | Description |
| :--- | :--- | :--- | :--- |
| `[DIST_DIR]` | — | `./dist` | Path to the built static site directory to deploy. |
| `--bucket <name>` | `S3_BUCKET` | *(required)* | Target S3 bucket name. |
| `--distribution-id <id>` | `CLOUDFRONT_DISTRIBUTION_ID` | `""` | CloudFront distribution ID for cache invalidation (optional if `--skip-invalidation` is set). |
| `--immutable-prefixes <list>` | `IMMUTABLE_PREFIXES` | `_astro/,_next/static/,assets/,yt-thumbs/` | Comma-separated key prefixes treated as content-hashed immutable assets. |
| `--max-invalidation-paths <n>` | `MAX_INVALIDATION_PATHS` | `25` | Threshold above which CloudFront invalidation collapses to `/*`. |
| `--concurrency <n>` | `SYNC_PARALLEL_JOBS` | `16` | Maximum parallel `xargs` worker processes for uploads and deletions. |
| `--dry-run` | `DRY_RUN=1` | `0` | Compute and print the upload/delete/invalidation plan without modifying S3 or CloudFront. |
| `--no-delete` | `NO_DELETE=1` | `0` | Skip deleting remote S3 objects that no longer exist in `DIST_DIR`. |
| `--skip-invalidation` | `SKIP_INVALIDATION=1` | `0` | Upload/delete S3 objects without calling `aws cloudfront create-invalidation`. |
| `--force-mutable` | `FORCE_MUTABLE_RESYNC=1` | `0` | Re-upload all mutable files regardless of matching ETags (useful when updating headers). |
| `--force-immutable` | `FORCE_IMMUTABLE_RESYNC=1` | `0` | Re-upload all immutable files regardless of ETags and append `/*` invalidation. |
| `--version` | — | — | Print script version and exit. |
| `-h`, `--help` | — | — | Print usage reference and exit. |

---

## 4-Tier `Cache-Control` & Explicit `Content-Type` Mapping

Static sites mix content-hashed bundles that never change with HTML entry points that update on every build. Splitting browser (`max-age`) and CDN edge (`s-maxage`) lifetimes lets CloudFront serve pages from edge cache for up to a year—until an exact path invalidation purges them—while ensuring browsers always revalidate HTML documents.

### 4-Tier `Cache-Control` Policy

| Tier | Matched Keys / Patterns | `Cache-Control` Header | Rationale |
| :--- | :--- | :--- | :--- |
| **1. Immutable Hashed Assets** | Prefixes in `IMMUTABLE_PREFIXES` (`_astro/`, `_next/static/`, `assets/`, `yt-thumbs/`) | `public, max-age=31536000, immutable` | Safe 1-year browser and CDN cache for content-hashed JS, CSS, fonts, and media. |
| **2. Mutable Media & OG Cards** | `og/*`, `*.png`, `*.svg`, `*.ico`, `*.webp`, `*.jpg`, `*.jpeg` | `public, max-age=86400, s-maxage=31536000, stale-while-revalidate=86400` | 24-hour browser cache with 1-year edge cache cleared on targeted invalidation. |
| **3. Syndication & Metadata** | `*.xml`, `*.txt`, `*.json`, `*.xsl`, `*.webmanifest` | `public, max-age=3600, s-maxage=86400` | Hourly browser refresh for RSS/Atom feeds, sitemaps, `robots.txt`, and manifests. |
| **4. HTML & Everything Else** | `*.html` and all remaining mutable files | `public, max-age=0, s-maxage=31536000, must-revalidate` | Browsers always revalidate (`max-age=0`); CloudFront caches globally (`s-maxage=1y`) until invalidated on deploy. |

### Explicit `Content-Type` Enforcement

Minimal Docker containers often ship incomplete `/etc/mime.types` tables, causing `aws s3 cp` to fall back to `binary/octet-stream` for modern assets such as `.webp`, `.avif`, `.woff2`, `.mjs`, or `.webmanifest`. When CloudFront serves `X-Content-Type-Options: nosniff`, browsers reject those assets outright.

Every upload explicitly passes `--content-type` for:

| Extension(s) | `Content-Type` |
| :--- | :--- |
| `.html` | `text/html; charset=utf-8` |
| `.css` | `text/css; charset=utf-8` |
| `.js`, `.mjs` | `application/javascript; charset=utf-8` |
| `.txt` | `text/plain; charset=utf-8` |
| `.webmanifest` | `application/manifest+json` |
| `.xsl` | `text/xsl` |
| `.woff2` | `font/woff2` |
| `.woff` | `font/woff` |
| `.webp` | `image/webp` |
| `.avif` | `image/avif` |
| `.png` | `image/png` |
| `.jpg`, `.jpeg` | `image/jpeg` |
| `.svg` | `image/svg+xml` |
| `.ico` | `image/x-icon` |

---

## CI/CD Integration

Ready-to-use pipeline templates are included in [`examples/`](./examples):

- **GitLab CI**: [`examples/gitlab-ci.yml`](./examples/gitlab-ci.yml) — Deploys build artifacts at `./dist/` via the native GitLab CI/CD Component (`gitlab.com/edstuurman/s3-cloudfront-etag-deploy/deploy@1.2.0`), with a direct script alternative.
- **GitHub Actions**: [`examples/github-actions.yml`](./examples/github-actions.yml) — Authenticates to AWS via OIDC (`aws-actions/configure-aws-credentials@v4`) with zero long-lived IAM keys and deploys via `edstuurman/s3-cloudfront-etag-deploy@v1`.

---

## Author & Related Projects

- **Author**: [Edouard Stuurman](https://www.stuurman.com/)
- **Architecture Write-Ups**:
  - [Optimizing GitLab CI to S3 MRAP Deployments](https://www.stuurman.com/blog/2026-11-01-optimizing-gitlab-ci-s3-deployments/)
  - [CI/CD Pipelines & ETag Delta Sync](https://www.stuurman.com/blog/2026-11-03-part-3-ci-cd-pipelines-dry-run-mode-and-static-hosting/)
- **Companion Terraform Module**: [terraform-aws-mrap-static-site](https://github.com/edstuurman/terraform-aws-mrap-static-site) ([Terraform Registry](https://registry.terraform.io/modules/edstuurman/mrap-static-site/aws/latest))
- **Starter Theme**: [The Navigator](https://github.com/edstuurman/the-navigator) ([Astro Themes](https://astro.build/themes/details/the-navigator/))

## License

MIT License — see [LICENSE](./LICENSE) for details.
