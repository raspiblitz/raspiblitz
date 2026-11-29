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

# Prints the body of one top-level section of the script, such as "ON / INSTALL".
script_section() {
  awk -v section="# $1" '/^# [A-Z][A-Z \/-]+$/ { inside = ($0 == section) } inside' "${SCRIPT}"
}

@test "script parses" {
  bash -n "${SCRIPT}"
}

@test "pins have the expected format" {
  [[ "$(script_value VERSION)" =~ ^2\.[0-9]+\.[0-9]+(-(alpha|beta|rc)\.[0-9]+)?$ ]]
  [ "$(script_value GITHUB_TAG)" = 'v${VERSION}' ]
  [[ "$(script_value GITHUB_COMMIT)" =~ ^[0-9a-f]{40}$ ]]
  [[ "$(script_value GITHUB_SIGN_FINGERPRINT)" =~ ^[0-9A-F]{40}$ ]]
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
  [ "${fingerprints}" = "$(script_value GITHUB_SIGN_FINGERPRINT)" ]
  [ "$(script_value GITHUB_SIGN_KEYRING)" = "/home/admin/config.scripts/jam2-trusted-keys.asc" ]
}

@test "nginx assets use the script's ports" {
  grep -q "listen $(script_value PORT_SSL) ssl" "${NGINX}/sites-available/jam2_ssl.conf"
  grep -q "listen 127.0.0.1:$(script_value PORT_TOR_CLEAR);" "${NGINX}/sites-available/jam2_tor.conf"
  grep -q "listen 127.0.0.1:$(script_value PORT_TOR_SSL) ssl" "${NGINX}/sites-available/jam2_tor_ssl.conf"
  # every backend reference in the snippet points at a jam2 port
  local api obwatch
  api=$(script_value PORT_API)
  obwatch=$(script_value PORT_OBWATCH)
  [ -z "$(grep -E 'proxy_pass https?://127\.0\.0\.1:' "${SNIPPET}" \
    | grep -v -E "127\.0\.0\.1:(${api}|${obwatch})[/;]")" ]
}

@test "jam2 ports do not collide with the legacy Jam" {
  local port
  for port in $(script_value PORT_SSL) $(script_value PORT_TOR_CLEAR) \
    $(script_value PORT_TOR_SSL) $(script_value PORT_API) $(script_value PORT_OBWATCH); do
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

@test "runtime metadata is served from the active backend as files behind the auth check" {
  local location
  for location in features info; do
    awk -v loc="location = /jam/api/v0/${location} {" -v file="alias /opt/jam2/backend/jam2-${location}.json;" '
      $0 == loc { inside = 1 }
      inside && /auth_request \/jam\/internal\/auth;/ { auth = 1 }
      inside && $1 " " $2 == file { alias = 1 }
      inside && /return / { bad = 1 }
      inside && /^}/ { exit !(auth && alias && !bad) }' "${SNIPPET}"
  done
  # once nothing of the build user runs, root removes whatever is at both names, writes them and seals them with the build
  script_function update_backend | awk '
    /if ! stop_build_user \|\| ! chown root:root "\$\{target\}" \|\| ! chmod 0755 "\$\{target\}"; then/ { st = NR }
    $0 == "  rm -f \"${target}/jam2-features.json\" \"${target}/jam2-info.json\"" { r = NR }
    /> "\$\{target\}\/jam2-features.json"/ { f = NR } /> "\$\{target\}\/jam2-info.json"/ { i = NR }
    /\|\| ! seal_dir "\$\{target\}"; then/ { s = NR } /activate_link "\$\{BACKEND_LINK\}" "\$\{target\}"/ { a = NR }
    END { exit !(st && r && f && i && s && a && st < r && r < f && f < i && i < s && s < a) }'
}

