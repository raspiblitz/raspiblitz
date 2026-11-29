#!/bin/bash
# shellcheck disable=SC2154  # chain, runBehindTor, joinmarketNG and state come from the RaspiBlitz config and cache

# jam2: the Jam v2 web UI on top of JoinMarket-NG (bonus.joinmarket-ng.sh).
# Jam's wallet daemon (jmwalletd) and orderbook watcher come from the installed
# JoinMarket-NG release and run as its 'joinmarketng' user on its data directory,
# so Jam and the JoinMarket-NG TUI share wallets, config.toml and Bitcoin RPC access.
#
# Security model:
# - Nothing downloaded is built or run as root. Builds run as the locked 'jam2' user,
#   which runs no service and is reset before every build and at every exit. Finished
#   builds are sealed root-owned and read-only under /opt/jam2 and switched in atomically.
# - Backend: only the commit of the installed JoinMarket-NG release, after its release
#   signatures are verified again. Python packages are installed with --require-hashes.
# - UI: only the pinned Jam commit behind its tag signed by the pinned release key.
#   Node.js is pinned by SHA-256 and npm runs no install scripts.
# - systemd sandboxes the services: no privileges, a read-only system, writes only to
#   the JoinMarket-NG data directory, network only to localhost (the rest goes via Tor).
# - nginx serves the UI over HTTPS on the LAN and on loopback for the onion service,
#   behind basic auth with Password B.

# id string of the app
APPID="jam2"

# version of the Jam web UI
VERSION="2.0.0-beta.4"

# the git repo of the Jam web UI, its signed release tag and the commit the tag must point to
GITHUB_REPO="https://github.com/joinmarket-webui/jam"
GITHUB_TAG="v${VERSION}"
GITHUB_COMMIT="7dbd701001607d87c0ea25f503f9ca22f8ec37c6"

# the Jam release key (theborakompanioni), the only key in the keyring file
GITHUB_SIGN_FINGERPRINT="355022257551EAB126D75616E8070AF0053AAC0D"
GITHUB_SIGN_KEYRING="/home/admin/config.scripts/jam2-trusted-keys.asc"

# HTTPS on the LAN and the loopback listeners of the onion service (the legacy Jam uses 7500-7503)
PORT_SSL="7511"
PORT_TOR_CLEAR="7512"
PORT_TOR_SSL="7513"
# the jam2 services on localhost: jmwalletd and the orderbook watcher (the legacy Jam uses 28183 and 62601)
PORT_API="28185"
PORT_OBWATCH="62611"

# JoinMarket-NG, the backend (Jam 2.0.0-beta.4 needs 0.40.0 or newer)
JMNG_USER="joinmarketng"
JMNG_SCRIPT="/home/admin/config.scripts/bonus.joinmarket-ng.sh"
JMNG_REPO="https://github.com/joinmarket-ng/joinmarket-ng"
JMNG_MIN_VERSION="0.40.0"
JMNG_VENV="/home/${JMNG_USER}/venv"
JMNG_DATA_DIR="/mnt/hdd/app-data/joinmarket-ng"
JMNG_HELPER="/usr/local/sbin/raspiblitz-joinmarket-ng-service"
BACKEND_COMPONENTS=(jmcore jmwallet maker taker tumbler orderbook_watcher jmwalletd)

# Node.js for the UI build only (Jam needs 26.3 or newer), hashes from https://nodejs.org/dist/v26.7.0/SHASUMS256.txt
NODE_VERSION="v26.7.0"
NODE_SHA256_ARM64="afc7a004018485092ac8985b817b0d5684472bd9472e0b57d2ab88737e50090d"
NODE_SHA256_X64="982aa24dd8be4c889c6a8ab337ddff3b0896645b20f4239356e80552c16277ee"

# the build user, the sealed builds and the links to the active ones
BUILD_USER="jam2"
BUILD_HOME="/home/${BUILD_USER}"
INSTALL_ROOT="/opt/jam2"
BACKEND_LINK="${INSTALL_ROOT}/backend"
WEBUI_LINK="${INSTALL_ROOT}/webui"

API_SERVICE="jam2-api"
OBWATCH_SERVICE="jam2-obwatch"
NGINX_ASSETS="/home/admin/assets/nginx"
NGINX_SITES=(jam2_ssl.conf jam2_tor.conf jam2_tor_ssl.conf)
NGINX_SNIPPETS=(jam2-locations.conf jam2-security-headers.conf)
HTPASSWD_FILE="/etc/nginx/jam2.htpasswd"
# in /run, not the world-writable /run/lock, so no other user can create it first
LOCK_FILE="/run/jam2.lock"
# seconds the services get to answer after a restart
START_TIMEOUT=180

# BASIC COMMANDLINE OPTIONS
if [ $# -eq 0 ] || [ "$1" = "-h" ] || [ "$1" = "-help" ]; then
  echo "# bonus.${APPID}.sh status       -> status information (key=value)"
  echo "# bonus.${APPID}.sh on           -> install the app (and JoinMarket-NG when missing)"
  echo "# bonus.${APPID}.sh off          -> uninstall the app, JoinMarket-NG wallets are kept"
  echo "# bonus.${APPID}.sh menu         -> SSH menu dialog"
  echo "# bonus.${APPID}.sh update [all|ui|backend] -> rebuild what is not current"
  echo "# bonus.${APPID}.sh refresh-auth -> renew web access after a Password B change"
  exit 1
fi

# changing actions run as root, the admin user is re-executed through sudo
case "$1" in
  1|on|0|off|update|refresh-auth)
    if [ "${EUID}" -ne 0 ]; then
      if [ "$(id -un)" = "admin" ]; then
        exec sudo "$0" "$@"
      fi
      echo "# FAIL: '$1' must run as root or admin."
      exit 1
    fi
    ;;
