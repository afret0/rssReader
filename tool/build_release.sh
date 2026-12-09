#!/usr/bin/env bash
set -euo pipefail

ver="${1:?usage: tool/build_release.sh <version> [mac apk web ...]}"
cd "$(dirname "$0")/.."
root="$(pwd)"
shift || true
targets=("$@")
if [ ${#targets[@]} -eq 0 ]; then targets=(mac apk web); fi

envfile="${RSSREADER_WEBDAV_ENV:-$HOME/.config/webdav/webdav.env}"
if [ ! -f "$envfile" ]; then
  echo "missing webdav env: $envfile" >&2
  exit 1
fi
WD_URL="$(sed -n 1p "$envfile" | tr -d '[:space:]')"
WD_USER="$(sed -n 2p "$envfile" | tr -d '[:space:]')"
WD_PASS="$(sed -n 3p "$envfile" | tr -d '[:space:]')"
base="${WD_URL%/}"
if [ -z "$WD_URL" ] || [ -z "$WD_USER" ] || [ -z "$WD_PASS" ]; then
  echo "webdav env incomplete (need url/user/pass lines)" >&2
  exit 1
fi

dist="build/dist"
mkdir -p "$dist"

upload() {
  local f="$1" name
  name="$(basename "$f")"
  curl -fsS -m 60 -u "$WD_USER:$WD_PASS" -X MKCOL "$base/$ver/" || true
  curl -fsS -m 900 --speed-time 60 --speed-limit 10240 --retry 2 --retry-all-errors --retry-delay 5 -u "$WD_USER:$WD_PASS" -T "$f" "$base/$ver/$name"
  shasum -a 256 "$f" | awk '{print $1}' > "$f.sha256"
  curl -fsS -m 60 -u "$WD_USER:$WD_PASS" -T "$f.sha256" "$base/$ver/$name.sha256"
  echo "uploaded $name + sha256"
}

for t in "${targets[@]}"; do
  case "$t" in
    mac)
      flutter build macos --release
      staging="$dist/dmg-staging"
      rm -rf "$staging"
      mkdir -p "$staging"
      cp -R build/macos/Build/Products/Release/rssReader.app "$staging/"
      ln -s /Applications "$staging/Applications"
      hdiutil create -volname "rssReader $ver" -srcfolder "$staging" -ov -format UDZO "$dist/rssReader_$ver.dmg"
      upload "$dist/rssReader_$ver.dmg"
      ;;
    apk)
      flutter build apk --release --target-platform android-arm64
      cp build/app/outputs/flutter-apk/app-release.apk "$dist/rssReader_$ver.apk"
      upload "$dist/rssReader_$ver.apk"
      ;;
    web)
      flutter build web --release --no-web-resources-cdn
      (cd build/web && zip -qr "$root/$dist/rssReader_${ver}_web.zip" .)
      upload "$dist/rssReader_${ver}_web.zip"
      ;;
    *)
      echo "unknown target: $t (mac apk web)" >&2
      exit 1
      ;;
  esac
done