@test "services are sandboxed, unprivileged and localhost-only" {
  local units="${BATS_TEST_TMPDIR}/units" unit
  mkdir -p "${units}"
  run bash -c "
    $(script_function write_unit | sed "s#/etc/systemd/system#${units}#")
    $(script_function install_units)
    readlink() { echo /mnt/disk_storage/app-data/joinmarket-ng; }
    systemctl() { :; }
    JMNG_USER=joinmarketng JMNG_DATA_DIR=/mnt/hdd/app-data/joinmarket-ng
    JMNG_HELPER=/usr/local/sbin/raspiblitz-joinmarket-ng-service
    BACKEND_LINK=/opt/jam2/backend API_SERVICE=jam2-api OBWATCH_SERVICE=jam2-obwatch
    PORT_API=$(script_value PORT_API) PORT_OBWATCH=$(script_value PORT_OBWATCH)
    bitcoind_service=bitcoind
    install_units"
  [ "${status}" -eq 0 ]
  unit=$(cat "${units}/jam2-api.service" "${units}/jam2-obwatch.service")
  for setting in NoNewPrivileges=true CapabilityBoundingSet= ProtectSystem=strict \
    ProtectHome=tmpfs IPAddressDeny=any IPAddressAllow=localhost PrivateTmp=true \
    RestrictSUIDSGID=true UMask=0077 User=joinmarketng \
    "ExecStartPre=+/usr/local/sbin/raspiblitz-joinmarket-ng-service prepare" \
    ReadWritePaths=/mnt/hdd/app-data/joinmarket-ng ReadWritePaths=/mnt/disk_storage/app-data/joinmarket-ng; do
    [ "$(grep -c -x "${setting}" <<<"${unit}")" -eq 2 ]
  done
  # jmwalletd is a single-command CLI: a subcommand such as 'serve' makes it exit at once
  grep -q -x "ExecStart=/opt/jam2/backend/bin/jmwalletd --host 127.0.0.1 --port $(script_value PORT_API)" "${units}/jam2-api.service"
  grep -q -x "Wants=bitcoind.service tor.service jam2-obwatch.service" "${units}/jam2-api.service"
  grep -q -x "Environment=\"ORDERBOOK_WATCHER__HTTP_HOST=127.0.0.1\"" "${units}/jam2-obwatch.service"
  grep -q -x "Environment=\"ORDERBOOK_WATCHER__HTTP_PORT=$(script_value PORT_OBWATCH)\"" "${units}/jam2-obwatch.service"
  grep -q -x "ExecStart=/opt/jam2/backend/bin/python -I -m orderbook_watcher.main" "${units}/jam2-obwatch.service"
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
  grep -q -- 'as_build_user cp -R "${repo}/dist/." "${target}/"' "${SCRIPT}"
  # the pins are checked before anything runs
  grep -q -F 'echo "${NODE_SHA256}  ${BUILD_HOME}/node.tar.xz" | sha256sum --check --strict --quiet' "${SCRIPT}"
  grep -q -F -- "--require-hashes --only-binary :all: -r" "${SCRIPT}"
  grep -q -F 'as_build_user "${pip[@]}" check' "${SCRIPT}"
  grep -q -F 'npm_config_ignore_scripts=true' "${SCRIPT}"
  grep -q -F "grep -q -- '--hash=sha256:'" "${SCRIPT}"
  grep -q -F '[ "$(as_build_user git -C "${src}" rev-parse HEAD)" != "${JMNG_COMMIT}" ]' "${SCRIPT}"
  grep -q -F '[ "${verified}" != "${JMNG_COMMIT}" ]' "${SCRIPT}"
  # only plain files and directories of the UI build are published
  script_function update_webui | grep -q -F '[ -n "$(find "${target}" ! -type f ! -type d -print -quit)" ]' 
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
  # positive control: the stubs do reach pkill when the build user is stopped
  run env PATH="${stubs}:${PATH}" bash -c "$(script_function stop_build_user); BUILD_USER=jam2; stop_build_user"
  [ -s "${log}" ]
}

@test "the EXIT cleanup is armed only after the lock is held" {
  local fn
  fn=$(script_function acquire_lock)
  awk '/flock -n 9/ { lock = NR } /trap cleanup EXIT/ { trap = NR } END { exit !(lock && trap && lock < trap) }' <<<"${fn}"
  [ "$(grep -c 'trap cleanup EXIT' "${SCRIPT}")" -eq 1 ]
  [ "$(dirname "$(script_value LOCK_FILE)")" = "/run" ]
}

