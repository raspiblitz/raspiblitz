#!/usr/bin/env bats

setup() {
  if [ "$(id -u)" -ne 0 ]; then
    skip "requires root to set file ownership and create fixture block nodes"
  fi
  export FIXTURE="$BATS_TEST_TMPDIR"
  export PATH="$FIXTURE/bin:$PATH"
  scripts="$BATS_TEST_DIRNAME/../home.admin/config.scripts"
  mkdir "$FIXTURE/bin"
}

prepare_tor() {
  if ! getent passwd debian-tor >/dev/null; then
    skip "requires the Debian Tor service account"
  fi
  mkdir -p "$FIXTURE"/{data,mnt,etc/tor,etc/systemd/system,lib/systemd/system}
  ln -s "$FIXTURE/data" "$FIXTURE/mnt/app-data"
  touch "$FIXTURE/etc/tor/torrc" "$FIXTURE/lib/systemd/system/tor@default.service"
  sed -e "s|/mnt/hdd|$FIXTURE/mnt|g" -e "s|/etc/tor|$FIXTURE/etc/tor|g" \
      -e "s|/etc/systemd|$FIXTURE/etc/systemd|g" -e "s|/lib/systemd|$FIXTURE/lib/systemd|g" \
      -e "s|/etc/logrotate.d/raspiblitz-tor|$FIXTURE/logrotate|g" \
      -e "s|/run/raspiblitz-tor-enable.lock|$FIXTURE/tor-enable.lock|g" \
      "$scripts/tor.install.sh" >"$FIXTURE/tor.install.sh"
  cat >"$FIXTURE/bin/sudo" <<'SH'
#!/bin/bash
if [[ "$*" == *"/home/admin/assets/raspiblitz-tor.logrotate "* ]]; then
  exit 0
fi
if [ "$1" = -u ]; then
  shift 2
fi
exec "$@"
SH
  cat >"$FIXTURE/bin/systemctl" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >>"$FIXTURE/systemctl"
case "$1" in
  is-failed) exit 1 ;;
  restart)
    test "$(stat -c '%U:%G:%a' "$FIXTURE/data/tor/notice.log")" = debian-tor:debian-tor:640 &&
      test "$(stat -c '%U:%G:%a' "$FIXTURE/data/tor/info.log")" = debian-tor:debian-tor:640
    ;;
  *) exit 0 ;;
esac
SH
  chmod +x "$FIXTURE/bin/"*
}

@test "Tor starts with missing logs and concurrent retries preserve their contents" {
  prepare_tor
  run bash "$FIXTURE/tor.install.sh" enable
  [ "$status" -eq 0 ]
  [ "$(stat -c '%U:%G:%a' "$FIXTURE/data/tor")" = debian-tor:debian-tor:700 ]
  [ "$(stat -c '%U:%G:%a' "$FIXTURE/data/tor/sys")" = debian-tor:debian-tor:700 ]
  [ "$(stat -c '%U:%G' "$FIXTURE/data/tor/torrc.d")" = root:root ]
  grep -Fxq 'enable tor.service' "$FIXTURE/systemctl"
  grep -Fxq 'restart tor@default' "$FIXTURE/systemctl"

  printf 'existing log\n' >"$FIXTURE/data/tor/notice.log"
  chown root:root "$FIXTURE/data/tor/notice.log"
  bash "$FIXTURE/tor.install.sh" enable >"$FIXTURE/first-retry" 2>&1 &
  first_retry=$!
  run bash "$FIXTURE/tor.install.sh" enable
  [ "$status" -eq 0 ]
  wait "$first_retry"
  [ "$(cat "$FIXTURE/data/tor/notice.log")" = 'existing log' ]
}

@test "Tor enable stops before starting the service if a log is not a regular file" {
  prepare_tor
  mkdir "$FIXTURE/data/tor"
  chown debian-tor:debian-tor "$FIXTURE/data/tor"
  chmod 700 "$FIXTURE/data/tor"
  ln -s "$FIXTURE/other-file" "$FIXTURE/data/tor/notice.log"
  run bash "$FIXTURE/tor.install.sh" enable
  [ "$status" -ne 0 ]
  [ ! -e "$FIXTURE/other-file" ]
  [ ! -e "$FIXTURE/systemctl" ]
  [ "$(stat -c '%U:%G:%a' "$FIXTURE/data/tor")" = debian-tor:debian-tor:700 ]
}

@test "the resize job uses the device mounted at boot and retries a failed resize" {
  mkdir -p "$FIXTURE/dev/block" "$FIXTURE/etc/init.d"
  mknod "$FIXTURE/dev/block/8:18" b 8 18
  job="$FIXTURE/etc/init.d/resize2fs_once"
  printf 'resize2fs "/dev/sda2"\n' >"$job"
  sed -e "s|/etc/init.d/|$FIXTURE/etc/init.d/|g" -e "s|/dev/block/|$FIXTURE/dev/block/|g" \
      "$scripts/blitz.bootdrive.sh" >"$FIXTURE/bootdrive.sh"
  cat >"$FIXTURE/bin/findmnt" <<'SH'
#!/bin/bash
test "$*" = '-nro MAJ:MIN --mountpoint / --types ext4' && echo 8:18
SH
  cat >"$FIXTURE/bin/resize2fs" <<'SH'
#!/bin/bash
printf '%s\n' "$1" >>"$FIXTURE/resizes"
test "${FAIL_RESIZE:-0}" = 0
SH
  cat >"$FIXTURE/bin/update-rc.d" <<'SH'
#!/bin/bash
echo "$*" >>"$FIXTURE/cleanup"
SH
  chmod +x "$FIXTURE/bin/"*

  run env FAIL_RESIZE=1 bash "$FIXTURE/bootdrive.sh" resize-root
  [ "$status" -ne 0 ]
  [ -f "$job" ]
  [ ! -e "$FIXTURE/cleanup" ]

  run bash "$FIXTURE/bootdrive.sh" resize-root
  [ "$status" -eq 0 ]
  [ ! -e "$job" ]
  [ "$(sort -u "$FIXTURE/resizes")" = "$FIXTURE/dev/block/8:18" ]
  [ "$(cat "$FIXTURE/cleanup")" = '-f resize2fs_once remove' ]
}
