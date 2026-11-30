#!/usr/bin/env bats

setup() {
  export TOR_HELPER="$BATS_TEST_DIRNAME/../home.admin/config.scripts/tor.build.sh"
  export TOR_SOURCE="$BATS_TEST_TMPDIR/tor.list"
  export TOR_TRACE="$BATS_TEST_TMPDIR/calls"
  printf '%s\n' 'deb [arch=amd64 signed-by=/usr/share/keyrings/torproject.gpg] tor+http://fixture.onion trixie main' > "$TOR_SOURCE"
  : > "$TOR_TRACE"

  grep() {
    local args=("$@")
    if [[ ${args[-1]} == /etc/apt/sources.list.d/tor.list ]]; then
      args[-1]="$TOR_SOURCE"
    fi
    command grep "${args[@]}"
  }

  ss() {
    printf '%s' "${TOR_LISTENER:-}"
  }

  sudo() {
    printf '%s\n' "$*" >> "$TOR_TRACE"
    case "$1 $2" in
      "systemctl show")
        case "$3" in
          --property=InvocationID) echo current-invocation ;;
          --property=LoadState) echo "${TOR_LOAD_STATE:-loaded}" ;;
        esac
        ;;
      "systemctl is-active") [[ ${TOR_SERVICE_DOWN:-0} == 0 ]] ;;
      "systemctl stop") [[ ${TOR_STOP_FAILS:-0} == 0 ]] ;;
      "journalctl --quiet")
        if [[ ${TOR_BOOTSTRAP:-1} == 1 ]]; then
          echo 'Bootstrapped 100% (done): Done'
        fi
        ;;
    esac
  }

  sleep() {
    printf '%s\n' "sleep $1" >> "$TOR_TRACE"
  }

  systemd-detect-virt() {
    [[ "$1" == --chroot && ${TOR_CHROOT:-0} == 1 ]]
  }

  mktemp() {
    [ "$*" = '-d /run/raspiblitz-build-tor.XXXXXXXX' ] || return 1
    command mktemp -d "$BATS_TEST_TMPDIR/tor-state.XXXXXXXX"
  }

  chown() {
    [ "$1" = debian-tor:debian-tor ]
  }

  setpriv() {
    printf '%s\n' "$*" >> "$TOR_TRACE"
    if [[ ${TOR_SERVICE_DOWN:-0} == 1 ]]; then
      echo 'fixture Tor startup failure'
      return 1
    fi
    if [[ ${TOR_BOOTSTRAP:-1} == 1 ]]; then
      echo 'Bootstrapped 100% (done): Done'
    else
      echo 'Bootstrapped 75% (enough_dirinfo): Loaded enough directory info to build circuits'
    fi
    exec sleep 120
  }

  export -f grep ss sudo sleep systemd-detect-virt mktemp chown setpriv
}

@test "a direct HTTPS APT source leaves Tor untouched" {
  printf '%s\n' 'deb https://fixture.invalid trixie main' > "$TOR_SOURCE"
  run bash -c 'source "$TOR_HELPER"; start_build_tor || exit 1; stop_build_tor'
  [ "$status" -eq 0 ]
  [ ! -s "$TOR_TRACE" ]
}

@test "an existing proxy is borrowed and never stopped" {
  export TOR_LISTENER='LISTEN 0 4096 127.0.0.1:9050 0.0.0.0:*'
  run bash -c 'source "$TOR_HELPER"; start_build_tor || exit 1; stop_build_tor'
  [ "$status" -eq 0 ]
  [ ! -s "$TOR_TRACE" ]
}

@test "the temporary loopback client waits for its own bootstrap and stops once" {
  printf '%s\n' 'deb tor+http://fixture.onion trixie main' > "$TOR_SOURCE"
  run bash -c 'source "$TOR_HELPER"; start_build_tor || exit 1; stop_build_tor'
  [ "$status" -eq 0 ]
  [[ "$output" == *'Temporary Tor APT transport bootstrapped.'* ]]
  grep -Fq -- '--uid=debian-tor --property=RuntimeDirectory=raspiblitz-build-tor' "$TOR_TRACE"
  grep -Fq -- '--SocksPort 127.0.0.1:9050 IsolateDestAddr' "$TOR_TRACE"
  grep -Fq -- '_SYSTEMD_INVOCATION_ID=current-invocation' "$TOR_TRACE"
  [ "$(grep -c '^systemctl stop raspiblitz-build-tor.service$' "$TOR_TRACE")" -eq 1 ]
}

