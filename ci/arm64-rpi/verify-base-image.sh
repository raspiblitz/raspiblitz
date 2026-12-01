#!/bin/bash

set -euo pipefail

archive=2026-12-01-raspios-bookworm-arm64.img.xz
url=https://downloads.raspberrypi.org/raspios_oldstable_arm64/images/raspios_oldstable_arm64-2026-12-01
sha256=c9757280ad6bd56a6fa9f5ee0b6d1fa7f1cfe88b0e1a331c01d7ef168c0b199b
primary=F4AADD86C4687D69AE04543E796C114AD12B2292
signer=A1CAF182838106A012274F5F18215E13B0FD02F5
keyfile="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/raspberry-pi-downloads.asc"
# Raspberry Pi's Downloads Signing Key rotation:
# https://forums.raspberrypi.com/viewtopic.php?t=394045

cache=${1:?pass the image cache directory}
mkdir -p -- "$cache"
cache=$(cd -- "$cache" && pwd -P)
stage=$(mktemp -d "$cache/.verify.XXXXXX")
trap 'rm -rf -- "$stage"' EXIT

if [[ -f "$cache/$archive" && -f "$cache/$archive.sig" ]]; then
  source_dir=$cache
else
  source_dir=$stage
  curl -fsSL --retry 3 "$url/$archive" -o "$stage/$archive"
  curl -fsSL --retry 3 "$url/$archive.sig" -o "$stage/$archive.sig"
fi

printf '%s  %s\n' "$sha256" "$source_dir/$archive" | sha256sum --check --status
mkdir -m 0700 "$stage/gnupg"
gpg --no-options --batch --homedir "$stage/gnupg" --import "$keyfile"
gpg --no-options --batch --homedir "$stage/gnupg" --status-fd 1 \
  --verify "$source_dir/$archive.sig" "$source_dir/$archive" >"$stage/status"
awk -v signer="$signer" -v primary="$primary" '
  $1 == "[GNUPG:]" && $2 == "VALIDSIG" && $3 == signer && $NF == primary { valid=1 }
  END { if (!valid) { print "Unexpected Raspberry Pi OS signer" >"/dev/stderr"; exit 1 } }
' "$stage/status"

if [[ "$source_dir" == "$stage" ]]; then
  mv -f -- "$stage/$archive" "$stage/$archive.sig" "$cache/"
fi
printf '%s\n' "$cache/$archive"
