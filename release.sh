#!/usr/bin/env bash
#
# Publish a Gist GEO plugin release from the source repo's build artifact.
#
# Usage: ./release.sh [--dry-run] [--yes] [--notes "text"] --run <run-id>
#        ./release.sh [--dry-run] [--yes] [--notes "text"] <artifact.zip | folder>
#
#   --run <run-id>  the source repo's Build Plugin run to release: downloads its
#                   "gist-geo-<version>-<commit>-build" artifact with gh
#   <artifact.zip>  that artifact, already downloaded, or a folder holding its
#                   two zips: gist-geo-full-<version>.zip and gist-geo.zip
#   --dry-run       check everything and stop: no git, tag or GitHub step
#   --yes           skip the prompt before the commit, push and release
#   --notes         release notes; default: readme.txt's changelog entry
#
# Then it:
#   1. checks both zips: one top-level gist-geo/ folder, the same version in
#      the header, VIP_GIST_GEO_VERSION, readme.txt and the manifest, no dev
#      files in gist-geo.zip, and `vip-integration validate` on the full zip
#   2. checks that the tag and release don't exist yet
#   3. creates a DRAFT release v<v> with gist-geo.zip, downloads the asset back
#      and compares checksums (a draft creates no tag)
#   4. commits production/gist-geo-<v>.zip and
#      production/with-dependencies/gist-geo-full-<v>.zip, and pushes main
#   5. publishes the draft, which creates the tag. Releases are immutable here:
#      a published tag can't move, so nothing is published until 3 and 4 pass;
#      if either fails, the draft is deleted.

set -euo pipefail

PLUGIN=gist-geo
SOURCE_REPO=prorata-growth/gist-geo-wordpress
BUILD_WORKFLOW="Build Plugin"
REPO_ROOT="$(cd "$(dirname "$0")" && pwd)"
PROD_DIR="$REPO_ROOT/production"
DEPS_DIR="$PROD_DIR/with-dependencies"

die()  { printf 'Error: %s\n' "$*" >&2; exit 1; }
info() { printf '==> %s\n' "$*"; }
usage() { sed -n '3,14p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

DRY_RUN=0
ASSUME_YES=0
NOTES=""
NOTES_SET=0
INPUT=""
RUN_ID=""

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    -y|--yes)  ASSUME_YES=1 ;;
    --notes)   [ $# -ge 2 ] || die "--notes needs a value"; NOTES="$2"; NOTES_SET=1; shift ;;
    --run)     [ $# -ge 2 ] || die "--run needs a run id"; RUN_ID="$2"; shift ;;
    -h|--help) usage 0 ;;
    -*)        die "unknown option: $1" ;;
    *)         [ -z "$INPUT" ] || die "give one artifact zip or folder"; INPUT="$1" ;;
  esac
  shift
done

if [ -n "$RUN_ID" ]; then
  [ -z "$INPUT" ] || die "give --run or an artifact zip or folder, not both"
  [[ "$RUN_ID" =~ ^[0-9]+$ ]] || die "--run needs a numeric run id, not: $RUN_ID"
else
  [ -n "$INPUT" ] || usage 1
  [ -e "$INPUT" ] || die "no such file or folder: $INPUT"
fi
for cmd in git gh zip unzip npx shasum; do
  command -v "$cmd" >/dev/null 2>&1 || die "$cmd is not installed"
done

WORK="$(mktemp -d "${TMPDIR:-/tmp}/gist-geo-release.XXXXXX")"
if [ "$DRY_RUN" -eq 1 ]; then
  info "Dry run: work files are kept in $WORK"
else
  trap 'rm -rf "$WORK"' EXIT
fi

# --- Find the two zips ---------------------------------------------------------

if [ -n "$RUN_ID" ]; then
  RUN_INFO="$(gh run view "$RUN_ID" -R "$SOURCE_REPO" --json workflowName,status,conclusion,headBranch,headSha \
    -q '[.workflowName, .status, .conclusion, .headBranch, .headSha] | join("|")')" \
    || die "can't read run $RUN_ID in $SOURCE_REPO"
  IFS='|' read -r RUN_WF RUN_STATUS RUN_CONCLUSION RUN_BRANCH RUN_SHA <<<"$RUN_INFO"
  [ "$RUN_WF" = "$BUILD_WORKFLOW" ] || die "run $RUN_ID is \"$RUN_WF\", not the $BUILD_WORKFLOW workflow"
  [ "$RUN_STATUS" = "completed" ] && [ "$RUN_CONCLUSION" = "success" ] \
    || die "run $RUN_ID did not succeed ($RUN_STATUS/$RUN_CONCLUSION)"
  [ "$RUN_BRANCH" = "main" ] || die "run $RUN_ID built $RUN_BRANCH, not main"
  info "Downloading the build from $SOURCE_REPO run $RUN_ID (main @ ${RUN_SHA:0:10})"
  gh run download "$RUN_ID" -R "$SOURCE_REPO" --pattern "$PLUGIN-*-build" -D "$WORK/download" >/dev/null \
    || die "can't download the build artifact of run $RUN_ID (artifacts expire after 90 days)"
  SRC="$(find "$WORK/download" -mindepth 1 -maxdepth 1 -type d)"
  [ "$(printf '%s\n' "$SRC" | grep -c .)" = "1" ] || die "run $RUN_ID has no single $PLUGIN-<version>-<commit>-build artifact"
  INPUT="run $RUN_ID"
