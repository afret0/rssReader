#!/usr/bin/env bash
set -u

ver="${1:?usage: tool/fetch_apk.sh <version>}"
name="rssReader_${ver}.apk"
out="$HOME/Downloads/$name"
mirror="https://webdav.kekeyuyin.com/updates/$ver/$name"
repo="afret0/rssReader"
log="/tmp/rssReader_apk_fetch_${ver}.log"

say() { echo "$(date '+%F %T') $*" >>"$log"; }
bytes() { wc -c <"$1" | tr -d ' '; }
gh_asset() { gh api "repos/$repo/releases/tags/v$ver" --jq ".assets[] | select(.name==\"$name\") | .$1" 2>/dev/null; }
head_len() { curl -sI -m 10 "$mirror" | awk 'tolower($1)=="content-length:"{gsub(/\r/,"",$2); print $2}' | tail -1; }

say "start ver=$ver out=$out"
for i in $(seq 1 80); do
  size="$(gh_asset size)"
  if [ -n "$size" ]; then
    if [ -f "$out" ] && [ "$(bytes "$out")" = "$size" ]; then
      say "done already-present bytes=$size"; echo "$out"; exit 0
    fi
    len="$(head_len)"
    if [ "$len" = "$size" ]; then
      if curl -fL -m 300 -o "$out.tmp" "$mirror" && [ "$(bytes "$out.tmp")" = "$size" ]; then
        mv "$out.tmp" "$out"; say "done mirror bytes=$size"; echo "$out"; exit 0
      fi
      rm -f "$out.tmp"; say "mirror download failed, retry next poll"
    else
      say "wait mirror len=${len:-none} want=$size poll=$i"
    fi
    if [ "$i" -ge 10 ]; then
      url="$(gh_asset browser_download_url)"
      if [ -n "$url" ]; then
        say "fallback github direct poll=$i"
        if curl -fL -C - -m 1800 -o "$out.gh" "$url" && [ "$(bytes "$out.gh")" = "$size" ]; then
          mv "$out.gh" "$out"; say "done github bytes=$size"; echo "$out"; exit 0
        fi
        say "github download incomplete, resume next poll"
      fi
    fi
  else
    say "wait release poll=$i"
  fi
  sleep 30
done
rm -f "$out.tmp"
say "timeout 40min: release/mirror not ready; manual fallback: gh run download <runId> -n android"
exit 1