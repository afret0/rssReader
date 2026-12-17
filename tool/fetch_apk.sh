#!/usr/bin/env bash
set -u

ver="${1:?usage: tool/fetch_apk.sh <version>}"
name="rssReader_${ver}.apk"
out="$HOME/Downloads/$name"
base="${RSSREADER_WEBDAV_BASE:-https://webdav.kekeyuyin.com/updates/rssreader}"
mirror="$base/$ver/$name"
repo="afret0/rssReader"
log="/tmp/rssReader_apk_fetch_${ver}.log"

say() { echo "$(date '+%F %T') $*" >>"$log"; }
bytes() { wc -c <"$1" | tr -d ' '; }
sha() { shasum -a 256 "$1" | awk '{print $1}'; }
gh_size() { gh api "repos/$repo/releases/tags/v$ver" --jq ".assets[] | select(.name==\"$name\") | .size" 2>/dev/null | grep -Eo '^[0-9]+$' | head -1; }

say "start ver=$ver out=$out"
for i in $(seq 1 80); do
  want="$(curl -fsS -m 10 "$mirror.sha256" 2>/dev/null | tr -d '[:space:]')"
  case "$want" in
    *[!0-9a-f]*|'') want='' ;;
  esac
  if [ "${#want}" = 64 ]; then
    if [ -f "$out" ] && [ "$(sha "$out")" = "$want" ]; then
      say "done already-present sha256=$want"; echo "$out"; exit 0
    fi
    if curl -fL -m 300 -o "$out.tmp" "$mirror" && [ "$(sha "$out.tmp")" = "$want" ]; then
      mv "$out.tmp" "$out"; say "done mirror sha256=$want"; echo "$out"; exit 0
    fi
    rm -f "$out.tmp"
    say "wait mirror sha256 mismatch/missing poll=$i"
  else
    size="$(gh_size)"
    if [ -n "$size" ] && [ -f "$out" ] && [ "$(bytes "$out")" = "$size" ]; then
      say "done already-present bytes=$size"; echo "$out"; exit 0
    fi
    if [ "$i" -ge 20 ] && [ -n "$size" ]; then
      say "fallback github direct poll=$i"
      if curl -fL -C - -m 1800 -o "$out.gh" "https://github.com/$repo/releases/download/v$ver/$name" && [ "$(bytes "$out.gh")" = "$size" ]; then
        mv "$out.gh" "$out"; say "done github bytes=$size"; echo "$out"; exit 0
      fi
      say "github download incomplete, resume next poll"
    else
      say "wait webdav sha256 poll=$i"
    fi
  fi
  sleep 30
done
rm -f "$out.tmp"
say "timeout 40min: webdav package not ready; check CI run / rerun tool/fetch_apk.sh $ver"
exit 1