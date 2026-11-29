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
  grep -q -- "jmwalletd serve --host 127.0.0.1 --port $(script_value API_PORT)$" <<<"${unit}"
  grep -q -x "Environment=\"ORDERBOOK_WATCHER__HTTP_HOST=127.0.0.1\"" <<<"${unit}"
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