elif [ -d "$INPUT" ]; then
  SRC="$(cd "$INPUT" && pwd)"
else
  SRC="$WORK/artifact"
  mkdir -p "$SRC"
  unzip -q "$INPUT" -d "$SRC" || die "not a readable zip: $INPUT"
fi

RUNTIME_ZIP="$SRC/$PLUGIN.zip"
[ -f "$RUNTIME_ZIP" ] || die "$PLUGIN.zip is missing from $INPUT"
FULL_ZIP="$(find "$SRC" -maxdepth 1 -name "$PLUGIN-full-*.zip" | head -1)"
[ -n "$FULL_ZIP" ] || die "$PLUGIN-full-<version>.zip is missing from $INPUT"

check_layout() {
  local zip="$1" entries stray
  entries="$(unzip -Z1 "$zip")" || die "not a readable zip: $zip"
  stray="$(printf '%s\n' "$entries" | grep -v -e "^$PLUGIN/" -e '^__MACOSX/' || true)"
  [ -z "$stray" ] || die "$(basename "$zip") must hold exactly one top-level folder, $PLUGIN/"
  for f in "$PLUGIN.php" readme.txt vip-manifest.yaml vendor/autoload.php; do
    grep -qx "$PLUGIN/$f" <<<"$entries" || die "$(basename "$zip"): $PLUGIN/$f is missing"
  done
}
info "Checking the zips' layout"
check_layout "$RUNTIME_ZIP"
check_layout "$FULL_ZIP"

# --- One version everywhere ------------------------------------------------------

read_version() {
  local zip="$1" php readme manifest header const stable plugin_version
  php="$(unzip -p "$zip" "$PLUGIN/$PLUGIN.php" | tr -d '\r')"
  readme="$(unzip -p "$zip" "$PLUGIN/readme.txt" | tr -d '\r')"
  manifest="$(unzip -p "$zip" "$PLUGIN/vip-manifest.yaml" | tr -d '\r')"
  header="$(sed -nE 's/^[[:space:]]*\*[[:space:]]*Version:[[:space:]]*([^[:space:]]+).*/\1/p' <<<"$php" | head -1)"
  const="$(sed -nE "s/.*define\([[:space:]]*'VIP_GIST_GEO_VERSION'[[:space:]]*,[[:space:]]*'([^']+)'.*/\1/p" <<<"$php" | head -1)"
  stable="$(sed -nE 's/^Stable tag:[[:space:]]*([^[:space:]]+).*/\1/p' <<<"$readme" | head -1)"
  plugin_version="$(sed -nE 's/^[[:space:]]+plugin_version:[[:space:]]*([^[:space:]]+).*/\1/p' <<<"$manifest" | head -1)"
  [ -n "$header" ] && [ "$header" = "$const" ] && [ "$header" = "$stable" ] && [ "$header" = "$plugin_version" ] \
    || die "$(basename "$zip"): versions disagree (header '$header', constant '$const', Stable tag '$stable', manifest '$plugin_version')"
  printf '%s' "$header"
}
VERSION="$(read_version "$RUNTIME_ZIP")"
[ "$(read_version "$FULL_ZIP")" = "$VERSION" ] || die "the two zips hold different versions"
[ "$(basename "$FULL_ZIP")" = "$PLUGIN-full-$VERSION.zip" ] || die "$(basename "$FULL_ZIP") doesn't match version $VERSION"
grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$' <<<"$VERSION" || die "version '$VERSION' is not X.Y.Z"
TAG="v$VERSION"
info "Gist GEO $VERSION"

# --- The release zip holds runtime files only ------------------------------------

info "Checking that $PLUGIN.zip holds no development files"
DEV_FILES="$(unzip -Z1 "$RUNTIME_ZIP" | grep -E "^$PLUGIN/(\.github/|bin/|tests/|docs/|node_modules/|fixtures/|vendor/(phpunit|squizlabs|phpstan)/|composer\.(json|lock)$|package(-lock)?\.json$|phpunit\.xml|playwright\.config|phpcs\.xml|phpstan\.neon|versions\.env$|README\.md$|AGENTS\.md$|\.[^/]+$)" || true)"
[ -z "$DEV_FILES" ] || { printf '%s\n' "$DEV_FILES" | head -10 >&2; die "$PLUGIN.zip holds development files"; }

