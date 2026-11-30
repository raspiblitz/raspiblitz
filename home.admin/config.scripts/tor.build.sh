#!/usr/bin/env bash

# The build has no DATA mount yet. Keep this Tor client and its state in /run.
build_tor_unit=raspiblitz-build-tor.service
build_tor_owned=false
build_tor_dir=
build_tor_pid=
build_tor_options=(--ClientOnly 1 --ExitRelay 0 --RunAsDaemon 0
  --SocksPort '127.0.0.1:9050 IsolateDestAddr' --Log 'notice stdout')

stop_build_tor() {
  if $build_tor_owned; then
    if ! sudo systemctl stop "$build_tor_unit" &&
      [ "$(sudo systemctl show --property=LoadState --value "$build_tor_unit")" != not-found ]; then
      return 1
    fi
    build_tor_owned=false
  fi
  if [ -n "$build_tor_pid" ]; then
    kill -TERM "$build_tor_pid" 2>/dev/null || true
    wait "$build_tor_pid" 2>/dev/null || true
    build_tor_pid=
  fi
  if [ -n "$build_tor_dir" ]; then
    rm -rf -- "$build_tor_dir" || return 1
    build_tor_dir=
  fi
}

finish_build_tor() {
  local status=$1
  if ! stop_build_tor && [ "$status" -eq 0 ]; then
    status=1
  fi
  exit "$status"
}

start_build_tor_chroot() {
  if [ "$EUID" -ne 0 ]; then
    echo 'The image chroot must run as root to start the unprivileged Tor client.' >&2
    return 1
  fi

  build_tor_dir=$(mktemp -d /run/raspiblitz-build-tor.XXXXXXXX) || return 1
  touch "$build_tor_dir/torrc" || return 1
  chown debian-tor:debian-tor "$build_tor_dir" || return 1
  setpriv --reuid=debian-tor --regid=debian-tor --init-groups /usr/bin/tor \
    --defaults-torrc "$build_tor_dir/torrc" -f "$build_tor_dir/torrc" \
    --DataDirectory "$build_tor_dir" "${build_tor_options[@]}" >"$build_tor_dir/tor.log" 2>&1 &
  build_tor_pid=$!
}

start_build_tor() {
  local listeners invocation attempt
  local max_attempts=90
  local -a active log failure_log
  if [ "${1:-}" != --new-source ] &&
    ! grep -Eq '^[[:space:]]*deb(-src)?[[:space:]]+(\[[^]]*\][[:space:]]+)?tor\+https?://' /etc/apt/sources.list.d/tor.list 2>/dev/null; then
    return 0
  fi

  # The earlier chroot step or PiKVM release controller may provide the proxy.
  # APT still checks the signed indexes and reports an unreachable proxy.
  if [ -n "$build_tor_pid" ]; then
    kill -0 "$build_tor_pid" 2>/dev/null && return 0
    echo 'Temporary Tor APT transport stopped before the package phase ended.' >&2
    return 1
  fi
  listeners=$(ss -H -ltn 'sport = :9050') || return 1
  if [ -n "$listeners" ]; then
    return 0
  fi

  trap 'finish_build_tor "$?"' EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM

  if systemd-detect-virt --chroot; then
    start_build_tor_chroot || return 1
    # Emulated ARM takes longer to validate the relay descriptors.
    max_attempts=300
    active=(kill -0 "$build_tor_pid")
    log=(cat -- "$build_tor_dir/tor.log")
    failure_log=(tail -n 25 -- "$build_tor_dir/tor.log")
  else
    sudo systemd-run --quiet --collect --unit="$build_tor_unit" --service-type=exec \
      --uid=debian-tor --property=RuntimeDirectory=raspiblitz-build-tor \
      --property=RuntimeDirectoryMode=0700 \
      --property='ExecStartPre=/usr/bin/touch /run/raspiblitz-build-tor/torrc' \
      /usr/bin/tor --defaults-torrc /run/raspiblitz-build-tor/torrc -f /run/raspiblitz-build-tor/torrc \
      --DataDirectory /run/raspiblitz-build-tor "${build_tor_options[@]}" || return 1
    build_tor_owned=true
    invocation=$(sudo systemctl show --property=InvocationID --value "$build_tor_unit") || return 1
    active=(sudo systemctl is-active --quiet "$build_tor_unit")
    log=(sudo journalctl --quiet --no-pager --output=cat "_SYSTEMD_INVOCATION_ID=$invocation")
    failure_log=(sudo journalctl --quiet --no-pager --output=cat -n 25 --unit="$build_tor_unit")
  fi
  for ((attempt=0; attempt<max_attempts; attempt++)); do
    "${active[@]}" 2>/dev/null || break
    if "${log[@]}" | grep -F 'Bootstrapped 100%' >/dev/null; then
      echo 'Temporary Tor APT transport bootstrapped.'
      return 0
    fi
    sleep 2
  done
  echo 'Temporary Tor APT transport failed to bootstrap.' >&2
  "${failure_log[@]}" >&2
  return 1
}
