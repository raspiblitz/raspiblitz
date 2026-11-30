#!/usr/bin/env bash

# The build has no DATA mount yet. Keep this Tor client and its state in /run.
build_tor_unit=raspiblitz-build-tor.service
build_tor_owned=false

stop_build_tor() {
  if $build_tor_owned; then
    if ! sudo systemctl stop "$build_tor_unit" &&
      [ "$(sudo systemctl show --property=LoadState --value "$build_tor_unit")" != not-found ]; then
      return 1
    fi
    build_tor_owned=false
  fi
}

finish_build_tor() {
  local status=$1
  if ! stop_build_tor && [ "$status" -eq 0 ]; then
    status=1
  fi
  exit "$status"
}

start_build_tor() {
  local listeners invocation attempt
  if ! grep -Eq '^[[:space:]]*deb(-src)?[[:space:]]+(\[[^]]*\][[:space:]]+)?tor\+https?://' /etc/apt/sources.list.d/tor.list 2>/dev/null; then
    return 0
  fi

  # The PiKVM release controller may already provide the local APT proxy.
  # APT still checks the signed indexes and reports an unreachable proxy.
  listeners=$(ss -H -ltn 'sport = :9050') || return 1
  if [ -n "$listeners" ]; then
    return 0
  fi

  sudo systemd-run --quiet --collect --unit="$build_tor_unit" --service-type=exec \
    --uid=debian-tor --property=RuntimeDirectory=raspiblitz-build-tor \
    --property=RuntimeDirectoryMode=0700 \
    --property='ExecStartPre=/usr/bin/touch /run/raspiblitz-build-tor/torrc' \
    /usr/bin/tor --defaults-torrc /run/raspiblitz-build-tor/torrc -f /run/raspiblitz-build-tor/torrc \
    --DataDirectory /run/raspiblitz-build-tor \
    --ClientOnly 1 --ExitRelay 0 --RunAsDaemon 0 --SocksPort '127.0.0.1:9050 IsolateDestAddr' \
    --Log 'notice stdout' || return 1
  build_tor_owned=true
  trap 'finish_build_tor "$?"' EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM

  invocation=$(sudo systemctl show --property=InvocationID --value "$build_tor_unit") || return 1
  for ((attempt=0; attempt<90; attempt++)); do
    sudo systemctl is-active --quiet "$build_tor_unit" || break
    if sudo journalctl --quiet --no-pager --output=cat "_SYSTEMD_INVOCATION_ID=$invocation" |
      grep -F 'Bootstrapped 100%' >/dev/null; then
      echo 'Temporary Tor APT transport bootstrapped.'
      return 0
    fi
    sleep 2
  done
  echo 'Temporary Tor APT transport failed to bootstrap.' >&2
  sudo journalctl --quiet --no-pager --output=cat -n 25 --unit="$build_tor_unit" >&2
  return 1
}