esac

echo "# Running: 'bonus.${APPID}.sh $*'"

# check & load raspiblitz config
# shellcheck source=/dev/null
source /mnt/hdd/app-data/raspiblitz.conf 2>/dev/null

if [ "${chain}" = "test" ]; then
  bitcoind_service="tbitcoind"
elif [ "${chain}" = "sig" ]; then
  bitcoind_service="sbitcoind"
else
  bitcoind_service="bitcoind"
fi

#########################
# FUNCTIONS
#########################

fail() {
  echo "# FAIL: $*"
  echo "result='fail'"
  exit 1
}

# Prints the version of the active build of KIND: webui-VERSION-TIME or backend-VERSION-COMMIT-TIME.
active_build() {
  readlink "${INSTALL_ROOT}/$1" 2>/dev/null | sed -n -E "s#^${INSTALL_ROOT}/$1-(.+)-[0-9]+\$#\1#p"
}

# One jam2 action at a time. Only the lock holder cleans up, so a rejected run cannot kill a running build.
acquire_lock() {
  exec 9>"${LOCK_FILE}" || fail "Could not open ${LOCK_FILE}."
  flock -n 9 || fail "Another jam2 operation is running."
  trap cleanup EXIT
}

# Resets the build user and removes every build no link points to (failed and replaced ones),
# except the previous backend of an update that has not passed its start check.
cleanup() {
  local dir
  reset_build_user
  for dir in "${INSTALL_ROOT}"/backend-* "${INSTALL_ROOT}"/webui-*; do
    if [ -e "${dir}" ] && [ "${dir}" != "$(readlink "${BACKEND_LINK}")" ] && [ "${dir}" != "$(readlink "${WEBUI_LINK}")" ] \
      && [ "${dir}" != "${previous:-}" ]; then
      rm -rf --one-file-system -- "${dir}"
    fi
  done
}

# Runs a command as the build user with a minimal environment, in its home.
as_build_user() {
  sudo -u "${BUILD_USER}" -- env -i HOME="${BUILD_HOME}" PATH="/usr/bin:/bin" \
    LANG=C.UTF-8 LC_ALL=C.UTF-8 TMPDIR="${BUILD_HOME}" \
    GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 \
    /bin/bash -c 'cd "${HOME}" || exit 1; exec "$@"' jam2-build "$@"
}

as_jmng_user() {
  sudo -u "${JMNG_USER}" -- env -i HOME="/home/${JMNG_USER}" PATH="/usr/bin:/bin" \
    LANG=C.UTF-8 LC_ALL=C.UTF-8 \
    /bin/bash -c 'cd "${HOME}" || exit 1; exec "$@"' jam2-run "$@"
}

# Freezes the build user's processes, removes its cron and at jobs and kills them, until no job and no process is left.
stop_build_user() {
  local _ parent
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    # frozen processes cannot add a job between the removal and the kill
    pkill -STOP -u "${BUILD_USER}"
    find /var/spool/cron -xdev -user "${BUILD_USER}" -type f -delete 2>/dev/null
    if ! pgrep -u "${BUILD_USER}" >/dev/null; then
      return 0
    fi
    pkill -KILL -u "${BUILD_USER}"
    # a parent stopped along with its child (sudo) has to run again to reap it
    for parent in $(ps -o ppid= -u "${BUILD_USER}"); do
      kill -CONT "${parent}"
    done
    sleep 1
  done
  echo "# FAIL: Processes of the ${BUILD_USER} build user do not stop."
  return 1
}

# Removes everything a build can leave behind: processes, jobs, temp files and the home.
reset_build_user() {
  id -u "${BUILD_USER}" >/dev/null 2>&1 || return 0
  stop_build_user || return 1
  find /tmp /var/tmp /dev/shm /run/lock /var/cache/raspiblitz -xdev -user "${BUILD_USER}" -delete 2>/dev/null
  if [ -L "${BUILD_HOME}" ]; then
    return 1
  fi
  rm -rf --one-file-system -- "${BUILD_HOME}" \
    && install -d -o "${BUILD_USER}" -g "${BUILD_USER}" -m 0700 "${BUILD_HOME}"
}

# Creates the locked build user (no password, no shell) and the root-owned install directory.
prepare_build() {
  if ! id -u "${BUILD_USER}" >/dev/null 2>&1; then
    adduser --system --group --shell /usr/sbin/nologin --home "${BUILD_HOME}" "${BUILD_USER}" || return 1
  fi
  usermod -L "${BUILD_USER}" && install -d -o root -g root -m 0755 "${INSTALL_ROOT}"
}