# --- Validate the full build exactly as VIP will -----------------------------------

mkdir -p "$WORK/full"
unzip -q "$FULL_ZIP" -d "$WORK/full"
# The checker version is pinned in the build's own versions.env, so release and CI agree.
VIP_INTEGRATION_VERSION="$(sed -nE 's/^VIP_INTEGRATION_VERSION=([0-9]+\.[0-9]+\.[0-9]+)$/\1/p' "$WORK/full/$PLUGIN/versions.env" 2>/dev/null)"
[ -n "$VIP_INTEGRATION_VERSION" ] || die "the full build has no VIP_INTEGRATION_VERSION in versions.env"
info "Validating $(basename "$FULL_ZIP") with @automattic/vip-integration@$VIP_INTEGRATION_VERSION"
REPORT="$(npx -y "@automattic/vip-integration@$VIP_INTEGRATION_VERSION" validate "$WORK/full/$PLUGIN" 2>&1)" \
  || { printf '%s\n' "$REPORT" >&2; die "validate failed"; }
SUMMARY="$(grep '^Summary:' <<<"$REPORT" || true)"
[ -n "$SUMMARY" ] || { printf '%s\n' "$REPORT" >&2; die "validate printed no Summary line"; }
echo "    $SUMMARY"
grep -q ' 0 failed, 0 warnings' <<<"$SUMMARY" || { printf '%s\n' "$REPORT" >&2; die "validate reported failures or warnings"; }

# --- gist-geo.zip is the validated build, file for file ------------------------------

info "Checking that every file in $PLUGIN.zip is the validated build's file"
mkdir -p "$WORK/runtime"
unzip -q "$RUNTIME_ZIP" -d "$WORK/runtime"
MISMATCH="$(cd "$WORK/runtime" && find . -type f | while IFS= read -r f; do
  if [ ! -f "$WORK/full/$f" ] || [ "$(shasum -a 256 < "$f")" != "$(shasum -a 256 < "$WORK/full/$f")" ]; then echo "$f"; fi
done)"
[ -z "$MISMATCH" ] || { printf '%s\n' "$MISMATCH" | head -10 >&2; die "$PLUGIN.zip holds files that differ from the validated build"; }

# And nothing the plugin runs is missing from it.
MISSING="$(cd "$WORK/full/$PLUGIN" && find "$PLUGIN.php" vip-manifest.yaml readme.txt inc views assets -type f 2>/dev/null | while IFS= read -r f; do
  [ -f "$WORK/runtime/$PLUGIN/$f" ] || echo "$f"
done)"
[ -z "$MISSING" ] || { printf '%s\n' "$MISSING" | head -10 >&2; die "$PLUGIN.zip is missing runtime files"; }

# --- A clean build of main ---------------------------------------------------------

INFO="$WORK/full/$PLUGIN/BUILD-INFO.txt"
[ -f "$INFO" ] || die "the full build has no BUILD-INFO.txt; build it with bin/build-release.sh or the Build Plugin workflow"
BUILD_REF="$(sed -n 's/^ref=//p' "$INFO")"
BUILD_COMMIT="$(sed -n 's/^commit=//p' "$INFO")"
BUILD_DIRTY="$(sed -n 's/^dirty=//p' "$INFO")"
echo "    Built from $BUILD_REF @ ${BUILD_COMMIT:0:10} (uncommitted changes: $BUILD_DIRTY)"
REFUSALS=""
[ "$BUILD_REF" = "main" ] || REFUSALS="${REFUSALS}  this build is from '$BUILD_REF'; release only builds of main"$'\n'
[ "$BUILD_DIRTY" = "no" ] || REFUSALS="${REFUSALS}  this build had uncommitted changes; build from a clean checkout"$'\n'
[ -z "$RUN_ID" ] || [ "$BUILD_COMMIT" = "$RUN_SHA" ] \
  || REFUSALS="${REFUSALS}  BUILD-INFO.txt names commit ${BUILD_COMMIT:0:10}, but run $RUN_ID built ${RUN_SHA:0:10}"$'\n'

# --- Release notes ---------------------------------------------------------------

if [ "$NOTES_SET" -eq 0 ]; then
  NOTES="$(unzip -p "$RUNTIME_ZIP" "$PLUGIN/readme.txt" | tr -d '\r' | awk -v v="$VERSION" '
    /^== Changelog ==/         { inlog = 1; next }
    inlog && /^== /            { exit }
    inlog && $0 == "= " v " =" { grab = 1; next }
    grab && /^= /              { exit }
    grab                       { lines[++n] = $0 }
    END {
      s = 1; while (s <= n && lines[s] ~ /^[[:space:]]*$/) s++
      e = n; while (e >= s && lines[e] ~ /^[[:space:]]*$/) e--
      for (i = s; i <= e; i++) print lines[i]
    }')"
  [ -n "$NOTES" ] || die "readme.txt has no changelog entry for $VERSION (pass --notes to give one)"
