#!/usr/bin/env bats

# Pure unit checks for bonus.jam2.sh and its nginx assets: no installation,
# no root privileges, no network.

setup() {
  SCRIPT="${BATS_TEST_DIRNAME}/../home.admin/config.scripts/bonus.jam2.sh"
  KEYRING="${BATS_TEST_DIRNAME}/../home.admin/config.scripts/jam2-trusted-keys.asc"
  NGINX="${BATS_TEST_DIRNAME}/../home.admin/assets/nginx"
  SNIPPET="${NGINX}/snippets/jam2-locations.conf"
}

# Prints the value of a top-level NAME="value" or NAME=value assignment.
script_value() {
  sed -n "s/^$1=\"\{0,1\}\([^\"]*\)\"\{0,1\}$/\1/p" "${SCRIPT}" | head -n 1
}

# Prints one top-level function of the script.
script_function() {
  awk -v name="$1" '$0 ~ "^" name "\\(\\) \\{$" { capture = 1 } capture { print } capture && /^}$/ { exit }' "${SCRIPT}"
}

@test "script parses" {
  bash -n "${SCRIPT}"
}

@test "pins have the expected format" {
  [[ "$(script_value JAM_VERSION)" =~ ^v2\.[0-9]+\.[0-9]+(-(alpha|beta|rc)\.[0-9]+)?$ ]]
  [[ "$(script_value JAM_COMMIT)" =~ ^[0-9a-f]{40}$ ]]
  [[ "$(script_value JAM_SIGNER_FINGERPRINT)" =~ ^[0-9A-F]{40}$ ]]
  [[ "$(script_value NODE_SHA256_ARM64)" =~ ^[0-9a-f]{64}$ ]]
  [[ "$(script_value NODE_SHA256_X64)" =~ ^[0-9a-f]{64}$ ]]
}

@test "every pinned build tool carries a hash" {
  local tools
  tools=$(bash -c "$(script_function build_tools_requirements); build_tools_requirements")
  [ "$(grep -c '==' <<<"${tools}")" -eq 4 ]
  [ "$(grep -c -- '--hash=sha256:[0-9a-f]\{64\}$' <<<"${tools}")" -eq 4 ]
}

@test "trust root holds exactly the pinned Jam signing key" {
  command -v gpg >/dev/null || skip "gpg not installed"
  local fingerprints
  fingerprints=$(gpg --show-keys --with-colons "${KEYRING}" 2>/dev/null \
    | awk -F: '$1 == "pub" { primary = 1; next } $1 == "fpr" && primary { print $10; primary = 0 }')
  [ "${fingerprints}" = "$(script_value JAM_SIGNER_FINGERPRINT)" ]
}

@test "nginx assets use the script's ports" {
  grep -q "listen $(script_value HTTPS_PORT) ssl" "${NGINX}/sites-available/jam2_ssl.conf"
  grep -q "listen 127.0.0.1:$(script_value TOR_HTTP_PORT);" "${NGINX}/sites-available/jam2_tor.conf"
  grep -q "listen 127.0.0.1:$(script_value TOR_HTTPS_PORT) ssl" "${NGINX}/sites-available/jam2_tor_ssl.conf"
  # every backend reference in the snippet points at a jam2 port
  local api obwatch
  api=$(script_value API_PORT)
  obwatch=$(script_value OBWATCH_PORT)
  [ -z "$(grep -E 'proxy_pass https?://127\.0\.0\.1:' "${SNIPPET}" \
    | grep -v -E "127\.0\.0\.1:(${api}|${obwatch})[/;]")" ]
}

@test "jam2 ports do not collide with the legacy Jam" {
  local port
  for port in $(script_value HTTPS_PORT) $(script_value TOR_HTTP_PORT) \
    $(script_value TOR_HTTPS_PORT) $(script_value API_PORT) $(script_value OBWATCH_PORT); do
    [ -z "$(grep -E "(listen|127\.0\.0\.1:)[[:space:]]*${port}([^0-9]|$)" "${NGINX}"/sites-available/jam_*.conf)" ]
  done
}

@test "Tor listeners are loopback-only and there is no plain-HTTP LAN listener" {
  [ -z "$(grep -h -E '^[[:space:]]*listen' "${NGINX}/sites-available/jam2_tor.conf" \
    "${NGINX}/sites-available/jam2_tor_ssl.conf" | grep -v 'listen 127\.0\.0\.1:')" ]
  [ -z "$(grep -E '^[[:space:]]*listen' "${NGINX}/sites-available/jam2_ssl.conf" | grep -v ' ssl')" ]
}

@test "the UI sits behind Password B basic auth" {
  grep -q '^auth_basic "jam2";' "${SNIPPET}"
  grep -q "^auth_basic_user_file $(script_value HTPASSWD_FILE);" "${SNIPPET}"
  [ -z "$(grep 'auth_basic off' "${SNIPPET}")" ]
}

@test "every location re-applies the security headers" {
  # The internal auth location never answers the browser directly, and a
  # bare 'return 404' location sends no content.
  local missing checked
  missing=$(awk '
    /^location / { inside = 1; found = 0; name = $0; next }
    inside && /jam2-security-headers.conf|^    internal;|^    return 404;/ { found = 1 }
    inside && /^}/ { if (!found) print name; inside = 0 }' "${SNIPPET}")
  checked=$(grep -c '^location ' "${SNIPPET}")
  [ -z "${missing}" ]
  [ "${checked}" -gt 5 ]
}

@test "runtime metadata is served as files behind the auth check" {
  local location
  for location in features info; do
    awk -v loc="location = /jam/api/v0/${location} {" '
      $0 == loc { inside = 1 }
      inside && /auth_request \/jam\/internal\/auth;/ { auth = 1 }
      inside && /alias \/opt\/jam2\/meta\// { alias = 1 }
      inside && /return / { bad = 1 }
      inside && /^}/ { exit !(auth && alias && !bad) }' "${SNIPPET}"
  done
}

