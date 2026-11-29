#!/usr/bin/env bats

# Runs tor.onion-service.sh against a test Tor dir with sudo, chown, systemctl and sleep stubbed.

setup() {
  # BATS_TEST_TMPDIR needs bats >= 1.4; ubuntu-22.04 ships 1.2
  T=$(mktemp -d)
  mkdir -p "${T}/bin" "${T}/tor/torrc.d" "${T}/tor/svc" "${T}/cache/tmp" "${T}/stage"
  # staging dirs from mktemp -d land in ${T}/stage so the tests can check they are removed
  export TMPDIR="${T}/stage"
  printf '#!/bin/bash\n"$@"\n' > "${T}/bin/sudo"
  printf '#!/bin/bash\necho "$@" >> "%s/chown.log"\n' "${T}" > "${T}/bin/chown"
  printf '#!/bin/bash\nexit 0\n' > "${T}/bin/systemctl"
  # install as a non-root user: log the requested owner and drop it
  printf '#!/bin/bash\na=()\nwhile [ $# -gt 0 ]; do case "$1" in -o|-g) echo "$1 $2" >> "%s/install.log"; shift 2 ;; *) a+=("$1"); shift ;; esac; done\nexec /usr/bin/install "${a[@]}"\n' "${T}" > "${T}/bin/install"
  printf '#!/bin/bash\nexit 0\n' > "${T}/bin/sleep"
  chmod +x "${T}/bin"/*
  echo "svcaddress.onion" > "${T}/tor/svc/hostname"
  printf '\n# Hidden Service for other\nHiddenServiceDir /x/other\nHiddenServicePort 80 127.0.0.1:1000\n\n\n\n# Hidden Service for svc\nHiddenServiceDir /x/svc\nHiddenServicePort 80 127.0.0.1:2000\n\n' > "${T}/tor/torrc.d/services"
  chmod 600 "${T}/tor/torrc.d/services"
  sed -e "s#/mnt/hdd/app-data/tor#${T}/tor#g" -e "s#/var/cache/raspiblitz#${T}/cache#g" \
    "${BATS_TEST_DIRNAME}/../home.admin/config.scripts/tor.onion-service.sh" > "${T}/onion.sh"
}

teardown() {
  rm -rf "${T}"
}

onion() {
  run env PATH="${T}/bin:${PATH}" runBehindTor=on bash "${T}/onion.sh" "$@"
}

@test "off removes the service and its repeated empty lines" {
  onion off svc
  [ "${status}" -eq 0 ]
  [ -z "$(grep 'svc' "${T}/tor/torrc.d/services")" ]
  grep -q -x 'HiddenServicePort 80 127.0.0.1:1000' "${T}/tor/torrc.d/services"
  [ -z "$(awk 'NF == 0 { b++ } NF > 0 { b = 0 } b > 1' "${T}/tor/torrc.d/services")" ]
  [ "$(stat -c %a "${T}/tor/torrc.d/services")" = 644 ]
  grep -q -x -- '-o bitcoin' "${T}/install.log"
  grep -q -x -- '-g bitcoin' "${T}/install.log"
  [ -z "$(ls -A "${T}/stage")" ]
}

@test "creating a service adds one entry and keeps the others" {
  onion svc 80 2000 443 2001
  [ "${status}" -eq 0 ]
  [ "$(grep -c -x '# Hidden Service for svc' "${T}/tor/torrc.d/services")" -eq 1 ]
  grep -q -x 'HiddenServicePort 443 127.0.0.1:2001' "${T}/tor/torrc.d/services"
  grep -q -x 'HiddenServicePort 80 127.0.0.1:1000' "${T}/tor/torrc.d/services"
  [ -z "$(awk 'NF == 0 { b++ } NF > 0 { b = 0 } b > 1' "${T}/tor/torrc.d/services")" ]
  [ -z "$(ls -A "${T}/stage")" ]
  [ "$(ls -A "${T}/tor/torrc.d")" = services ]
}

@test "a link planted in the old shared cache dir is never written through" {
  echo "keep" > "${T}/victim"
  ln -s "${T}/victim" "${T}/cache/tmp/services"
  onion svc 80 2000
  [ "${status}" -eq 0 ]
  onion off svc
  [ "${status}" -eq 0 ]
  [ "$(cat "${T}/victim")" = keep ]
  [ -f "${T}/tor/torrc.d/services" ] && [ ! -L "${T}/tor/torrc.d/services" ]
  [ ! -e "${T}/chown.log" ] || [ -z "$(grep -F "${T}/victim" "${T}/chown.log")" ]
  # positive control: the run did rewrite the services file
  [ "$(stat -c %a "${T}/tor/torrc.d/services")" = 644 ]
}

@test "a failed rewrite leaves the services file untouched and no staging file behind" {
  printf '#!/bin/bash\nexit 1\n' > "${T}/bin/mv"
  chmod +x "${T}/bin/mv"
  cp "${T}/tor/torrc.d/services" "${T}/before"
  onion off svc
  # sed -i already removed the entry, the compaction step must not have replaced the file
  [ "$(stat -c %a "${T}/tor/torrc.d/services")" = 600 ]
  [ -z "$(ls -A "${T}/stage")" ]
  [ "$(ls -A "${T}/tor/torrc.d")" = services ]
  [[ "${output}" == *"could not tidy"* ]]
}

@test "a failed copy into torrc.d never touches the services file" {
  # this install leaves a partial file behind and fails, like a full disk
  printf '#!/bin/bash\necho partial > "${@: -1}"\nexit 1\n' > "${T}/bin/install"
  chmod +x "${T}/bin/install"
  onion off svc
  [ "$(stat -c %a "${T}/tor/torrc.d/services")" = 600 ]
  [ -z "$(ls -A "${T}/stage")" ]
  [ "$(ls -A "${T}/tor/torrc.d")" = services ]
  [[ "${output}" == *"could not tidy"* ]]
}

@test "the rename replaces a link to a directory instead of moving into it" {
  mkdir "${T}/elsewhere"
  printf '#!/bin/bash\nrm -f "${@: -1}"\nln -s "%s/elsewhere" "${@: -1}"\nexec /bin/mv "$@"\n' "${T}" > "${T}/bin/mv"
  chmod +x "${T}/bin/mv"
  onion off svc
  [ -z "$(ls -A "${T}/elsewhere")" ]
  [ -f "${T}/tor/torrc.d/services" ] && [ ! -L "${T}/tor/torrc.d/services" ]
}

@test "a failed awk run never replaces the services file" {
  # this awk writes its output and then fails, like a read error halfway through the file
  printf '#!/bin/bash\n/usr/bin/awk "$@"\nexit 2\n' > "${T}/bin/awk"
  chmod +x "${T}/bin/awk"
  onion off svc
  [ "$(stat -c %a "${T}/tor/torrc.d/services")" = 600 ]
  [ -z "$(ls -A "${T}/stage")" ]
  [[ "${output}" == *"could not tidy"* ]]
}

@test "an empty services file stays valid" {
  : > "${T}/tor/torrc.d/services"
  onion off svc
  [ "${status}" -eq 0 ]
  [ -f "${T}/tor/torrc.d/services" ] && [ ! -s "${T}/tor/torrc.d/services" ]
  [ "$(stat -c %a "${T}/tor/torrc.d/services")" = 644 ]
  [[ "${output}" != *"could not tidy"* ]]
}

@test "concurrent runs use separate staging files and keep each other's" {
  # a pending staging file of another run must survive this run, failed or not
  echo other > "${T}/tor/torrc.d/.services.other"
  mv "${T}/bin/install" "${T}/install.ok"
  printf '#!/bin/bash\necho partial > "${@: -1}"\nexit 1\n' > "${T}/bin/install"
  chmod +x "${T}/bin/install"
  onion off svc
  [ "$(cat "${T}/tor/torrc.d/.services.other")" = other ]
  [ "$(stat -c %a "${T}/tor/torrc.d/services")" = 600 ]
  mv "${T}/install.ok" "${T}/bin/install"
  onion off other
  [[ "${output}" != *"could not tidy"* ]]
  [ "$(stat -c %a "${T}/tor/torrc.d/services")" = 644 ]
  [ -z "$(grep 'other' "${T}/tor/torrc.d/services")" ]
  [ "$(cat "${T}/tor/torrc.d/.services.other")" = other ]
  [ "$(ls -A "${T}/tor/torrc.d" | sort | tr '\n' ' ')" = ".services.other services " ]
}