@test "bootstrap timeout fails and stops the temporary client" {
  export TOR_BOOTSTRAP=0
  run bash -c 'source "$TOR_HELPER"; start_build_tor || exit 1'
  [ "$status" -eq 1 ]
  [[ "$output" == *'failed to bootstrap'* ]]
  [ "$(grep -c '^sleep 2$' "$TOR_TRACE")" -eq 90 ]
  grep -Fxq 'systemctl stop raspiblitz-build-tor.service' "$TOR_TRACE"
}

@test "a stopped Tor client fails early and is cleaned up" {
  export TOR_SERVICE_DOWN=1
  run bash -c 'source "$TOR_HELPER"; start_build_tor || exit 1'
  [ "$status" -eq 1 ]
  ! grep -q '^sleep ' "$TOR_TRACE"
  grep -Fxq 'systemctl stop raspiblitz-build-tor.service' "$TOR_TRACE"
}

@test "cleanup preserves failing build status and catches TERM" {
  run bash -c 'source "$TOR_HELPER"; start_build_tor || exit 1; exit 42'
  [ "$status" -eq 42 ]
  run bash -c 'source "$TOR_HELPER"; start_build_tor || exit 1; kill -TERM "$BASHPID"'
  [ "$status" -eq 143 ]
  [ "$(grep -c '^systemctl stop raspiblitz-build-tor.service$' "$TOR_TRACE")" -eq 2 ]
}

@test "cleanup accepts a collected unit and reports a genuine stop failure" {
  export TOR_STOP_FAILS=1
  export TOR_LOAD_STATE=not-found
  run bash -c 'source "$TOR_HELPER"; start_build_tor || exit 1; stop_build_tor'
  [ "$status" -eq 0 ]
  export TOR_LOAD_STATE=loaded
  run bash -c 'source "$TOR_HELPER"; start_build_tor || exit 1'
  [ "$status" -eq 1 ]
}

@test "a chroot starts Tor before its Onion source exists and reaps its own process" {
  [ "$EUID" -eq 0 ] || skip "the image chroot is provisioned as root"
  export TOR_CHROOT=1
  rm -- "$TOR_SOURCE"
  run bash -c '
    source "$TOR_HELPER"
    start_build_tor --new-source || exit 1
    pid=$build_tor_pid
    dir=$build_tor_dir
    kill -0 "$pid" && test -f "$dir/torrc" || exit 1
    start_build_tor --new-source && test "$build_tor_pid" = "$pid" || exit 1
    stop_build_tor || exit 1
    ! kill -0 "$pid" 2>/dev/null && test ! -e "$dir"
  '
  [ "$status" -eq 0 ]
  [[ "$output" == *'Temporary Tor APT transport bootstrapped.'* ]]
  grep -Fq -- '--reuid=debian-tor --regid=debian-tor --init-groups /usr/bin/tor' "$TOR_TRACE"
  grep -Fq -- '--SocksPort 127.0.0.1:9050 IsolateDestAddr' "$TOR_TRACE"
  ! grep -Eq '^systemd-run|^systemctl' "$TOR_TRACE"
}

@test "a chroot Tor startup failure aborts and removes temporary state" {
  [ "$EUID" -eq 0 ] || skip "the image chroot is provisioned as root"
  export TOR_CHROOT=1 TOR_SERVICE_DOWN=1
  run bash -c 'source "$TOR_HELPER"; start_build_tor --new-source || exit 1; echo package-phase'
  [ "$status" -eq 1 ]
  [[ "$output" == *'fixture Tor startup failure'* ]]
  [[ "$output" != *'package-phase'* ]]
  [ -z "$(find "$BATS_TEST_TMPDIR" -mindepth 1 -maxdepth 1 -name 'tor-state.*' -print)" ]
}

@test "an emulated chroot has a longer, bounded wait without a clearnet fallback" {
  [ "$EUID" -eq 0 ] || skip "the image chroot is provisioned as root"
  export TOR_CHROOT=1 TOR_BOOTSTRAP=0
  run bash -c 'source "$TOR_HELPER"; start_build_tor --new-source || exit 1; echo package-phase'
  [ "$status" -eq 1 ]
  [[ "$output" == *'Bootstrapped 75%'* ]]
  [[ "$output" != *'package-phase'* ]]
  [ "$(grep -c '^sleep 2$' "$TOR_TRACE")" -eq 300 ]
  [ -z "$(find "$BATS_TEST_TMPDIR" -mindepth 1 -maxdepth 1 -name 'tor-state.*' -print)" ]
}
