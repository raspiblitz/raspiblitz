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

  export -f grep ss sudo sleep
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