@test "the cleanup removes every build no link points to" {
  local opt="${BATS_TEST_TMPDIR}/opt"
  mkdir -p "${opt}/backend-0.42.0-a-1" "${opt}/backend-0.44.1-b-2" "${opt}/webui-2.0.0-1" "${opt}/webui-2.0.0-2" "${BATS_TEST_TMPDIR}/keep"
  touch "${BATS_TEST_TMPDIR}/keep/file"
  ln -s "${opt}/backend-0.42.0-a-1" "${opt}/backend"
  ln -s "${opt}/webui-2.0.0-2" "${opt}/webui"
  ln -s "${BATS_TEST_TMPDIR}/keep" "${opt}/backend-link-9"
  run bash -c "
    $(script_function cleanup)
    reset_build_user() { echo reset; }
    INSTALL_ROOT='${opt}' BACKEND_LINK='${opt}/backend' WEBUI_LINK='${opt}/webui'
    cleanup"
  [ "${status}" -eq 0 ]
  [ "${output}" = reset ]
  [ -d "${opt}/backend-0.42.0-a-1" ] && [ -d "${opt}/webui-2.0.0-2" ]
  [ ! -e "${opt}/backend-0.44.1-b-2" ] && [ ! -e "${opt}/webui-2.0.0-1" ]
  # a symlink is never followed
  [ -e "${BATS_TEST_TMPDIR}/keep/file" ]
  [ ! -e "${opt}/backend-link-9" ]
  # the previous backend of an update that has not passed its start check stays
  mkdir -p "${opt}/backend-0.44.1-b-2"
  run bash -c "
    $(script_function cleanup)
    reset_build_user() { :; }
    INSTALL_ROOT='${opt}' BACKEND_LINK='${opt}/backend' WEBUI_LINK='${opt}/webui' previous='${opt}/backend-0.44.1-b-2'
    cleanup"
  [ -d "${opt}/backend-0.44.1-b-2" ]
  script_section "UPDATE" | grep -A4 -x '      elif ! start_new_backend "${previous}"; then' | grep -q -x '        previous=""'
  # only a passed start check lets the previous build go
  [ "$(script_section "UPDATE" | grep -c 'previous=""')" -eq 1 ]
}