# Checks what the builds need; sets NODE_ARCH and NODE_SHA256.
check_platform() {
  local dir tool
  case "$(uname -m)" in
    aarch64) NODE_ARCH="arm64" NODE_SHA256="${NODE_SHA256_ARM64}" ;;
    x86_64) NODE_ARCH="x64" NODE_SHA256="${NODE_SHA256_X64}" ;;
    *) fail "Unsupported architecture $(uname -m), jam2 needs aarch64 or x86_64." ;;
  esac
  /usr/bin/python3 -c 'import sys; sys.exit(sys.version_info < (3, 11))' || fail "jam2 needs Python 3.11 or newer."
  for dir in /opt /home; do
    if ! [ "$(df -Pk "${dir}" | awk 'NR == 2 {print $4}')" -ge $((3 * 1024 * 1024)) ] 2>/dev/null; then
      fail "jam2 needs 3 GiB free on ${dir} for the build."
    fi
  done
  for tool in curl git gpg openssl flock sha256sum nginx; do
    command -v "${tool}" >/dev/null || fail "Required tool '${tool}' is missing."
  done
}

# Repairs the JoinMarket-NG integration, checks its data directory and verifies the installed release again.
# Sets JMNG_VERSION and JMNG_COMMIT.
prepare_jmng() {
  local metadata verified
  "${JMNG_SCRIPT}" reconcile || fail "Could not reconcile JoinMarket-NG."
  if [ ! -d "${JMNG_DATA_DIR}" ] || [ -L "${JMNG_DATA_DIR}" ] || [ ! -x "${JMNG_HELPER}" ] \
    || [ "$(readlink -f "/home/${JMNG_USER}/.joinmarket-ng")" != "$(readlink -f "${JMNG_DATA_DIR}")" ] \
    || ! as_jmng_user test -f "${JMNG_DATA_DIR}/config.toml"; then
    fail "The JoinMarket-NG data directory, config.toml or service helper is not set up."
  fi
  [ -x "${JMNG_VENV}/bin/python" ] || fail "JoinMarket-NG is not installed."
  metadata=$(as_jmng_user "${JMNG_VENV}/bin/python" -I - <<'EOF'
import json
from importlib.metadata import PackageNotFoundError, distribution

try:
    dist = distribution("jmcore")
    direct_url = json.loads(dist.read_text("direct_url.json") or "{}")
except (PackageNotFoundError, OSError, UnicodeError, ValueError):
    raise SystemExit(1)
vcs_info = direct_url.get("vcs_info") if isinstance(direct_url, dict) else None
commit = vcs_info.get("commit_id", "") if isinstance(vcs_info, dict) else ""
print(dist.version, commit)
EOF
  ) || fail "Could not read the installed JoinMarket-NG release."
  read -r JMNG_VERSION JMNG_COMMIT <<<"${metadata}"
  if ! [[ "${JMNG_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || ! [[ "${JMNG_COMMIT}" =~ ^[0-9a-f]{40}$ ]]; then
    fail "JoinMarket-NG '${JMNG_VERSION}' is no signed release with a source commit. jam2 runs only on those."
  fi
  if [ "$(printf '%s\n' "${JMNG_MIN_VERSION}" "${JMNG_VERSION}" | sort -V | head -n 1)" != "${JMNG_MIN_VERSION}" ]; then
    fail "jam2 needs JoinMarket-NG ${JMNG_MIN_VERSION} or newer. Update JoinMarket-NG first."
  fi
  echo "# Verifying the signatures of JoinMarket-NG ${JMNG_VERSION} again ..."
  if ! verified=$("${JMNG_SCRIPT}" verify-release "${JMNG_VERSION}" 2>&1); then
    printf '%s\n' "${verified}"
    fail "JoinMarket-NG release verification failed."
  fi
  verified=$(awk '$1 == "#" && $2 == "Verified" && $3 == "commit:" { commit = $4 } END { print commit }' <<<"${verified}")
  if [ "${verified}" != "${JMNG_COMMIT}" ]; then
    fail "JoinMarket-NG ${JMNG_COMMIT} is not the signed commit of ${JMNG_VERSION} (${verified:-none})."
  fi
  echo "# JoinMarket-NG ${JMNG_VERSION} verified at commit ${JMNG_COMMIT}."
}

# Build tools for the JoinMarket-NG packages, pinned by hash (setuptools and wheel as in upstream's Docker images).
build_tools_requirements() {
  cat <<'EOF'
setuptools==84.0.0 \
    --hash=sha256:51a52592b3b99e102b609654876bd65f19f999935166d1352678931132b0c670
wheel==0.48.0 \
    --hash=sha256:3217dcc807155e45db462d7ef2431f5ddda0d7273b700d05a67b271ceb1287ab
packaging==26.4 \
    --hash=sha256:81383611a09c1bc0b08b76e0fd5829d7c6824c65b27a6aee339da133f4233ea2
setuptools-scm==9.2.2 \
    --hash=sha256:30e8f84d2ab1ba7cb0e653429b179395d0c33775d54807fc5f1dd6671801aef7
EOF
}

# Hands a finished build to root: no hardlinks, symlinks only inside the build or to the system Python,
# then root-owned and writable by nobody else.
seal_dir() {
  local dir="$1" link
  while IFS= read -r -d '' link; do
    case "$(readlink "${link}")" in
      /usr/bin/python3 | /usr/bin/python3.[0-9] | /usr/bin/python3.[0-9][0-9]) ;;
      # a relative target without '..' stays in the build or reaches the system Python through another link
      /* | .. | ../* | */.. | */../*)
        echo "# FAIL: ${link} may point outside the build."
        return 1
        ;;
    esac
  done < <(find "${dir}" -type l -print0)
  if [ -n "$(find "${dir}" -type f -links +1 -print -quit)" ]; then
    echo "# FAIL: ${dir} contains hardlinked files."
    return 1
  fi
  chown -R --no-dereference root:root "${dir}" || return 1
  chmod -R u+rwX,go+rX,go-w "${dir}" || return 1
  if [ -n "$(find "${dir}" ! -user root -print -quit)" ] || [ -n "$(find "${dir}" -perm /022 ! -type l -print -quit)" ]; then
    echo "# FAIL: ${dir} is not sealed."
    return 1
  fi
}

# Points LINK atomically to TARGET.
activate_link() {
  ln -sfn "$2" "$1.new" && mv -T -f "$1.new" "$1"
}

# Builds the verified JoinMarket-NG release into a sealed venv and switches the backend to it, unless it is active.
update_backend() {
  local src="${BUILD_HOME}/joinmarket-ng" target component requirements=() pip
  if [ "$(active_build backend)" = "${JMNG_VERSION}-${JMNG_COMMIT}" ] && [ -x "${BACKEND_LINK}/bin/jmwalletd" ]; then
    echo "# Backend already at JoinMarket-NG ${JMNG_VERSION}."
    return 0
  fi
  reset_build_user || return 1

  echo "# Fetching JoinMarket-NG ${JMNG_VERSION} at ${JMNG_COMMIT} ..."
  if ! as_build_user git init --quiet "${src}" \
    || ! as_build_user git -C "${src}" fetch --quiet --depth 1 --no-tags "${JMNG_REPO}.git" "${JMNG_COMMIT}" \
    || ! as_build_user git -C "${src}" -c advice.detachedHead=false checkout --quiet --detach FETCH_HEAD \
    || [ "$(as_build_user git -C "${src}" rev-parse HEAD)" != "${JMNG_COMMIT}" ]; then
    echo "# FAIL: Could not fetch JoinMarket-NG ${JMNG_COMMIT}."
    return 1
  fi
  for component in "${BACKEND_COMPONENTS[@]}"; do
    if ! grep -q -- '--hash=sha256:' "${src}/${component}/requirements.txt" 2>/dev/null; then
      echo "# FAIL: ${component}/requirements.txt is missing or not hash-pinned."
      return 1
    fi
    requirements+=(-r "${src}/${component}/requirements.txt")
  done
  build_tools_requirements | as_build_user tee "${BUILD_HOME}/build-tools.txt" >/dev/null || return 1

  echo "# Building the backend venv with hash-pinned packages (this takes a while) ..."
  target="${INSTALL_ROOT}/backend-${JMNG_VERSION}-${JMNG_COMMIT}-$(date +%s)"
  pip=(env PIP_CONFIG_FILE=/dev/null PIP_DISABLE_PIP_VERSION_CHECK=1 PIP_NO_INPUT=1 PIP_NO_CACHE_DIR=1
    PYTHONNOUSERSITE=1 "${target}/bin/python" -I -m pip)
  if ! mkdir -m 0755 "${target}" || ! chown "${BUILD_USER}:${BUILD_USER}" "${target}" \
    || ! as_build_user /usr/bin/python3 -m venv "${target}" \
    || ! as_build_user "${pip[@]}" install --quiet --require-hashes --only-binary :all: -r "${BUILD_HOME}/build-tools.txt" \
    || ! as_build_user "${pip[@]}" install --quiet --require-hashes "${requirements[@]}" \
    || ! as_build_user "${pip[@]}" install --quiet --no-index --no-deps --no-build-isolation \
      "${BACKEND_COMPONENTS[@]/#/${src}/}" \
    || ! as_build_user "${pip[@]}" check; then
    echo "# FAIL: Could not build the backend venv."
    return 1
  fi
  # precompiled, so the read-only venv never writes bytecode
  as_build_user "${target}/bin/python" -I -m compileall -q "${target}/lib" >/dev/null
  # root-owned first, so no setuid leftover of the build can add entries next to the metadata
  if ! stop_build_user || ! chown root:root "${target}" || ! chmod 0755 "${target}"; then
    return 1
  fi
  # the runtime metadata for Jam switches with the backend; rm -f first, so root never writes through a planted link
  rm -f "${target}/jam2-features.json" "${target}/jam2-info.json"
  if ! printf '{"features":{"logs":true}}\n' > "${target}/jam2-features.json" \
    || ! printf '{"backend":{"name":"joinmarket-ng","version":"%s"}}\n' "${JMNG_VERSION}" > "${target}/jam2-info.json" \
    || ! seal_dir "${target}"; then
    return 1
  fi
  # importing runs package code, so only as the build user, which cannot reach the wallets
  if [ ! -x "${target}/bin/jmwalletd" ] || ! as_build_user env PYTHONDONTWRITEBYTECODE=1 \
    "${target}/bin/python" -I -c 'import jmwalletd.app, orderbook_watcher.main' >/dev/null; then
    echo "# FAIL: The backend does not import."
    return 1
  fi
  reset_build_user && activate_link "${BACKEND_LINK}" "${target}"
}

# Checks the Jam checkout in the build home: its tag is signed by the pinned key and points to the pinned commit,
# which is checked out. The throwaway keyring holds only the pinned key, so any valid signature is by that key.
verify_jam_tag() {
  local repo="${BUILD_HOME}/jam" gnupg="${BUILD_HOME}/gnupg"
  as_build_user mkdir -m 0700 "${gnupg}" \
    && as_build_user env GNUPGHOME="${gnupg}" gpg --batch --quiet --import <"${GITHUB_SIGN_KEYRING}" \
    && as_build_user env GNUPGHOME="${gnupg}" git -C "${repo}" verify-tag "refs/tags/${GITHUB_TAG}" >/dev/null 2>&1 \
    && [ "$(as_build_user git -C "${repo}" rev-parse "refs/tags/${GITHUB_TAG}^{commit}")" = "${GITHUB_COMMIT}" ] \
    && [ "$(as_build_user git -C "${repo}" rev-parse HEAD)" = "${GITHUB_COMMIT}" ]
}

# Builds the pinned Jam release into a sealed directory and switches the UI to it, unless it is active.
update_webui() {
  local repo="${BUILD_HOME}/jam" target
  if [ "$(active_build webui)" = "${VERSION}" ] && [ -f "${WEBUI_LINK}/index.html" ]; then
    echo "# UI already at Jam ${VERSION}."
    return 0
  fi
  reset_build_user || return 1

  echo "# Downloading Node.js ${NODE_VERSION} for the build ..."
  if ! as_build_user curl --fail --silent --show-error --location --proto '=https' --tlsv1.2 \
      --output "${BUILD_HOME}/node.tar.xz" "https://nodejs.org/dist/${NODE_VERSION}/node-${NODE_VERSION}-linux-${NODE_ARCH}.tar.xz" \
    || ! echo "${NODE_SHA256}  ${BUILD_HOME}/node.tar.xz" | sha256sum --check --strict --quiet \
    || ! as_build_user mkdir "${BUILD_HOME}/node" \
    || ! as_build_user tar --extract --xz --file "${BUILD_HOME}/node.tar.xz" --directory "${BUILD_HOME}/node" \
      --strip-components=1 --no-same-owner; then
    echo "# FAIL: Could not get Node.js ${NODE_VERSION} with the pinned SHA-256."
    return 1
  fi

  echo "# Fetching Jam ${GITHUB_TAG} and checking its signature ..."
  if ! as_build_user git -c advice.detachedHead=false clone --quiet --depth 1 --branch "${GITHUB_TAG}" \
      "${GITHUB_REPO}.git" "${repo}" || ! verify_jam_tag; then
    echo "# FAIL: Jam ${GITHUB_TAG} is not signed by ${GITHUB_SIGN_FINGERPRINT} at ${GITHUB_COMMIT}."
    return 1
  fi

  echo "# Building Jam ${VERSION} (npm ci from the lockfile, install scripts disabled) ..."
  if ! as_build_user env PATH="${BUILD_HOME}/node/bin:/usr/bin:/bin" npm_config_ignore_scripts=true \
    npm_config_audit=false npm_config_fund=false npm_config_update_notifier=false \
    /bin/bash -c 'cd "$1" && npm ci --ignore-scripts && npm run build' jam2-build "${repo}"; then
    echo "# FAIL: The Jam build failed."
    return 1
  fi

  # the build user copies its own output, root only takes it over once nothing of it runs
  target="${INSTALL_ROOT}/webui-${VERSION}-$(date +%s)"
  if ! mkdir -m 0755 "${target}" || ! chown "${BUILD_USER}:${BUILD_USER}" "${target}" \
    || ! as_build_user cp -R "${repo}/dist/." "${target}/" || ! reset_build_user; then
    echo "# FAIL: Could not copy the Jam build."
    return 1
  fi
  # only plain files and directories are published
  if [ ! -f "${target}/index.html" ] || [ -n "$(find "${target}" ! -type f ! -type d -print -quit)" ]; then
    echo "# FAIL: The Jam build has no index.html or contains links or special files."
    return 1
  fi
  seal_dir "${target}" && activate_link "${WEBUI_LINK}" "${target}"
}

# Basic auth for the UI with Password B (the Bitcoin RPC password), which reaches openssl only on stdin.
refresh_basic_auth() {
  local hash
  hash=$(sed -n 's/^rpcpassword=\(..*\)$/\1/p' /mnt/hdd/app-data/bitcoin/bitcoin.conf 2>/dev/null | head -n 1 \
    | openssl passwd -6 -stdin)
  if [[ "${hash}" != '$6$'* ]]; then
    echo "# FAIL: Password B is not available."
    return 1
  fi
  (umask 0027 && printf 'admin:%s\n' "${hash}" > "${HTPASSWD_FILE}.new") \
    && chown root:www-data "${HTPASSWD_FILE}.new" && mv -f "${HTPASSWD_FILE}.new" "${HTPASSWD_FILE}"
}

# Writes the unit of the jam2 service NAME with DESCRIPTION, more units to want and its own service lines.
write_unit() {
  cat > "/etc/systemd/system/$1.service" <<EOF
# jam2: $2 for the Jam web UI
# Managed by /home/admin/config.scripts/bonus.jam2.sh - do not edit.

[Unit]
Description=jam2 $2
Wants=${bitcoind_service}.service tor.service$3
After=${bitcoind_service}.service tor.service
StartLimitIntervalSec=0

[Service]
Type=simple
User=${JMNG_USER}
Group=${JMNG_USER}
WorkingDirectory=/home/${JMNG_USER}
Environment="PATH=${BACKEND_LINK}/bin:/usr/bin:/bin"
Environment="PYTHONDONTWRITEBYTECODE=1"
Environment="PYTHONNOUSERSITE=1"
$4
# refreshes the root-owned Bitcoin RPC cookie (fixed JoinMarket-NG helper)
ExecStartPre=+${JMNG_HELPER} prepare
Restart=on-failure
RestartSec=30
TimeoutStopSec=60

# Sandbox: no privileges, read-only system, writes only to the JoinMarket-NG
# data directory, network only to localhost (all else goes through Tor).
NoNewPrivileges=true
CapabilityBoundingSet=
AmbientCapabilities=
PrivateTmp=true
PrivateDevices=true
ProtectSystem=strict
ProtectHome=tmpfs
BindReadOnlyPaths=/home/${JMNG_USER}
ReadWritePaths=${JMNG_DATA_DIR}
ReadWritePaths=$(readlink -f "${JMNG_DATA_DIR}")
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectKernelLogs=true
ProtectControlGroups=true
ProtectClock=true
ProtectHostname=true
ProtectProc=invisible
ProcSubset=pid
RestrictSUIDSGID=true
RestrictRealtime=true
RestrictNamespaces=true
LockPersonality=true
SystemCallArchitectures=native
SystemCallFilter=@system-service
SystemCallFilter=~@privileged
SystemCallErrorNumber=EPERM
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6
IPAddressDeny=any
IPAddressAllow=localhost
UMask=0077
LimitCORE=0

[Install]
WantedBy=multi-user.target
EOF
}

install_units() {
  write_unit "${API_SERVICE}" "JoinMarket-NG wallet daemon (jmwalletd)" " ${OBWATCH_SERVICE}.service" \
    "Environment=\"OBWATCH_URL=http://127.0.0.1:${PORT_OBWATCH}\"
ExecStart=${BACKEND_LINK}/bin/jmwalletd --host 127.0.0.1 --port ${PORT_API}" \
    && write_unit "${OBWATCH_SERVICE}" "JoinMarket-NG orderbook watcher" "" \
      "Environment=\"ORDERBOOK_WATCHER__HTTP_HOST=127.0.0.1\"
Environment=\"ORDERBOOK_WATCHER__HTTP_PORT=${PORT_OBWATCH}\"
ExecStart=${BACKEND_LINK}/bin/python -I -m orderbook_watcher.main" \
    && systemctl daemon-reload \
    && systemctl enable "${OBWATCH_SERVICE}" "${API_SERVICE}"
}

# Restarts both services and waits until both answer 200 (session without a token, health), since systemd reports a start early.
restart_services() {
  local deadline api obwatch
  systemctl restart "${OBWATCH_SERVICE}" "${API_SERVICE}" || return 1
  deadline=$((SECONDS + START_TIMEOUT))
  while [ "${SECONDS}" -lt "${deadline}" ]; do
    if systemctl is-active --quiet "${API_SERVICE}" && systemctl is-active --quiet "${OBWATCH_SERVICE}"; then
      api=$(curl --insecure --silent --output /dev/null --write-out '%{http_code}' --max-time 5 \
        "https://127.0.0.1:${PORT_API}/api/v1/session")
      obwatch=$(curl --silent --output /dev/null --write-out '%{http_code}' --max-time 5 \
        "http://127.0.0.1:${PORT_OBWATCH}/health")
      if [ "${api}" = "200" ] && [ "${obwatch}" = "200" ]; then
        return 0
      fi
    fi
    sleep 3
  done
  echo "# The jam2 services do not answer. See: sudo journalctl -u ${API_SERVICE} -u ${OBWATCH_SERVICE}"
  return 1
}

# Restarts the services on the new backend; if they do not answer, switches back to PREVIOUS and fails.
start_new_backend() {
  local previous="$1"
  if restart_services; then
    return 0
  fi
  # the failed build is removed at exit
  echo "# Switching back to the previous backend ${previous} ..."
  if [ ! -d "${previous}" ] || ! activate_link "${BACKEND_LINK}" "${previous}" || ! restart_services; then
    echo "# WARNING: The previous backend does not start either."
  fi
  return 1
}

install_nginx_config() {
  local file
  for file in "${NGINX_SNIPPETS[@]}"; do
    install -o root -g root -m 0644 "${NGINX_ASSETS}/snippets/${file}" "/etc/nginx/snippets/${file}" || return 1
  done
  for file in "${NGINX_SITES[@]}"; do
    if ! install -o root -g root -m 0644 "${NGINX_ASSETS}/sites-available/${file}" "/etc/nginx/sites-available/${file}" \
      || ! ln -sf "/etc/nginx/sites-available/${file}" "/etc/nginx/sites-enabled/${file}"; then
      return 1
    fi
  done
  nginx -t && systemctl reload nginx
}

remove_nginx_config() {
  local file
  for file in "${NGINX_SITES[@]}"; do
    rm -f "/etc/nginx/sites-enabled/${file}" "/etc/nginx/sites-available/${file}"
  done
  for file in "${NGINX_SNIPPETS[@]}"; do
    rm -f "/etc/nginx/snippets/${file}"
  done
  rm -f "${HTPASSWD_FILE}" "${HTPASSWD_FILE}.new"
}

#########################
# INFO
#########################

# check if app is already installed
isInstalled=$(test -f "/etc/systemd/system/${API_SERVICE}.service" && echo 1 || echo 0)

# check if service is running
isRunning=$(systemctl is-active --quiet "${API_SERVICE}" 2>/dev/null && echo 1 || echo 0)

if [ "${isInstalled}" = "1" ]; then
  # gather address info (whats needed to call the app)
  localIP=$(hostname -I 2>/dev/null | awk '{print $1}')
  toraddress=$(sudo cat "/mnt/hdd/app-data/tor/${APPID}/hostname" 2>/dev/null)
  fingerprint=$(openssl x509 -in /mnt/hdd/app-data/nginx/tls.cert -fingerprint -noout 2>/dev/null | cut -d"=" -f2)
  uiVersion=$(active_build webui)
  # VERSION-COMMIT
  backendRelease=$(active_build backend)
fi

# output all status information as a key=value list
if [ "$1" = "status" ]; then
  echo "appID='${APPID}'"
  echo "version='${VERSION}'"
  echo "githubRepo='${GITHUB_REPO}'"
  echo "githubVersion='${GITHUB_TAG}'"
  echo "installed='${isInstalled}'"
  echo "isRunning='${isRunning}'"
  if [ "${isInstalled}" = "1" ]; then
    echo "uiVersion='${uiVersion}'"
    echo "backendVersion='${backendRelease%-*}'"
    echo "backendCommit='${backendRelease##*-}'"
    echo "localIP='${localIP}'"
    echo "httpsPort='${PORT_SSL}'"
    echo "httpsForced='1'"
    echo "httpsSelfsigned='1'"
    echo "authMethod='password_b'"
    echo "toraddress='${toraddress}'"
    echo "fingerprint='${fingerprint}'"
  fi
  exit 0
fi

##########################
# MENU
#########################

if [ "$1" = "menu" ]; then
  if [ "${isInstalled}" != "1" ]; then
    echo "# jam2 is not installed."
    exit 0
  fi

  dialogTitle=" jam2 (Jam v2 on JoinMarket-NG) "
  dialogText="Open in your local web browser & accept the self-signed cert:
https://${localIP}:${PORT_SSL}\n
with Fingerprint:
${fingerprint}\n
Login: user 'admin' with Password B, then your wallet password.
Jam ${uiVersion} is BETA software, on JoinMarket-NG ${backendRelease%-*}.
Do not run Jam's Earn (maker) and the JoinMarket-NG maker service
on the same wallet at the same time.\n
"
  # add tor info (if available)
  if [ "${toraddress}" != "" ]; then
    sudo /home/admin/config.scripts/blitz.display.sh qr "${toraddress}"
    dialogText="${dialogText}Hidden Service address for Tor Browser (QRcode on LCD):\n${toraddress}"
  fi
  whiptail --title "${dialogTitle}" --msgbox "${dialogText}" 22 74
  if [ "${toraddress}" != "" ]; then
    sudo /home/admin/config.scripts/blitz.display.sh hide
  fi
  echo "please wait ..."
  exit 0
fi

##########################
# ON / INSTALL
##########################

if [ "$1" = "1" ] || [ "$1" = "on" ]; then

  # dont run install if already installed
  if [ "${isInstalled}" = "1" ]; then
    echo "# ${APPID} is already installed. To install it again, run 'off' first."
    exit 1
  fi
  if [ "${runBehindTor}" != "on" ]; then
    fail "jam2 needs Tor. Activate Tor in SERVICES first."
  fi
  acquire_lock
  check_platform

  echo "# Installing ${APPID} ..."

  # JoinMarket-NG is the backend: install it first when missing
  if [ "${joinmarketNG}" != "on" ] || [ ! -x "${JMNG_VENV}/bin/python" ]; then
    echo "# Installing JoinMarket-NG first ..."
    "${JMNG_SCRIPT}" on || fail "JoinMarket-NG installation failed."
  fi
  prepare_jmng

  echo "# create the build user and build backend and UI"
  prepare_build || fail "Could not set up the ${BUILD_USER} build user and ${INSTALL_ROOT}."
  update_backend || fail "Backend build failed."
  update_webui || fail "UI build failed."

  # nginx configuration, with Password B for basic auth
  echo "# setup nginx config"
  refresh_basic_auth || fail "Could not set up basic auth."
  if ! install_nginx_config; then
    remove_nginx_config
    nginx -t && systemctl reload nginx
    fail "Could not set up the jam2 nginx config."
  fi

  # the services, enabled only after nginx accepted the config
  echo "# create systemd services: ${API_SERVICE} and ${OBWATCH_SERVICE}"
  install_units || fail "Could not install the jam2 services. Remove jam2 with 'off', then try again."

  # open the port in the firewall
  echo "# updating Firewall"
  ufw allow from any to any port "${PORT_SSL}" comment 'allow jam2 HTTPS'

  # activating Tor hidden service, its listeners are loopback only
  /home/admin/config.scripts/tor.onion-service.sh "${APPID}" 80 "${PORT_TOR_CLEAR}" 443 "${PORT_TOR_SSL}"

  # mark app as installed in raspiblitz config
  /home/admin/config.scripts/blitz.conf.sh set "${APPID}" "on"

  # start app (only when blitz is ready)
  # shellcheck source=/dev/null
  source <(/home/admin/_cache.sh get state)
  if [ "${state}" = "ready" ]; then
    echo "# Starting the jam2 services"
    restart_services || fail "jam2 is installed, but its services do not answer. Remove it with 'off'."
  else
    echo "# jam2 services are enabled and start with the system."
  fi

  echo "# For the connection details run: /home/admin/config.scripts/bonus.jam2.sh menu"
  echo "result='OK'"
  exit 0
fi

##########################
# UPDATE
##########################

if [ "$1" = "update" ]; then
  if [ "${isInstalled}" != "1" ]; then
    echo "# jam2 is not installed."
    exit 0
  fi
  part="${2:-all}"
  case "${part}" in
    all|ui|backend) ;;
    *) fail "Unknown update part '${part}', use all, ui or backend." ;;
  esac
  acquire_lock
  check_platform
  prepare_build || fail "Could not set up the ${BUILD_USER} build user and ${INSTALL_ROOT}."

  if [ "${part}" != "ui" ]; then
    prepare_jmng
    # the units do not depend on the build, so they are current before the switch
    install_units || fail "Could not update the jam2 services."
    previous=$(readlink "${BACKEND_LINK}")
    update_backend || fail "Backend build failed, the active backend is unchanged."
    if [ "$(readlink "${BACKEND_LINK}")" != "${previous}" ]; then
      echo "# Restarting the jam2 services on the new backend ..."
      # shellcheck source=/dev/null
      source <(/home/admin/_cache.sh get state)
      if [ "${state}" != "ready" ]; then
        systemctl try-restart "${OBWATCH_SERVICE}" "${API_SERVICE}"
      elif ! start_new_backend "${previous}"; then
        fail "The new backend did not start."
      else
        # started, so the previous build can go at exit
        previous=""
      fi
      echo "# Backend updated to JoinMarket-NG ${JMNG_VERSION}."
    fi
  fi

  if [ "${part}" != "backend" ]; then
    update_webui || fail "UI build failed, the active UI is unchanged."
  fi

  echo "result='OK'"
  exit 0
fi

##########################
# REFRESH-AUTH
# called by blitz.passwords.sh after a Password B change, once bitcoin.conf holds the new password
##########################

if [ "$1" = "refresh-auth" ]; then
  if [ "${isInstalled}" != "1" ]; then
    echo "# jam2 is not installed."
    exit 0
  fi
  acquire_lock
  refresh_basic_auth || fail "Could not renew the jam2 basic auth."
  # both services read the Bitcoin RPC cookie at start, a jmwalletd restart locks a wallet open in Jam
  echo "# Restarting the jam2 services for the new RPC password ..."
  # shellcheck source=/dev/null
  source <(/home/admin/_cache.sh get state)
  if [ "${state}" = "ready" ]; then
    restart_services || fail "The jam2 services did not restart."
  else
    systemctl try-restart "${OBWATCH_SERVICE}" "${API_SERVICE}" || fail "Could not restart the jam2 services."
  fi
  echo "result='OK'"
  exit 0
fi

###########################################
# OFF / UNINSTALL
# wallets and config belong to JoinMarket-NG and are kept
###########################################

if [ "$1" = "0" ] || [ "$1" = "off" ]; then
  acquire_lock

  echo "# stop & remove systemd services"
  systemctl disable --now "${API_SERVICE}" "${OBWATCH_SERVICE}" 2>/dev/null
  rm -f "/etc/systemd/system/${API_SERVICE}.service" "/etc/systemd/system/${OBWATCH_SERVICE}.service"
  systemctl daemon-reload

  echo "# remove nginx config"
  remove_nginx_config
  rm -f /var/log/nginx/access_jam2.log /var/log/nginx/error_jam2.log
  if nginx -t 2>/dev/null; then
    systemctl reload nginx
  else
    echo "# WARNING: nginx config test failed after removing jam2."
  fi

  echo "# close port on firewall"
  ufw delete allow from any to any port "${PORT_SSL}" 2>/dev/null

  echo "# delete the build user and the builds"
  if id -u "${BUILD_USER}" >/dev/null 2>&1; then
    reset_build_user
    if ! userdel -r "${BUILD_USER}" 2>/dev/null && ! userdel "${BUILD_USER}"; then
      fail "Could not remove the ${BUILD_USER} build user."
    fi
  fi
  # rm -rf on a symlink removes only the link
  rm -rf --one-file-system -- "${INSTALL_ROOT}"

  echo "# removing Tor hidden service (if active)"
  if [ "${runBehindTor}" = "on" ]; then
    /home/admin/config.scripts/tor.onion-service.sh off "${APPID}"
  fi

  echo "# mark app as uninstalled in raspiblitz config"
  /home/admin/config.scripts/blitz.conf.sh set "${APPID}" "off"

  echo "# OK - jam2 is removed, the JoinMarket-NG wallets in ${JMNG_DATA_DIR} were kept."
  echo "result='OK'"
  exit 0
fi

# just a basic error message when unknown action parameter was given
echo "# FAIL - Unknown Parameter $1"
exit 1