@test "services are sandboxed, unprivileged and localhost-only" {
  local unit
  unit=$(bash -c "
    $(script_function service_hardening)
    $(script_function api_unit_contents)
    $(script_function obwatch_unit_contents)
    data_dir_real() { echo /mnt/disk_storage/app-data/joinmarket-ng; }
    JMNG_USER=joinmarketng JMNG_DATA_DIR=/mnt/hdd/app-data/joinmarket-ng
    JMNG_SERVICE_HELPER=/usr/local/sbin/raspiblitz-joinmarket-ng-service
    BACKEND_LINK=/opt/jam2/backend OBWATCH_SERVICE=jam2-obwatch
    API_PORT=$(script_value API_PORT) OBWATCH_PORT=$(script_value OBWATCH_PORT)
    bitcoind_service=bitcoind
    api_unit_contents
    echo ---
    obwatch_unit_contents
  ")
  for setting in NoNewPrivileges=true CapabilityBoundingSet= ProtectSystem=strict \
    ProtectHome=tmpfs IPAddressDeny=any IPAddressAllow=localhost PrivateTmp=true \
    RestrictSUIDSGID=true UMask=0077 User=joinmarketng; do
    [ "$(grep -c -x "${setting}" <<<"${unit}")" -eq 2 ]
  done
  grep -q -x "ReadWritePaths=/mnt/hdd/app-data/joinmarket-ng" <<<"${unit}"
  grep -q -x "ReadWritePaths=/mnt/disk_storage/app-data/joinmarket-ng" <<<"${unit}"
  # jmwalletd is a single-command CLI: a subcommand such as 'serve' makes it exit at once
  grep -q -x "ExecStart=/opt/jam2/backend/bin/jmwalletd --host 127.0.0.1 --port $(script_value API_PORT)" <<<"${unit}"
  grep -q -x "Environment=\"ORDERBOOK_WATCHER__HTTP_HOST=127.0.0.1\"" <<<"${unit}"
  grep -q -x "Environment=\"ORDERBOOK_WATCHER__HTTP_PORT=$(script_value OBWATCH_PORT)\"" <<<"${unit}"
  [ -z "$(grep '^RemoveIPC=' <<<"${unit}")" ]
  [ -z "$(grep '0\.0\.0\.0' <<<"${unit}")" ]
  [ -z "$(grep '^User=root' <<<"${unit}")" ]
}

@test "nothing downloaded is built as root" {
  # pip, npm and git only ever run through the build user wrapper
  [ -z "$(grep -n -E '^[[:space:]]*(sudo +)?(npm|pip|python3 -m pip|git) ' "${SCRIPT}")" ]
  grep -q -- '--require-hashes "${requirements\[@\]}"' "${SCRIPT}"
  grep -q -- '--no-index --no-deps --no-build-isolation' "${SCRIPT}"
  grep -q -- 'npm ci --ignore-scripts' "${SCRIPT}"
}

@test "switching JoinMarket-NG off switches jam2 off first" {
  local jmng="${BATS_TEST_DIRNAME}/../home.admin/config.scripts/bonus.joinmarket-ng.sh"
  awk '
    /^if \[ "\$1" = "0" \] \|\| \[ "\$1" = "off" \]; then$/ { off = 1 }
    off && /bonus\.jam2\.sh off/ { jam2 = NR }
    off && /userdel -rf/ { userdel = NR }
    END { exit !(jam2 && userdel && jam2 < userdel) }' "${jmng}"
}

@test "status and menu runs never kill jam2 build processes" {
  local stubs="${BATS_TEST_TMPDIR}/bin" log="${BATS_TEST_TMPDIR}/pkill.log"
  mkdir -p "${stubs}"
  # A build is running: id knows the build user and pgrep finds its processes until pkill ran.
  printf '#!/bin/bash\nif [ "$1" = "-u" ] && [ "$2" = "jam2" ]; then echo 999; exit 0; fi\nexec /usr/bin/id "$@"\n' > "${stubs}/id"
  printf '#!/bin/bash\n[ -s "%s" ] && exit 1\nexit 0\n' "${log}" > "${stubs}/pgrep"
  printf '#!/bin/bash\necho "$*" >> "%s"\n' "${log}" > "${stubs}/pkill"
  printf '#!/bin/bash\nexit 1\n' > "${stubs}/sudo"
  printf '#!/bin/bash\nexit 3\n' > "${stubs}/systemctl"
  chmod +x "${stubs}"/*
  : > "${log}"
  for action in status menu; do
    run env PATH="${stubs}:${PATH}" bash "${SCRIPT}" "${action}"
    [ "${status}" -eq 0 ]
  done
  [ ! -s "${log}" ]
  # positive control: the stubs do reach pkill when the cleanup runs
  run env PATH="${stubs}:${PATH}" bash -c "$(script_function remove_build_user_jobs); $(script_function stop_build_user_processes); BUILD_USER=jam2; stop_build_user_processes"
  [ -s "${log}" ]
}

@test "the EXIT cleanup is armed only after the lock is held" {
  local fn
  fn=$(script_function acquire_lock)
  awk '/flock -n 9/ { lock = NR } /trap cleanup EXIT/ { trap = NR } END { exit !(lock && trap && lock < trap) }' <<<"${fn}"
  [ "$(grep -c 'trap cleanup EXIT' "${SCRIPT}")" -eq 1 ]
}

# Runs the JoinMarket-NG and jam2 blocks of the services menu and prints the sudo calls they make.
run_services_menu_blocks() {
  local choices="$1" jmng="$2" jam2="$3"
  local menu="${BATS_TEST_DIRNAME}/../home.admin/00settingsMenuServices.sh"
  local conf="${BATS_TEST_TMPDIR}/raspiblitz.conf" calls="${BATS_TEST_TMPDIR}/sudo.calls"
  local block
  printf 'joinmarketNG=%s\njam2=%s\nrunBehindTor=on\n' "${jmng}" "${jam2}" > "${conf}"
  : > "${calls}"
  block=$(sed -n '/^# JoinMarket-NG process choice$/,/^# Mempool process choice$/p' "${menu}" \
    | sed "s#/mnt/hdd/app-data/raspiblitz.conf#${conf}#g")
  [ -n "${block}" ]
  CONF="${conf}" CALLS="${calls}" CHOICES="${choices}" joinmarketNG="${jmng}" jam2="${jam2}" \
    runBehindTor=on bash -c '
      whiptail() { :; }
      # jm-ng off also switches jam2 off, like bonus.joinmarket-ng.sh does
      sudo() {
        echo "$*" >> "${CALLS}"
        case "$*" in
          *bonus.joinmarket-ng.sh\ off) printf "joinmarketNG=off\njam2=off\nrunBehindTor=on\n" > "${CONF}" ;;
        esac
        return 0
      }
      eval "$1"
    ' menu "${block}" >/dev/null
  cat "${calls}"
}

@test "services menu: unchecking JoinMarket-NG does not reinstall it through jam2" {
  local calls
  calls=$(run_services_menu_blocks '"j2"' on on)
  grep -q 'bonus.joinmarket-ng.sh off$' <<<"${calls}"
  [ -z "$(grep 'bonus.jam2.sh on$' <<<"${calls}")" ]
  [ -z "$(grep 'bonus.joinmarket-ng.sh on$' <<<"${calls}")" ]
}

@test "services menu: checking only jam2 still installs it (and JoinMarket-NG with it)" {
  local calls
  calls=$(run_services_menu_blocks '"j2"' off off)
  grep -q 'bonus.jam2.sh on$' <<<"${calls}"
  [ -z "$(grep 'bonus.joinmarket-ng.sh off$' <<<"${calls}")" ]
}

@test "every successful JoinMarket-NG update exit syncs the jam2 backend" {
  local jmng="${BATS_TEST_DIRNAME}/../home.admin/config.scripts/bonus.joinmarket-ng.sh"
  awk '
    /^if \[ "\$1" = "update" \]; then$/ { inside = 1; next }
    inside && /^fi$/ { inside = 0 }
    inside && /^  sync_jam2_backend\(\) \{$/ { defined = 1 }
    inside && /^[[:space:]]*exit 0$/ { exits++; if (previous == "sync_jam2_backend") synced++ }
    inside && !/^[[:space:]]*(#.*)?$/ { line = $0; sub(/^[[:space:]]+/, "", line); previous = line }
    END { exit !(defined && exits >= 2 && exits == synced) }' "${jmng}"
}

# Loads the service start and rollback helpers with stubbed system commands.
load_start_helpers() {
  cat <<EOF
$(script_function write_root_file)
$(script_function write_metadata)
$(script_function activate_link)
$(script_function restart_services)
$(script_function rollback_backend)
$(script_function prune_builds)
$(script_function start_or_roll_back)
$(script_function undo_backend_switch)
API_SERVICE=jam2-api OBWATCH_SERVICE=jam2-obwatch API_PORT=28185 OBWATCH_PORT=62611
INSTALL_ROOT="${BATS_TEST_TMPDIR}/opt" META_DIR="${BATS_TEST_TMPDIR}/opt/meta"
BACKEND_LINK="${BATS_TEST_TMPDIR}/opt/backend" START_TIMEOUT=2
PENDING_DIRS=()
chown() { :; }
systemctl() { return 0; }
sleep() { command sleep 0.2; }
EOF
}

@test "restart_services fails when a service never answers" {
  run bash -c "$(load_start_helpers)
    curl() { printf 000; }
    restart_services"
  [ "${status}" -eq 1 ]
  grep -q 'journalctl -u jam2-api' <<<"${output}"
  run bash -c "$(load_start_helpers)
    curl() { case \"\$*\" in *:62611/*) printf 000 ;; *) printf 200 ;; esac; }
    restart_services"
  [ "${status}" -eq 1 ]
  run bash -c "$(load_start_helpers)
    curl() { case \"\$*\" in *:28185/*) printf 500 ;; *) printf 200 ;; esac; }
    restart_services"
  [ "${status}" -eq 1 ]
  run bash -c "$(load_start_helpers)
    curl() { printf 200; }
    restart_services"
  [ "${status}" -eq 0 ]
}

@test "rollback_backend restores the previous backend and its release" {
  local old="${BATS_TEST_TMPDIR}/opt/backend-$(printf 'a%.0s' {1..40})-1"
  local new="${BATS_TEST_TMPDIR}/opt/backend-$(printf 'b%.0s' {1..40})-2"
  mkdir -p "${old}" "${new}" "${BATS_TEST_TMPDIR}/opt/meta"
  ln -s "${new}" "${BATS_TEST_TMPDIR}/opt/backend"
  run bash -c "$(load_start_helpers)
    curl() { printf 200; }
    rollback_backend '${old}' '0.41.0 $(printf 'a%.0s' {1..40})'"
  [ "${status}" -eq 0 ]
  [ "$(readlink "${BATS_TEST_TMPDIR}/opt/backend")" = "${old}" ]
  [ "$(cat "${BATS_TEST_TMPDIR}/opt/meta/backend.release")" = "0.41.0 $(printf 'a%.0s' {1..40})" ]
  # anything that is not a backend build under INSTALL_ROOT is refused
  run bash -c "$(load_start_helpers)
    curl() { printf 200; }
    rollback_backend /tmp '0.41.0 $(printf 'a%.0s' {1..40})'"
  [ "${status}" -eq 1 ]
  [ "$(readlink "${BATS_TEST_TMPDIR}/opt/backend")" = "${old}" ]
}

# Sets OLD and NEW backend dirs with the link on NEW and the old release in the metadata.
make_backends() {
  OLD="${BATS_TEST_TMPDIR}/opt/backend-$(printf 'a%.0s' {1..40})-1"
  NEW="${BATS_TEST_TMPDIR}/opt/backend-$(printf 'b%.0s' {1..40})-2"
  mkdir -p "${OLD}" "${NEW}" "${BATS_TEST_TMPDIR}/opt/meta"
  ln -sfn "${NEW}" "${BATS_TEST_TMPDIR}/opt/backend"
  OLD_RELEASE="0.41.0 $(printf 'a%.0s' {1..40})"
}

@test "start_or_roll_back keeps a build that answers" {
  make_backends
  run bash -c "$(load_start_helpers)
    curl() { printf 200; }
    start_or_roll_back '${OLD}' '${OLD_RELEASE}'"
  [ "${status}" -eq 0 ]
  [ "$(readlink "${BATS_TEST_TMPDIR}/opt/backend")" = "${NEW}" ]
  [ -d "${NEW}" ] && [ -d "${OLD}" ]
}

@test "start_or_roll_back switches back to the previous build and prunes the failed one" {
  make_backends
  run bash -c "$(load_start_helpers)
    curl() { case \"\$(readlink \"\${BACKEND_LINK}\")\" in *-aaaa*) printf 200 ;; *) printf 000 ;; esac; }
    start_or_roll_back '${OLD}' '${OLD_RELEASE}'"
  [ "${status}" -eq 1 ]
  [ "$(readlink "${BATS_TEST_TMPDIR}/opt/backend")" = "${OLD}" ]
  [ ! -e "${NEW}" ]
  [ "$(cat "${BATS_TEST_TMPDIR}/opt/meta/backend.release")" = "${OLD_RELEASE}" ]
}

@test "start_or_roll_back without a previous build fails and keeps the new one" {
  make_backends
  run bash -c "$(load_start_helpers)
    curl() { printf 000; }
    start_or_roll_back '' ''"
  [ "${status}" -eq 1 ]
  [ "$(readlink "${BATS_TEST_TMPDIR}/opt/backend")" = "${NEW}" ]
  [ -d "${NEW}" ]
  [ -z "$(grep 'does not start either' <<<"${output}")" ]
}

@test "restart_services needs a successful restart and both units active" {
  run bash -c "$(load_start_helpers)
    curl() { printf 200; }
    systemctl() { [ \"\$1\" = restart ] && return 1; return 0; }
    restart_services"
  [ "${status}" -eq 1 ]
  run bash -c "$(load_start_helpers)
    curl() { printf 200; }
    systemctl() { [ \"\$1\" = is-active ] && [ \"\$3\" = jam2-obwatch ] && return 3; return 0; }
    restart_services"
  [ "${status}" -eq 1 ]
}

@test "rollback_backend restarts the services and refuses a missing build" {
  make_backends
  local calls="${BATS_TEST_TMPDIR}/systemctl.calls"
  run bash -c "$(load_start_helpers)
    curl() { printf 200; }
    systemctl() { echo \"\$*\" >> '${calls}'; return 0; }
    rollback_backend '${OLD}' '${OLD_RELEASE}'"
  [ "${status}" -eq 0 ]
  grep -q -x 'restart jam2-obwatch jam2-api' "${calls}"
  rm -rf "${OLD}"
  ln -sfn "${NEW}" "${BATS_TEST_TMPDIR}/opt/backend"
  run bash -c "$(load_start_helpers)
    curl() { printf 200; }
    rollback_backend '${OLD}' '${OLD_RELEASE}'"
  [ "${status}" -eq 1 ]
  [ "$(readlink "${BATS_TEST_TMPDIR}/opt/backend")" = "${NEW}" ]
}

# Prints the body of one top-level action section of the script, such as "ON / INSTALL".
script_section() {
  awk -v section="# $1" '/^# [A-Z][A-Z \/-]+$/ { inside = ($0 == section) } inside' "${SCRIPT}"
}

@test "on, update and refresh-auth check that the services answer" {
  local on update refresh
  on=$(script_section "ON / INSTALL")
  update=$(script_section "UPDATE")
  refresh=$(script_section "REFRESH-AUTH")
  grep -q -x '    if ! start_or_roll_back "${previous_backend}" "${previous_release}"; then' <<<"${on}"
  grep -q -x '      elif ! start_or_roll_back "${previous_backend}" "${previous_release}"; then' <<<"${update}"
  grep -q -x '        systemctl try-restart "${OBWATCH_SERVICE}" "${API_SERVICE}"' <<<"${update}"
  grep -q -x '    restart_services || fail "The jam2 services did not restart."' <<<"${refresh}"
  [ -z "$(grep -E '^[[:space:]]*systemctl restart ' <<<"${on}${update}")" ]
  # a failed nginx config must not leave enabled services behind
  awk '/install_nginx_config \|\|/ { n = NR } /install_units \|\|/ { u = NR } END { exit !(n && u && n < u) }' <<<"${on}"
}

@test "builds start from a reset build user and exits and off reset it too" {
  [ "$(script_function new_build_workdir | sed -n 2p)" = "  reset_build_user_state || return 1" ]
  script_function cleanup | grep -q -x '  reset_build_user_state'
  [ "$(script_function seal_dir | sed -n 3p)" = '  check_build_links "${dir}" || return 1' ]
  script_section "OFF / UNINSTALL" | awk '/reset_build_user_state/ { r = NR } /userdel / { u = NR } END { exit !(r && u && r < u) }'
  [ "$(dirname "$(script_value LOCK_FILE)")" = "/run" ]
}

@test "the build user's processes are frozen before its jobs go and killed after" {
  local stubs="${BATS_TEST_TMPDIR}/bin" log="${BATS_TEST_TMPDIR}/order.log"
  mkdir -p "${stubs}"
  printf '#!/bin/bash\nif [ "$1" = "-u" ]; then echo 999; exit 0; fi\nexec /usr/bin/id "$@"\n' > "${stubs}/id"
  printf '#!/bin/bash\necho "crontab $*" >> "%s"\n' "${log}" > "${stubs}/crontab"
  printf '#!/bin/bash\n[ -n "$(grep "pkill -KILL" "%s" 2>/dev/null)" ] && exit 1\nexit 0\n' "${log}" > "${stubs}/pgrep"
  printf '#!/bin/bash\necho "pkill $*" >> "%s"\n' "${log}" > "${stubs}/pkill"
  chmod +x "${stubs}"/*
  run env PATH="${stubs}:${PATH}" bash -c "
    $(script_function remove_build_user_jobs)
    $(script_function stop_build_user_processes)
    sleep() { :; }
    BUILD_USER=jam2
    stop_build_user_processes"
  [ "${status}" -eq 0 ]
  [ "$(sed -n 1p "${log}")" = "pkill -STOP -u jam2" ]
  [ "$(sed -n 2p "${log}")" = "crontab -r -u jam2" ]
  [ "$(sed -n 3p "${log}")" = "pkill -KILL -u jam2" ]
  # the jobs are removed again once no process is left
  [ "$(tail -n 1 "${log}")" = "crontab -r -u jam2" ]
}

@test "build user commands get a private temp dir and no global git config" {
  run bash -c "
    $(script_function as_build_user)
    sudo() { shift 3; \"\$@\"; }
    BUILD_USER=jam2 BUILD_HOME='${BATS_TEST_TMPDIR}'
    as_build_user env"
  [ "${status}" -eq 0 ]
  grep -q -x "TMPDIR=${BATS_TEST_TMPDIR}" <<<"${output}"
  grep -q -x "HOME=${BATS_TEST_TMPDIR}" <<<"${output}"
  grep -q -x 'GIT_CONFIG_GLOBAL=/dev/null' <<<"${output}"
  grep -q -x 'GIT_CONFIG_NOSYSTEM=1' <<<"${output}"
}

@test "sync_jam2_backend updates jam2 as admin and only advises as the app user" {
  local jmng="${BATS_TEST_DIRNAME}/../home.admin/config.scripts/bonus.joinmarket-ng.sh" fn
  fn=$(awk '/^  sync_jam2_backend\(\) \{$/ { c = 1 } c { print } c && /^  }$/ { exit }' "${jmng}")
  [ -n "${fn}" ]
  run bash -c "${fn}
    sudo() { echo \"SUDO \$*\"; }
    id() { echo admin; }
    jam2=on USER_JM=joinmarketng sync_jam2_backend"
  grep -q -x 'SUDO /home/admin/config.scripts/bonus.jam2.sh update backend' <<<"${output}"
  run bash -c "${fn}
    sudo() { echo \"SUDO \$*\"; }
    id() { echo joinmarketng; }
    jam2=on USER_JM=joinmarketng sync_jam2_backend"
  [ -z "$(grep SUDO <<<"${output}")" ]
  grep -q 'bonus.jam2.sh update backend' <<<"${output}"
  run bash -c "${fn}
    sudo() { echo \"SUDO \$*\"; }
    id() { echo admin; }
    jam2=off USER_JM=joinmarketng sync_jam2_backend"
  [ -z "${output}" ]
}

@test "a build may only link inside itself or to the system Python" {
  local dir="${BATS_TEST_TMPDIR}/backend-x"
  mkdir -p "${dir}/bin" "${dir}/lib/site"
  ln -s lib "${dir}/lib64"
  ln -s /usr/bin/python3 "${dir}/bin/python3"
  ln -s python3 "${dir}/bin/python3.11"
  ln -s python3 "${dir}/bin/python"
  echo x > "${dir}/lib/site/mod.py"
  run bash -c "$(script_function check_build_links); check_build_links '${dir}'"
  [ "${status}" -eq 0 ]
  # a link to a file the build user can still change after sealing
  ln -s /tmp/planted.py "${dir}/lib/site/evil.py"
  run bash -c "$(script_function check_build_links); check_build_links '${dir}'"
  [ "${status}" -eq 1 ]
  rm "${dir}/lib/site/evil.py"
  ln "${dir}/lib/site/mod.py" "${dir}/lib/site/hard.py"
  run bash -c "$(script_function check_build_links); check_build_links '${dir}'"
  [ "${status}" -eq 1 ]
  rm "${dir}/lib/site/hard.py"
  # a hop through a directory the build user can write, even when it leads back inside
  ln -s "${dir}/lib/site/mod.py" "${BATS_TEST_TMPDIR}/hop"
  ln -s "${BATS_TEST_TMPDIR}/hop" "${dir}/lib/site/via-hop.py"
  run bash -c "$(script_function check_build_links); check_build_links '${dir}'"
  [ "${status}" -eq 1 ]
  rm "${dir}/lib/site/via-hop.py"
  ln -s ../../../escape "${dir}/lib/site/up.py"
  run bash -c "$(script_function check_build_links); check_build_links '${dir}'"
  [ "${status}" -eq 1 ]
  rm "${dir}/lib/site/up.py"
  ln -s /usr/local/bin/python3 "${dir}/bin/python-local"
  run bash -c "$(script_function check_build_links); check_build_links '${dir}'"
  [ "${status}" -eq 1 ]
  rm "${dir}/bin/python-local"
  # an absolute target that climbs out with '..'
  ln -s "${dir}/lib/../../../../etc/passwd" "${dir}/lib/site/abs.py"
  run bash -c "$(script_function check_build_links); check_build_links '${dir}'"
  [ "${status}" -eq 1 ]
  rm "${dir}/lib/site/abs.py"
  # '..' after an in-tree link: lexically inside, but the kernel resolves it outside
  ln -s .. "${dir}/lib/site/s"
  ln -s s/../../../etc/passwd "${dir}/lib/site/chain.py"
  run bash -c "$(script_function check_build_links); check_build_links '${dir}'"
  [ "${status}" -eq 1 ]
  rm "${dir}/lib/site/chain.py" "${dir}/lib/site/s"
  # leading '..' that stays inside is fine
  ln -s ../site/mod.py "${dir}/lib/site/up-ok.py"
  run bash -c "$(script_function check_build_links); check_build_links '${dir}'"
  [ "${status}" -eq 0 ]
}

# Creates a throwaway signer key pair and a repo with a tag; prints nothing, sets globals.
make_signed_repo() {
  command -v gpg >/dev/null && command -v git >/dev/null || skip "gpg or git not installed"
  KEYS=$(mktemp -d /tmp/jam2k.XXXXXX)
  chmod 700 "${KEYS}"
  local name
  for name in good bad; do
    gpg --homedir "${KEYS}" --batch --pinentry-mode loopback --passphrase '' \
      --quick-gen-key "${name} <${name}@jam2.test>" ed25519 sign never 2>/dev/null
  done
  FPR_GOOD=$(gpg --homedir "${KEYS}" --with-colons --list-keys good@jam2.test | awk -F: '$1 == "fpr" { print $10; exit }')
  FPR_BAD=$(gpg --homedir "${KEYS}" --with-colons --list-keys bad@jam2.test | awk -F: '$1 == "fpr" { print $10; exit }')
  gpg --homedir "${KEYS}" --armor --export "${FPR_GOOD}" > "${KEYS}/trusted.asc"
  REPO="${BATS_TEST_TMPDIR}/jam"
  git init -q "${REPO}"
  git -C "${REPO}" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
  COMMIT=$(git -C "${REPO}" rev-parse HEAD)
}

sign_tag() {
  GNUPGHOME="${KEYS}" git -C "${REPO}" -c user.name=t -c user.email=t@t -c gpg.program=gpg \
    -c user.signingkey="$1" tag -f -s -m "$2" "$2" >/dev/null 2>&1
}

# Runs verify_jam_tag through the script's real as_build_user, with sudo and install reduced to the current user.
run_verify() {
  local home="${BATS_TEST_TMPDIR}/home" work="${BATS_TEST_TMPDIR}/work.$RANDOM"
  mkdir -p "${home}" "${work}"
  run bash -c "
    $(script_function as_build_user)
    $(script_function verify_jam_tag)
    sudo() { [ \"\$1\" = -u ] && shift 2; [ \"\$1\" = -- ] && shift; \"\$@\"; }
    install() { local a=(); while [ \$# -gt 0 ]; do case \"\$1\" in -o|-g) shift 2 ;; *) a+=(\"\$1\"); shift ;; esac; done; command install \"\${a[@]}\"; }
    BUILD_USER=\$(id -un) BUILD_HOME='${home}'
    JAM_TRUSTED_KEYRING='${KEYS}/trusted.asc' JAM_SIGNER_FINGERPRINT='${FPR_GOOD}'
    verify_jam_tag '${work}' '${REPO}' '$1' '$2'"
}

@test "verify_jam_tag accepts only the pinned signer at the pinned commit" {
  make_signed_repo
  sign_tag "${FPR_GOOD}" v2.0.0-beta.9
  run_verify v2.0.0-beta.9 "${COMMIT}"
  [ "${status}" -eq 0 ]
  run_verify v2.0.0-beta.9 "$(printf '0%.0s' {1..40})"
  [ "${status}" -eq 1 ]
  sign_tag "${FPR_BAD}" v2.0.0-beta.9
  run_verify v2.0.0-beta.9 "${COMMIT}"
  [ "${status}" -eq 1 ]
  git -C "${REPO}" tag -f v2.0.0-beta.8 >/dev/null
  run_verify v2.0.0-beta.8 ""
  [ "${status}" -eq 1 ]
  rm -rf "${KEYS}"
}

@test "verify_jam_tag ignores a git config planted in the build home" {
  make_signed_repo
  sign_tag "${FPR_BAD}" v2.0.0-beta.9
  local home="${BATS_TEST_TMPDIR}/home"
  mkdir -p "${home}"
  # A fake gpg that claims a valid signature by the pinned key
  printf '#!/bin/sh\necho "[GNUPG:] NEWSIG"\necho "[GNUPG:] GOODSIG X good"\necho "[GNUPG:] VALIDSIG %s 2026-01-01 0 4 0 22 10 00 %s"\necho "[GNUPG:] TRUST_ULTIMATE 0 pgp"\nexit 0\n' \
    "${FPR_GOOD}" "${FPR_GOOD}" > "${home}/fakegpg"
  chmod +x "${home}/fakegpg"
  printf '[gpg]\n\tprogram = %s\n' "${home}/fakegpg" > "${home}/.gitconfig"
  # positive control: git does use that config when nothing overrides it
  run env HOME="${home}" git -C "${REPO}" verify-tag --raw v2.0.0-beta.9
  [ "${status}" -eq 0 ]
  run_verify v2.0.0-beta.9 "${COMMIT}"
  [ "${status}" -eq 1 ]
  rm -rf "${KEYS}"
}

@test "reset_build_user_state leaves an empty build home" {
  local home="${BATS_TEST_TMPDIR}/jam2home"
  mkdir -p "${home}/.config/git" "${home}/build.x"
  printf '[gpg]\n\tprogram = /bin/true\n' > "${home}/.gitconfig"
  run bash -c "
    $(script_function reset_build_user_state)
    id() { return 0; }
    stop_build_user_processes() { return 0; }
    find() { :; }
    install() { mkdir -m 0700 \"\${@: -1}\"; }
    BUILD_USER=jam2 BUILD_HOME='${home}'
    reset_build_user_state"
  [ "${status}" -eq 0 ]
  [ -d "${home}" ]
  [ -z "$(ls -A "${home}")" ]
  # a symlinked home is refused, not followed
  rm -rf "${home}"
  mkdir -p "${BATS_TEST_TMPDIR}/elsewhere"
  touch "${BATS_TEST_TMPDIR}/elsewhere/keep"
  ln -s "${BATS_TEST_TMPDIR}/elsewhere" "${home}"
  run bash -c "
    $(script_function reset_build_user_state)
    id() { return 0; }
    stop_build_user_processes() { return 0; }
    find() { :; }
    BUILD_USER=jam2 BUILD_HOME='${home}'
    reset_build_user_state"
  [ "${status}" -eq 1 ]
  [ -e "${BATS_TEST_TMPDIR}/elsewhere/keep" ]
}

@test "undo_backend_switch restores the previous build without a restart" {
  make_backends
  local calls="${BATS_TEST_TMPDIR}/systemctl.calls"
  : > "${calls}"
  run bash -c "$(load_start_helpers)
    systemctl() { echo \"\$*\" >> '${calls}'; return 0; }
    undo_backend_switch '${OLD}' '${OLD_RELEASE}'"
  [ "${status}" -eq 0 ]
  [ "$(readlink "${BATS_TEST_TMPDIR}/opt/backend")" = "${OLD}" ]
  [ "$(cat "${BATS_TEST_TMPDIR}/opt/meta/backend.release")" = "${OLD_RELEASE}" ]
  [ ! -e "${NEW}" ]
  [ ! -s "${calls}" ]
  run bash -c "$(load_start_helpers)
    undo_backend_switch '' ''"
  [ "${status}" -eq 1 ]
  # an existing directory outside the install root is refused
  mkdir -p "${BATS_TEST_TMPDIR}/elsewhere"
  ln -sfn "${NEW}" "${BATS_TEST_TMPDIR}/opt/backend" 2>/dev/null || true
  run bash -c "$(load_start_helpers)
    undo_backend_switch '${BATS_TEST_TMPDIR}/elsewhere' '${OLD_RELEASE}'"
  [ "${status}" -eq 1 ]
  [ "$(readlink "${BATS_TEST_TMPDIR}/opt/backend")" != "${BATS_TEST_TMPDIR}/elsewhere" ]
}

@test "a failed activation step switches the backend back before failing" {
  local on update
  on=$(script_section "ON / INSTALL")
  update=$(script_section "UPDATE")
  grep -A3 -x '  if ! write_metadata "${JMNG_VERSION}" "${JMNG_COMMIT}"; then' <<<"${on}" | grep -q 'undo_backend_switch "${previous_backend}" "${previous_release}"'
  grep -A3 -x '      if ! write_metadata "${JMNG_VERSION}" "${JMNG_COMMIT}" || ! install_units; then' <<<"${update}" | grep -q 'undo_backend_switch "${previous_backend}" "${previous_release}"'
}

@test "the backend import check runs as the build user, not the wallet user" {
  local fn
  fn=$(script_function build_backend)
  grep -q 'as_build_user env PYTHONDONTWRITEBYTECODE=1 "${target}/bin/python" -I -c' <<<"${fn}"
  [ -z "$(grep 'as_jmng_user' <<<"${fn}")" ]
}

# Prints the nginx backup, restore and remove helpers with /etc/nginx moved to the test directory.
nginx_helpers() {
  {
    script_function remove_nginx_config
    script_function backup_nginx_config
    script_function restore_nginx_config
  } | sed "s#/etc/nginx#${BATS_TEST_TMPDIR}/nginx#g"
  echo "NGINX_SITES=(jam2_ssl.conf jam2_tor.conf jam2_tor_ssl.conf)"
  echo "NGINX_SNIPPETS=(jam2-locations.conf jam2-security-headers.conf)"
}

@test "a rejected nginx config brings back the previous jam2 config" {
  local n="${BATS_TEST_TMPDIR}/nginx" backup="${BATS_TEST_TMPDIR}/backup"
  mkdir -p "${n}/snippets" "${n}/sites-available" "${n}/sites-enabled"
  echo old > "${n}/sites-available/jam2_ssl.conf"
  echo old > "${n}/snippets/jam2-locations.conf"
  ln -s "${n}/sites-available/jam2_ssl.conf" "${n}/sites-enabled/jam2_ssl.conf"
  run bash -c "$(nginx_helpers); backup_nginx_config '${backup}'"
  [ "${status}" -eq 0 ]
  # the new install writes every file and enables every site
  for f in jam2_ssl.conf jam2_tor.conf jam2_tor_ssl.conf; do
    echo new > "${n}/sites-available/${f}"
    ln -sfn "${n}/sites-available/${f}" "${n}/sites-enabled/${f}"
  done
  echo new > "${n}/snippets/jam2-locations.conf"
  run bash -c "$(nginx_helpers); restore_nginx_config '${backup}'"
  [ "$(cat "${n}/sites-available/jam2_ssl.conf")" = old ]
  [ "$(cat "${n}/snippets/jam2-locations.conf")" = old ]
  [ -L "${n}/sites-enabled/jam2_ssl.conf" ]
  [ ! -e "${n}/sites-available/jam2_tor.conf" ]
  [ ! -e "${n}/sites-enabled/jam2_tor.conf" ]
}

# Runs install_nginx_config on a test tree; INSTALL_FAILS fails one asset, NGINX_OK=0 rejects the config, RELOAD_OK=0 fails the reload.
run_install_nginx() {
  run bash -c "
    $(nginx_helpers)
    $(script_function install_nginx_config | sed "s#/etc/nginx#${BATS_TEST_TMPDIR}/nginx#g")
    NGINX_ASSETS='${BATS_TEST_DIRNAME}/../home.admin/assets/nginx'
    WORKDIRS=()
    install() { case \"\${@: -1}\" in *'${INSTALL_FAILS:-none}') return 1 ;; esac; command cp \"\${@: -2:1}\" \"\${@: -1}\"; }
    nginx() { [ '${NGINX_OK:-1}' = 1 ]; }
    systemctl() { [ '${RELOAD_OK:-1}' = 1 ]; }
    install_nginx_config"
}

@test "install_nginx_config fails and restores the old config when an install step fails" {
  local n="${BATS_TEST_TMPDIR}/nginx"
  mkdir -p "${n}/snippets" "${n}/sites-available" "${n}/sites-enabled"
  echo old > "${n}/sites-available/jam2_ssl.conf"
  ln -s "${n}/sites-available/jam2_ssl.conf" "${n}/sites-enabled/jam2_ssl.conf"
  INSTALL_FAILS=jam2_tor.conf run_install_nginx
  [ "${status}" -eq 1 ]
  [ "$(cat "${n}/sites-available/jam2_ssl.conf")" = old ]
  [ ! -e "${n}/sites-enabled/jam2_tor_ssl.conf" ]
  [ ! -e "${n}/snippets/jam2-locations.conf" ]
  INSTALL_FAILS=jam2-locations.conf run_install_nginx
  [ "${status}" -eq 1 ]
  [ ! -e "${n}/sites-enabled/jam2_tor.conf" ]
  NGINX_OK=0 run_install_nginx
  [ "${status}" -eq 1 ]
  [ "$(cat "${n}/sites-available/jam2_ssl.conf")" = old ]
  RELOAD_OK=0 run_install_nginx
  [ "${status}" -eq 1 ]
  [ "$(cat "${n}/sites-available/jam2_ssl.conf")" = old ]
  # positive control: a good install replaces the old files and enables every site
  run_install_nginx
  [ "${status}" -eq 0 ]
  [ "$(cat "${n}/sites-available/jam2_ssl.conf")" != old ]
  [ -L "${n}/sites-enabled/jam2_tor_ssl.conf" ]
}

@test "removing the legacy Jam onion service keeps the jam2 one" {
  local helper="${BATS_TEST_DIRNAME}/../home.admin/config.scripts/tor.onion-service.sh"
  local torrc="${BATS_TEST_TMPDIR}/services" stubs="${BATS_TEST_TMPDIR}/bin"
  mkdir -p "${stubs}"
  printf '#!/bin/bash\n"$@"\n' > "${stubs}/sudo"
  printf '#!/bin/bash\nexit 0\n' > "${stubs}/systemctl"
  printf '#!/bin/bash\nexit 0\n' > "${stubs}/sleep"
  printf '#!/bin/bash\nexit 0\n' > "${stubs}/chown"
  chmod +x "${stubs}"/*
  printf '\n# Hidden Service for jam\nHiddenServiceDir /x/jam\nHiddenServicePort 80 127.0.0.1:7502\n\n# Hidden Service for jam2\nHiddenServiceDir /x/jam2\nHiddenServicePort 80 127.0.0.1:7512\n\n' > "${torrc}"
  sed -e "s#^torrc_services=.*#torrc_services=\"${torrc}\"#" -e "s#/var/cache/raspiblitz/tmp#${BATS_TEST_TMPDIR}/cache#g" \
    "${helper}" > "${BATS_TEST_TMPDIR}/onion.sh"
  run env PATH="${stubs}:${PATH}" bash "${BATS_TEST_TMPDIR}/onion.sh" off jam
  [ "${status}" -eq 0 ]
  grep -q -x '# Hidden Service for jam2' "${torrc}"
  grep -q -x 'HiddenServicePort 80 127.0.0.1:7512' "${torrc}"
  [ -z "$(grep -x '# Hidden Service for jam' "${torrc}")" ]
  [ -z "$(grep '127.0.0.1:7502' "${torrc}")" ]
  # recreating the legacy service (its 'on' path) also leaves jam2 alone
  run env PATH="${stubs}:${PATH}" runBehindTor=on bash "${BATS_TEST_TMPDIR}/onion.sh" jam 80 7502 443 7503
  grep -q -x 'HiddenServicePort 80 127.0.0.1:7512' "${torrc}"
  [ "$(grep -c -x '# Hidden Service for jam' "${torrc}")" -eq 1 ]
}

@test "on and update reset the build user before the root activation steps" {
  script_section "ON / INSTALL" | awk '/reset_build_user_state \|\|/ { r = NR } /ACTIVATING JAM2/ { a = NR } /tor.onion-service.sh/ { t = NR } END { exit !(r && a && t && r < a && a < t) }'
  script_section "UPDATE" | awk '/build_backend "\$\{JMNG_COMMIT\}"/ { b = NR } /reset_build_user_state \|\|/ { r = NR } /activate_link "\$\{BACKEND_LINK\}" "\$\{BUILT_BACKEND\}"/ { a = NR } END { exit !(b && r && a && b < r && r < a) }'
  script_function reset_build_user_state | grep -q '/var/cache/raspiblitz'
}
