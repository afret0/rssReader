#!/usr/bin/env bash
set -euo pipefail

ver="${1:?usage: tool/publish_github.sh <version>}"
cd "$(dirname "$0")/.."

dist="build/dist"
assets=()
for f in "$dist"/rssReader_"$ver"*; do
  case "$f" in *.sha256|*.log) continue ;; esac
  [ -f "$f" ] && assets+=("$f")
done
if [ ${#assets[@]} -eq 0 ]; then
  echo "no assets for $ver in $dist (run tool/build_release.sh first)" >&2
  exit 1
fi

tag="v$ver"
ok=0
for attempt in 1 2 3; do
  if gh release view "$tag" >/dev/null 2>&1; then
    gh release upload "$tag" "${assets[@]}" --clobber && { ok=1; break; }
  else
    gh release create "$tag" "${assets[@]}" --target "$(git rev-parse HEAD)" --title "rssReader v$ver" --generate-notes && { ok=1; break; }
  fi
  echo "publish attempt $attempt failed, retrying" >&2
  sleep 10
done
[ "$ok" = 1 ] || { echo "GitHub release publish failed after 3 attempts" >&2; exit 1; }

gh release list --limit 200 --json tagName,createdAt \
  --jq 'sort_by(.createdAt) | reverse | .[10:] | .[].tagName' \
  | while read -r t; do
      [ -n "$t" ] || continue
      gh release delete "$t" --yes --cleanup-tag || true
    done
echo "published $tag (${#assets[@]} assets)"