fi

# --- Nothing about this release may exist yet --------------------------------------

cd "$REPO_ROOT"
git fetch -q --tags origin 2>/dev/null || true
if git rev-parse -q --verify "refs/tags/$TAG" >/dev/null || git ls-remote --exit-code --tags origin "$TAG" >/dev/null 2>&1; then
  die "tag $TAG already exists. Never reuse a tag: publish the next patch version"
fi
if gh release view "$TAG" >/dev/null 2>&1; then
  die "a release (or draft) named $TAG already exists; delete a stale draft by hand first"
fi
RUNTIME_DEST="$PROD_DIR/$PLUGIN-$VERSION.zip"
FULL_DEST="$DEPS_DIR/$PLUGIN-full-$VERSION.zip"
[ ! -e "$RUNTIME_DEST" ] && [ ! -e "$FULL_DEST" ] || die "production/ already holds zips for $VERSION"

info "Release notes:"
printf '%s\n' "$NOTES" | sed 's/^/    /'

[ "$(git rev-parse --abbrev-ref HEAD 2>/dev/null)" = "main" ] || REFUSALS="${REFUSALS}  this releases checkout is not on main"$'\n'
[ -z "$(git status --porcelain)" ] || REFUSALS="${REFUSALS}  this releases checkout has uncommitted changes"$'\n'
git rev-parse -q --verify HEAD >/dev/null || REFUSALS="${REFUSALS}  this releases repo has no commits yet"$'\n'

if [ -n "$REFUSALS" ]; then
  printf '%s' "$REFUSALS" >&2
  die "$TAG can't be released as things stand$([ "$DRY_RUN" -eq 1 ] && echo ' (dry run: nothing changed)')"
fi

if [ "$DRY_RUN" -eq 1 ]; then
  info "Dry run complete: $TAG would be committed and published. Nothing changed."
  exit 0
fi

# --- Confirm ---------------------------------------------------------------------

if [ "$ASSUME_YES" -ne 1 ]; then
  printf 'Commit, push and publish %s? [y/N] ' "$TAG"
  read -r answer
  [ "$answer" = "y" ] || [ "$answer" = "Y" ] || die "stopped; nothing changed"
fi

# --- Draft, verify, publish ----------------------------------------------------------

ASSET="$WORK/asset/$PLUGIN.zip"
mkdir -p "$WORK/asset" "$WORK/check"
cp "$RUNTIME_ZIP" "$ASSET"

discard_draft() {
  trap - EXIT INT TERM
  gh release delete "$TAG" --yes >/dev/null 2>&1 || true
  rm -rf "$WORK"
  die "$1. The draft was deleted and no tag exists; fix it and run again"
}

info "Creating draft release $TAG"
# Until the zips are pushed, any failure or Ctrl-C deletes the draft.
trap 'discard_draft "stopped before the release was complete"' EXIT INT TERM
gh release create "$TAG" "$ASSET" --draft --target main --title "Gist GEO $VERSION" --notes "$NOTES" >/dev/null

gh release download "$TAG" --pattern "$PLUGIN.zip" --dir "$WORK/check" >/dev/null 2>&1 \
  || discard_draft "could not download the draft's asset"
[ "$(shasum -a 256 < "$WORK/check/$PLUGIN.zip")" = "$(shasum -a 256 < "$ASSET")" ] \
  || discard_draft "the uploaded $PLUGIN.zip doesn't match the build"
[ "$(gh release view "$TAG" --json assets -q '.assets | length')" = "1" ] \
  || discard_draft "the draft should hold exactly one asset"

mkdir -p "$DEPS_DIR"
cp "$RUNTIME_ZIP" "$RUNTIME_DEST"
cp "$FULL_ZIP" "$FULL_DEST"
git add "$RUNTIME_DEST" "$FULL_DEST"
git commit -q -m "Release $VERSION"
if ! git push -q origin main; then
  # A push can report failure yet land. Only undo the commit if origin doesn't have it.
  git fetch -q origin main || true
  if [ "$(git rev-parse HEAD)" != "$(git rev-parse origin/main 2>/dev/null || echo none)" ]; then
    git reset -q --hard HEAD~1
    discard_draft "the push failed"
  fi
fi
trap 'rm -rf "$WORK"' EXIT
trap - INT TERM
info "Committed and pushed the $VERSION zips"

info "Publishing $TAG"
gh release edit "$TAG" --draft=false >/dev/null \
  || die "publishing failed. The verified draft $TAG and the committed zips are in place: publish the draft on GitHub"
info "Published: $(gh release view "$TAG" --json url -q .url)"