@test "active_build reads the version from the active build name" {
  local opt="${BATS_TEST_TMPDIR}/opt" commit
  commit=$(printf 'a%.0s' {1..40})
  mkdir -p "${opt}"
  ln -s "${opt}/backend-0.42.0-${commit}-1700000000" "${opt}/backend"
  ln -s "${opt}/webui-2.0.0-beta.4-1700000000" "${opt}/webui"
  run bash -c "$(script_function active_build); INSTALL_ROOT='${opt}'; active_build backend; active_build webui; active_build missing"
  [ "${output}" = "0.42.0-${commit}
2.0.0-beta.4" ]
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
$(script_function activate_link)
$(script_function restart_services)
$(script_function start_new_backend)
API_SERVICE=jam2-api OBWATCH_SERVICE=jam2-obwatch PORT_API=28185 PORT_OBWATCH=62611
BACKEND_LINK="${BATS_TEST_TMPDIR}/opt/backend" START_TIMEOUT=2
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

# Sets OLD and NEW backend dirs with the link on NEW.
make_backends() {
  OLD="${BATS_TEST_TMPDIR}/opt/backend-0.41.0-$(printf 'a%.0s' {1..40})-1"
  NEW="${BATS_TEST_TMPDIR}/opt/backend-0.42.0-$(printf 'b%.0s' {1..40})-2"
  mkdir -p "${OLD}" "${NEW}"
  ln -sfn "${NEW}" "${BATS_TEST_TMPDIR}/opt/backend"
}

@test "start_new_backend keeps a build that answers" {
  make_backends
  run bash -c "$(load_start_helpers)
    curl() { printf 200; }
    start_new_backend '${OLD}'"
  [ "${status}" -eq 0 ]
  [ "$(readlink "${BATS_TEST_TMPDIR}/opt/backend")" = "${NEW}" ]
}

@test "start_new_backend switches back to the previous build and restarts it" {
  make_backends
  local calls="${BATS_TEST_TMPDIR}/systemctl.calls"
  run bash -c "$(load_start_helpers)
    systemctl() { echo \"\$*\" >> '${calls}'; return 0; }
    curl() { case \"\$(readlink \"\${BACKEND_LINK}\")\" in *-aaaa*) printf 200 ;; *) printf 000 ;; esac; }
    start_new_backend '${OLD}'"
  [ "${status}" -eq 1 ]
  [ "$(readlink "${BATS_TEST_TMPDIR}/opt/backend")" = "${OLD}" ]
  [ "$(grep -c -x 'restart jam2-obwatch jam2-api' "${calls}")" -eq 2 ]
  [ -z "$(grep 'does not start either' <<<"${output}")" ]
}

@test "start_new_backend without a previous build fails and keeps the new one" {
  make_backends
  run bash -c "$(load_start_helpers)
    curl() { printf 000; }
    start_new_backend ''"
  [ "${status}" -eq 1 ]
  [ "$(readlink "${BATS_TEST_TMPDIR}/opt/backend")" = "${NEW}" ]
  grep -q 'does not start either' <<<"${output}"
}

@test "on, update and refresh-auth check that the services answer" {
  local on update refresh
  on=$(script_section "ON / INSTALL")
  update=$(script_section "UPDATE")
  refresh=$(script_section "REFRESH-AUTH")
  grep -q -x '    restart_services || fail "jam2 is installed, but its services do not answer. Remove it with '"'off'"'."' <<<"${on}"
  grep -q -x '      elif ! start_new_backend "${previous}"; then' <<<"${update}"
  grep -q -x '        systemctl try-restart "${OBWATCH_SERVICE}" "${API_SERVICE}"' <<<"${update}"
  grep -q -x '    restart_services || fail "The jam2 services did not restart."' <<<"${refresh}"
  [ -z "$(grep -E '^[[:space:]]*systemctl (re)?start ' <<<"${on}${update}")" ]
  # a failed nginx config must not leave enabled services behind
  awk '/if ! install_nginx_config; then/ && !n { n = NR } /install_units/ && !u { u = NR } END { exit !(n && u && n < u) }' <<<"${on}"
  # the units are current before the backend switch, so a failed unit write needs no switch back
  awk '/install_units/ && !u { u = NR } /update_backend/ && !b { b = NR } END { exit !(u && b && u < b) }' <<<"${update}"
}

@test "on installs only once, like the bonus template" {
  script_section "ON / INSTALL" | awk '
    /if \[ "\$\{isInstalled\}" = "1" \]; then/ { i = NR } /exit 1/ && i && !e { e = NR } /acquire_lock/ { l = NR }
    END { exit !(i && e && l && i < e && e < l) }'
}

@test "builds start from a reset build user and exits and off reset it too" {
  local fn
  for fn in update_backend update_webui; do
    script_function "${fn}" | awk '/return 0/ && !s { s = NR } /^  reset_build_user \|\| return 1$/ && !r { r = NR } /as_build_user/ && !b { b = NR }
      END { exit !(s && r && b && s < r && r < b) }'
  done
  script_function cleanup | grep -q -x '  reset_build_user'
  script_section "OFF / UNINSTALL" | awk '/reset_build_user/ { r = NR } /userdel / { u = NR } END { exit !(r && u && r < u) }'
}

@test "root takes over a build only once nothing of the build user runs" {
  # backend: stopped before root writes the metadata and seals, reset after the import check and before the switch
  script_function update_backend | awk '/if ! stop_build_user \|\| ! chown root:root/ { st = NR } /rm -f "\$\{target\}\/jam2-features.json"/ { m = NR }
    /PYTHONDONTWRITEBYTECODE=1/ { i = NR } /^  reset_build_user && activate_link/ { r = NR }
    END { exit !(st && m && i && r && st < m && m < i && i < r) }'
  # UI: the build user copies its output, then it is reset before the checks and the seal
  script_function update_webui | awk '/as_build_user cp -R/ { c = NR } /\|\| ! reset_build_user; then/ { r = NR } /seal_dir "\$\{target\}"/ { s = NR }
    END { exit !(c && r && s && c <= r && r < s) }'
  # the onion service helper runs as root after the builds, whose last step resets the build user
  script_section "ON / INSTALL" | awk '/update_webui \|\|/ { w = NR } /tor.onion-service.sh/ { t = NR } END { exit !(w && t && w < t) }'
  script_function reset_build_user | grep -q '/var/cache/raspiblitz'
}

@test "a Password B change renews the jam2 web access" {
  grep -q -F 'if ! sudo /home/admin/config.scripts/bonus.jam2.sh refresh-auth; then' \
    "${BATS_TEST_DIRNAME}/../home.admin/config.scripts/blitz.passwords.sh"
  script_section "REFRESH-AUTH" | grep -q -x '  refresh_basic_auth || fail "Could not renew the jam2 basic auth."'
}

@test "the build user's processes are frozen before its jobs go and killed after" {
  local stubs="${BATS_TEST_TMPDIR}/bin" log="${BATS_TEST_TMPDIR}/order.log"
  mkdir -p "${stubs}"
  printf '#!/bin/bash\necho "find $*" >> "%s"\n' "${log}" > "${stubs}/find"
  printf '#!/bin/bash\n[ -n "$(grep "pkill -KILL" "%s" 2>/dev/null)" ] && exit 1\nexit 0\n' "${log}" > "${stubs}/pgrep"
  printf '#!/bin/bash\necho "pkill $*" >> "%s"\n' "${log}" > "${stubs}/pkill"
  chmod +x "${stubs}"/*
  run env PATH="${stubs}:${PATH}" bash -c "
    $(script_function stop_build_user)
    sleep() { :; }
    BUILD_USER=jam2
    stop_build_user"
  [ "${status}" -eq 0 ]
  [ "$(sed -n 1p "${log}")" = "pkill -STOP -u jam2" ]
  [ "$(sed -n 2p "${log}")" = "find /var/spool/cron -xdev -user jam2 -type f -delete" ]
  [ "$(sed -n 3p "${log}")" = "pkill -KILL -u jam2" ]
  # a parent stopped along with its child is resumed to reap it
  script_function stop_build_user | grep -q -F 'kill -CONT "${parent}"'
  # the jobs are removed again once no process is left
  [ "$(tail -n 1 "${log}")" = "find /var/spool/cron -xdev -user jam2 -type f -delete" ]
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

# Runs seal_dir on DIR as the current user, who stands in for root.
run_seal() {
  run bash -c "$(script_function seal_dir | sed -e "s/root:root/$(id -un):$(id -gn)/" -e "s/! -user root/! -user $(id -un)/"); seal_dir '$1'"
}

@test "a build may only link inside itself or to the system Python" {
  local dir="${BATS_TEST_TMPDIR}/backend-x" bad
  mkdir -p "${dir}/bin" "${dir}/lib/site"
  ln -s lib "${dir}/lib64"
  ln -s /usr/bin/python3 "${dir}/bin/python"
  ln -s python "${dir}/bin/python3"
  ln -s python "${dir}/bin/python3.11"
  ln -s site/mod.py "${dir}/lib/link.py"
  echo x > "${dir}/lib/site/mod.py"
  chmod 0666 "${dir}/lib/site/mod.py"
  run_seal "${dir}"
  [ "${status}" -eq 0 ]
  [ -z "$(find "${dir}" -perm /022 ! -type l)" ]
  for bad in /tmp/planted.py ../../../escape ../site/mod.py .. site/../../x /usr/local/bin/python3 \
    "${dir}/lib/site/mod.py" /usr/bin/python3/../../../etc/passwd; do
    ln -s "${bad}" "${dir}/lib/bad.py"
    run_seal "${dir}"
    [ "${status}" -eq 1 ]
    rm "${dir}/lib/bad.py"
  done
  ln "${dir}/lib/site/mod.py" "${dir}/lib/site/hard.py"
  run_seal "${dir}"
  [ "${status}" -eq 1 ]
  rm "${dir}/lib/site/hard.py"
  # positive control after the removals
  run_seal "${dir}"
  [ "${status}" -eq 0 ]
}

# Creates a throwaway signer key pair and a repo with a tag in a build home; sets globals.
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
  HOME_DIR="${BATS_TEST_TMPDIR}/home"
  REPO="${HOME_DIR}/jam"
  mkdir -p "${HOME_DIR}"
  git init -q "${REPO}"
  git -C "${REPO}" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
  COMMIT=$(git -C "${REPO}" rev-parse HEAD)
}

sign_tag() {
  GNUPGHOME="${KEYS}" git -C "${REPO}" -c user.name=t -c user.email=t@t -c gpg.program=gpg \
    -c user.signingkey="$1" tag -f -s -m "$2" "$2" >/dev/null 2>&1
}

# Runs verify_jam_tag through the script's real as_build_user, with sudo reduced to the current user.
run_verify() {
  rm -rf "${HOME_DIR}/gnupg"
  run bash -c "
    $(script_function as_build_user)
    $(script_function verify_jam_tag)
    sudo() { [ \"\$1\" = -u ] && shift 2; [ \"\$1\" = -- ] && shift; \"\$@\"; }
    BUILD_USER=\$(id -un) BUILD_HOME='${HOME_DIR}'
    GITHUB_SIGN_KEYRING='${KEYS}/trusted.asc' GITHUB_SIGN_FINGERPRINT='${FPR_GOOD}'
    GITHUB_TAG='$1' GITHUB_COMMIT='$2'
    verify_jam_tag"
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
  run_verify v2.0.0-beta.8 "${COMMIT}"
  [ "${status}" -eq 1 ]
  # a good tag on another commit while the pinned commit is checked out
  sign_tag "${FPR_GOOD}" v2.0.0-beta.9
  git -C "${REPO}" -c user.name=t -c user.email=t@t commit -q --allow-empty -m next
  sign_tag "${FPR_GOOD}" v2.0.0-beta.7
  git -C "${REPO}" checkout -q "${COMMIT}"
  run_verify v2.0.0-beta.7 "${COMMIT}"
  [ "${status}" -eq 1 ]
  run_verify v2.0.0-beta.9 "${COMMIT}"
  [ "${status}" -eq 0 ]
  # the pinned, signed tag while another commit is checked out
  git -C "${REPO}" checkout -q -
  run_verify v2.0.0-beta.9 "${COMMIT}"
  [ "${status}" -eq 1 ]
  rm -rf "${KEYS}"
}

@test "verify_jam_tag ignores a git config planted in the build home" {
  make_signed_repo
  sign_tag "${FPR_BAD}" v2.0.0-beta.9
  # A fake gpg that claims a valid signature by the pinned key
  printf '#!/bin/sh\necho "[GNUPG:] NEWSIG"\necho "[GNUPG:] GOODSIG X good"\necho "[GNUPG:] VALIDSIG %s 2026-01-01 0 4 0 22 10 00 %s"\necho "[GNUPG:] TRUST_ULTIMATE 0 pgp"\nexit 0\n' \
    "${FPR_GOOD}" "${FPR_GOOD}" > "${HOME_DIR}/fakegpg"
  chmod +x "${HOME_DIR}/fakegpg"
  printf '[gpg]\n\tprogram = %s\n' "${HOME_DIR}/fakegpg" > "${HOME_DIR}/.gitconfig"
  # positive control: git does use that config when nothing overrides it
  run env HOME="${HOME_DIR}" git -C "${REPO}" verify-tag --raw v2.0.0-beta.9
  [ "${status}" -eq 0 ]
  run_verify v2.0.0-beta.9 "${COMMIT}"
  [ "${status}" -eq 1 ]
  rm -rf "${KEYS}"
}

@test "reset_build_user leaves an empty build home" {
  local home="${BATS_TEST_TMPDIR}/jam2home"
  mkdir -p "${home}/.config/git" "${home}/jam"
  printf '[gpg]\n\tprogram = /bin/true\n' > "${home}/.gitconfig"
  run bash -c "
    $(script_function reset_build_user)
    id() { return 0; }
    stop_build_user() { return 0; }
    find() { :; }
    install() { mkdir -m 0700 \"\${@: -1}\"; }
    BUILD_USER=jam2 BUILD_HOME='${home}'
    reset_build_user"
  [ "${status}" -eq 0 ]
  [ -d "${home}" ]
  [ -z "$(ls -A "${home}")" ]
  # a symlinked home is refused, not followed
  rm -rf "${home}"
  mkdir -p "${BATS_TEST_TMPDIR}/elsewhere"
  touch "${BATS_TEST_TMPDIR}/elsewhere/keep"
  ln -s "${BATS_TEST_TMPDIR}/elsewhere" "${home}"
  run bash -c "
    $(script_function reset_build_user)
    id() { return 0; }
    stop_build_user() { return 0; }
    find() { :; }
    BUILD_USER=jam2 BUILD_HOME='${home}'
    reset_build_user"
  [ "${status}" -eq 1 ]
  [ -e "${BATS_TEST_TMPDIR}/elsewhere/keep" ]
  # processes that do not stop keep the home and fail the reset
  rm "${home}"
  mkdir -p "${home}"
  touch "${home}/keep"
  run bash -c "
    $(script_function reset_build_user)
    id() { return 0; }
    stop_build_user() { return 1; }
    BUILD_USER=jam2 BUILD_HOME='${home}'
    reset_build_user"
  [ "${status}" -eq 1 ]
  [ -e "${home}/keep" ]
}

@test "the backend import check runs as the build user, not the wallet user" {
  local fn
  fn=$(script_function update_backend)
  grep -q 'as_build_user env PYTHONDONTWRITEBYTECODE=1 \\$' <<<"${fn}"
  [ -z "$(grep 'as_jmng_user' <<<"${fn}")" ]
}

# Runs install_nginx_config on a test tree; INSTALL_FAILS fails one asset, NGINX_OK=0 rejects the config, RELOAD_OK=0 fails the reload.
run_install_nginx() {
  run bash -c "
    $(script_function install_nginx_config | sed "s#/etc/nginx#${BATS_TEST_TMPDIR}/nginx#g")
    NGINX_SITES=(jam2_ssl.conf jam2_tor.conf jam2_tor_ssl.conf)
    NGINX_SNIPPETS=(jam2-locations.conf jam2-security-headers.conf)
    NGINX_ASSETS='${BATS_TEST_DIRNAME}/../home.admin/assets/nginx'
    install() { case \"\${@: -1}\" in *'${INSTALL_FAILS:-none}') return 1 ;; esac; command cp \"\${@: -2:1}\" \"\${@: -1}\"; }
    nginx() { [ '${NGINX_OK:-1}' = 1 ]; }
    systemctl() { [ '${RELOAD_OK:-1}' = 1 ]; }
    install_nginx_config"
}

@test "install_nginx_config fails on any failed step and on removes the jam2 config then" {
  local n="${BATS_TEST_TMPDIR}/nginx"
  mkdir -p "${n}/snippets" "${n}/sites-available" "${n}/sites-enabled"
  INSTALL_FAILS=jam2_tor.conf run_install_nginx
  [ "${status}" -eq 1 ]
  [ ! -e "${n}/sites-enabled/jam2_tor_ssl.conf" ]
  INSTALL_FAILS=jam2-locations.conf run_install_nginx
  [ "${status}" -eq 1 ]
  [ ! -e "${n}/sites-enabled/jam2_tor.conf" ]
  NGINX_OK=0 run_install_nginx
  [ "${status}" -eq 1 ]
  RELOAD_OK=0 run_install_nginx
  [ "${status}" -eq 1 ]
  # positive control: a good install enables every site
  run_install_nginx
  [ "${status}" -eq 0 ]
  [ -L "${n}/sites-enabled/jam2_tor_ssl.conf" ]
  # on a failure, on removes the jam2 config and makes nginx load the rest again
  script_section "ON / INSTALL" | grep -A1 -x '  if ! install_nginx_config; then' | grep -q -x '    remove_nginx_config'
  touch "${n}/jam2.htpasswd"
  run bash -c "$(script_function remove_nginx_config | sed "s#/etc/nginx#${n}#g")
    NGINX_SITES=(jam2_ssl.conf jam2_tor.conf jam2_tor_ssl.conf)
    NGINX_SNIPPETS=(jam2-locations.conf jam2-security-headers.conf)
    HTPASSWD_FILE='${n}/jam2.htpasswd'
    remove_nginx_config"
  [ -z "$(find "${n}" -name '*jam2*')" ]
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
