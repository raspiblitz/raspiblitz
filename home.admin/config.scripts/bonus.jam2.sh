#!/bin/bash
# shellcheck disable=SC2154  # runBehindTor, chain, state, ... come from raspiblitz.conf/.info

# bonus.jam2.sh
# jam2: the Jam v2 web UI on top of JoinMarket-NG
# https://github.com/joinmarket-webui/jam
# https://github.com/joinmarket-ng/joinmarket-ng
#
# jam2 shares wallets, config.toml and Bitcoin RPC access with JoinMarket-NG
# (bonus.joinmarket-ng.sh). Its jmwalletd API and orderbook watcher run as the
# 'joinmarketng' user on /mnt/hdd/app-data/joinmarket-ng, so wallets created in
# Jam show up in the jm-ng TUI and the other way round.
#
# Security model
# --------------
# - Backend code comes only from the commit of the installed JoinMarket-NG
#   release, after its release signatures are verified again with
#   'bonus.joinmarket-ng.sh verify-release'. Every third-party Python package
#   is installed with --require-hashes from upstream's hash-pinned
#   requirements. The build tools are pinned by hash in this script, and the
#   JoinMarket-NG packages build offline (--no-index --no-build-isolation).
#   (pip cannot hash-check the build backends of the few dependencies that
#   ship only as source, as in the upstream Docker build.)
# - The Jam UI is built only from a release tag with a valid signature by the
#   pinned key in jam2-trusted-keys.asc. The pinned version must also resolve
#   to the pinned commit. The Node.js build toolchain is pinned by SHA-256, and
#   npm installs from the lockfile with install scripts disabled.
# - Nothing downloaded is built or run as root. Builds run as the locked 'jam2'
#   system user, which runs no service. Build results are copied to root-owned
#   read-only directories under /opt/jam2 and switched in atomically.
# - systemd sandboxes the services: no privileges, a read-only system, write
#   access only to the JoinMarket-NG data directory, and network access only
#   to localhost (Bitcoin Core RPC, Tor SOCKS and control port, each other).
#   All other traffic has to go through Tor.
# - nginx serves the UI to the LAN over HTTPS only and to Tor through
#   loopback-only listeners, behind HTTP basic auth with Password B.

APPID="jam2"
CONFIGKEY="jam2"
BUILD_USER="jam2"
BUILD_HOME="/home/${BUILD_USER}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# JoinMarket-NG integration (see bonus.joinmarket-ng.sh)
JMNG_USER="joinmarketng"
JMNG_SCRIPT="/home/admin/config.scripts/bonus.joinmarket-ng.sh"
JMNG_VENV="/home/${JMNG_USER}/venv"
JMNG_DATA_DIR="/mnt/hdd/app-data/joinmarket-ng"
JMNG_HOME_DATA_LINK="/home/${JMNG_USER}/.joinmarket-ng"
JMNG_SERVICE_HELPER="/usr/local/sbin/raspiblitz-joinmarket-ng-service"
JMNG_REPO="https://github.com/joinmarket-ng/joinmarket-ng"
# Jam v2.0.0-beta.4 requires JoinMarket-NG 0.40.0 or newer.
JMNG_MIN_VERSION="0.40.0"
BACKEND_COMPONENTS=(jmcore jmwallet maker taker tumbler orderbook_watcher jmwalletd)

# Jam UI
JAM_REPO="https://github.com/joinmarket-webui/jam"
JAM_VERSION="v2.0.0-beta.4"
JAM_COMMIT="7dbd701001607d87c0ea25f503f9ca22f8ec37c6"
# theborakompanioni, the Jam release signer
JAM_SIGNER_FINGERPRINT="355022257551EAB126D75616E8070AF0053AAC0D"
JAM_TRUSTED_KEYRING="${SCRIPT_DIR}/jam2-trusted-keys.asc"

# Node.js toolchain, used only to build the UI. Jam v2 needs Node.js >= 26.3,
# the shared RaspiBlitz Node.js (bonus.nodejs.sh) stays untouched.
# Hashes from https://nodejs.org/dist/v26.7.0/SHASUMS256.txt
NODE_VERSION="v26.7.0"
NODE_SHA256_ARM64="afc7a004018485092ac8985b817b0d5684472bd9472e0b57d2ab88737e50090d"
NODE_SHA256_X64="982aa24dd8be4c889c6a8ab337ddff3b0896645b20f4239356e80552c16277ee"

# Install layout: root-owned, read-only code. The links point to the active
# build directory and are switched atomically.
INSTALL_ROOT="/opt/jam2"
WEBUI_LINK="${INSTALL_ROOT}/webui"
BACKEND_LINK="${INSTALL_ROOT}/backend"
META_DIR="${INSTALL_ROOT}/meta"

# Ports (the legacy Jam uses 7500-7503, 28183, 28283 and 62601)
API_PORT=28185
OBWATCH_PORT=62611
HTTPS_PORT=7511
TOR_HTTP_PORT=7512
TOR_HTTPS_PORT=7513

API_SERVICE="jam2-api"
OBWATCH_SERVICE="jam2-obwatch"
NGINX_ASSETS="/home/admin/assets/nginx"
NGINX_SITES=(jam2_ssl.conf jam2_tor.conf jam2_tor_ssl.conf)
NGINX_SNIPPETS=(jam2-locations.conf jam2-security-headers.conf)
HTPASSWD_FILE="/etc/nginx/jam2.htpasswd"
BASIC_AUTH_USER="admin"
BITCOIN_CONFIG="/mnt/hdd/app-data/bitcoin/bitcoin.conf"
RASPIBLITZ_INFO="/home/admin/raspiblitz.info"
RASPIBLITZ_CONF="/mnt/hdd/app-data/raspiblitz.conf"
# Root-only directory: a lock file in the world-writable /run/lock could be pre-created by any user.
LOCK_FILE="/run/jam2.lock"
# Seconds the services get to answer after a restart
START_TIMEOUT=180
# 3 GiB free on /opt and /home for the build
MIN_FREE_KB=$((3 * 1024 * 1024))

# Build tools for the JoinMarket-NG packages, pinned by hash. setuptools and
# wheel match the versions upstream uses for its Docker images.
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

# command info
if [ $# -eq 0 ] || [ "$1" = "-h" ] || [ "$1" = "-help" ]; then
  echo "config script to switch jam2 (Jam v2 on JoinMarket-NG) on or off"
  echo "bonus.jam2.sh [on|off|status|menu]"
  echo "bonus.jam2.sh update [all|ui|backend] [TAG]"
  echo "  ui:      rebuild the UI from the pinned ${JAM_VERSION} or a signed TAG"
  echo "  backend: follow the installed JoinMarket-NG release"
  echo "bonus.jam2.sh refresh-auth -> renew web access after a Password B change"
  exit 1
fi

# Mutating actions run as root. The admin user is re-executed through sudo.
case "$1" in
  1|on|0|off|uninstall|update|refresh-auth)
    if [ "${EUID}" -ne 0 ]; then
      if [ "$(id -un)" = "admin" ]; then
        exec sudo "$0" "$@"
      fi
      echo "# FAIL: '$1' must run as root or admin."
      exit 1
    fi
    ;;
esac

# shellcheck source=/dev/null
source "${RASPIBLITZ_INFO}" 2>/dev/null
# shellcheck source=/dev/null
source "${RASPIBLITZ_CONF}" 2>/dev/null

if [ "${chain}" = "test" ]; then
  bitcoind_service="tbitcoind"
elif [ "${chain}" = "sig" ]; then
  bitcoind_service="sbitcoind"
else
  bitcoind_service="bitcoind"
fi

isInstalled=$(test -f "/etc/systemd/system/${API_SERVICE}.service" && echo 1 || echo 0)
localip=$(hostname -I 2>/dev/null | awk '{print $1}')

##########################
# helpers
##########################

# Build directories and staged install directories that must not survive a
# failed run. Activated directories are removed from PENDING_DIRS.
WORKDIRS=()
PENDING_DIRS=()
cleanup() {
  local dir
  reset_build_user_state
  for dir in "${WORKDIRS[@]}" "${PENDING_DIRS[@]}"; do
    if [ -n "${dir}" ] && [ -d "${dir}" ] && [ ! -L "${dir}" ]; then
      rm -rf --one-file-system -- "${dir}"
    fi
  done
}

fail() {
  echo "# FAIL: $*"
  echo "result='fail'"
  exit 1
}

# Only the lock holder cleans up, so a rejected, status or menu run cannot kill a running build.
acquire_lock() {
  exec 9>"${LOCK_FILE}" || fail "Could not open ${LOCK_FILE}."
  if ! flock -n 9; then
    fail "Another jam2 operation is running."
  fi
  trap cleanup EXIT
}

version_at_least() {
  [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n 1)" = "$2" ]
}

# Run a command as the unprivileged build user with a minimal environment,
# from its home directory. Prefix with 'env VAR=value' to add variables.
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

# Removes everything a build could leave behind for later (jobs, processes, temp files, home); also runs at exit.
reset_build_user_state() {
  id -u "${BUILD_USER}" >/dev/null 2>&1 || return 0
  stop_build_user_processes || return 1
  find /tmp /var/tmp /dev/shm /run/lock /var/cache/raspiblitz -xdev -user "${BUILD_USER}" -delete 2>/dev/null
  if [ -L "${BUILD_HOME}" ]; then
    return 1
  fi
  rm -rf --one-file-system -- "${BUILD_HOME}" || return 1
  install -d -o "${BUILD_USER}" -g "${BUILD_USER}" -m 0700 "${BUILD_HOME}"
}

# Sets NEW_WORKDIR. Not called in a subshell, so cleanup sees the directory.
new_build_workdir() {
  reset_build_user_state || return 1
  NEW_WORKDIR=$(as_build_user mktemp -d "${BUILD_HOME}/build.XXXXXXXX") || return 1
  case "${NEW_WORKDIR}" in
    "${BUILD_HOME}"/build.*) ;;
    *) return 1 ;;
  esac
  WORKDIRS+=("${NEW_WORKDIR}")
}

# Removes cron and at jobs of the build user, so nothing restarts its code after a kill.
remove_build_user_jobs() {
  if command -v crontab >/dev/null 2>&1; then
    crontab -r -u "${BUILD_USER}" >/dev/null 2>&1
  fi
  rm -f "/var/spool/cron/crontabs/${BUILD_USER}"
  if [ -d /var/spool/cron/atjobs ]; then
    find /var/spool/cron/atjobs -xdev -user "${BUILD_USER}" -type f -delete 2>/dev/null
  fi
  return 0
}

# Freezes the build user's processes, removes its jobs, kills them; done only when no job and no process is left.
stop_build_user_processes() {
  local _ parent
  id -u "${BUILD_USER}" >/dev/null 2>&1 || return 0
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    # stopped processes cannot install a new job between the removal and the kill
    pkill -STOP -u "${BUILD_USER}" 2>/dev/null
    remove_build_user_jobs
    if ! pgrep -u "${BUILD_USER}" >/dev/null 2>&1; then
      return 0
    fi
    pkill -KILL -u "${BUILD_USER}" 2>/dev/null
    # a parent that stopped itself along with its child (sudo does) must run again to reap it
    for parent in $(ps -o ppid= -u "${BUILD_USER}" 2>/dev/null); do
      kill -CONT "${parent}" 2>/dev/null
    done
    sleep 1
  done
  echo "# FAIL: Processes of the ${BUILD_USER} build user do not stop."
  return 1
}

node_arch() {
  case "$(uname -m)" in
    aarch64) echo "arm64" ;;
    x86_64) echo "x64" ;;
    *) return 1 ;;
  esac
}

node_sha256() {
  case "$1" in
    arm64) echo "${NODE_SHA256_ARM64}" ;;
    x64) echo "${NODE_SHA256_X64}" ;;
    *) return 1 ;;
  esac
}

check_platform() {
  local dir available
  if ! node_arch >/dev/null; then
    fail "Unsupported architecture $(uname -m). jam2 needs aarch64 or x86_64."
  fi
  if ! /usr/bin/python3 -c 'import sys; sys.exit(sys.version_info < (3, 11))' 2>/dev/null; then
    fail "jam2 needs Python 3.11 or newer."
  fi
  for dir in /opt /home; do
    available=$(df -Pk "${dir}" 2>/dev/null | awk 'NR == 2 {print $4}')
    if [ -z "${available}" ] || [ "${available}" -lt "${MIN_FREE_KB}" ]; then
      fail "Not enough free space on ${dir} (3 GiB needed for the build)."
    fi
  done
  local tool
  for tool in curl git gpg openssl flock sha256sum nginx; do
    if ! command -v "${tool}" >/dev/null 2>&1; then
      fail "Required tool '${tool}' is missing."
    fi
  done
}

ensure_build_user() {
  if ! id -u "${BUILD_USER}" >/dev/null 2>&1; then
    echo "# Creating the ${BUILD_USER} build user"
    adduser --system --group --shell /usr/sbin/nologin \
      --home "${BUILD_HOME}" "${BUILD_USER}" || return 1
  fi
  # No password login, no shell, private home for the build area.
  usermod -L "${BUILD_USER}" || return 1
  if [ -L "${BUILD_HOME}" ] || [ ! -d "${BUILD_HOME}" ]; then
    echo "# FAIL: ${BUILD_HOME} must be a real directory."
    return 1
  fi
  chown "${BUILD_USER}:${BUILD_USER}" "${BUILD_HOME}" \
    && chmod 0700 "${BUILD_HOME}"
}

ensure_install_root() {
  local dir
  for dir in "${INSTALL_ROOT}" "${META_DIR}"; do
    if [ -L "${dir}" ] || { [ -e "${dir}" ] && [ ! -d "${dir}" ]; }; then
      echo "# FAIL: ${dir} must be a real directory."
      return 1
    fi
    install -d -o root -g root -m 0755 "${dir}" || return 1
    chown root:root "${dir}" && chmod 0755 "${dir}" || return 1
  done
}

# Create a staging directory under INSTALL_ROOT that the build user may fill.
stage_dir() {
  local dir="$1"
  case "${dir}" in
    "${INSTALL_ROOT}"/webui-*|"${INSTALL_ROOT}"/backend-*) ;;
    *) return 1 ;;
  esac
  if [ -e "${dir}" ] || [ -L "${dir}" ]; then
    return 1
  fi
  PENDING_DIRS+=("${dir}")
  install -d -o "$2" -g "$2" -m 0755 "${dir}"
}

# Fails on hardlinks and on symlinks that may leave DIR: only the system Python as absolute target, '..' only leading.
check_build_links() {
  local dir="$1" link target rest resolved
  while IFS= read -r -d '' link; do
    target=$(readlink "${link}")
    case "${target}" in
      /usr/bin/python3 | /usr/bin/python3.[0-9] | /usr/bin/python3.[0-9][0-9]) continue ;;
      /*)
        echo "# FAIL: ${link} has an absolute target."
        return 1
        ;;
    esac
    # a '..' after an in-tree symlink is applied by the kernel to that link's target, not lexically
    rest="${target}"
    while [ "${rest#../}" != "${rest}" ]; do
      rest="${rest#../}"
    done
    [ "${rest}" = ".." ] && rest="."
    case "/${rest}/" in
      */../*)
        echo "# FAIL: ${link} has '..' inside its target."
        return 1
        ;;
    esac
    resolved=$(realpath -m -s "$(dirname "${link}")/${target}")
    case "${resolved}" in
      "${dir}"/*) continue ;;
    esac
    echo "# FAIL: ${link} points outside the build."
    return 1
  done < <(find "${dir}" -type l -print0)
  if [ -n "$(find "${dir}" -type f -links +1 -print -quit)" ]; then
    echo "# FAIL: ${dir} contains hardlinked files."
    return 1
  fi
}

# Hand a finished build to root: root-owned, not writable by anyone else.
seal_dir() {
  local dir="$1"
  check_build_links "${dir}" || return 1
  chown -R --no-dereference root:root "${dir}" || return 1
  chmod -R u+rwX,go+rX,go-w "${dir}" || return 1
  if [ -n "$(find "${dir}" ! -user root -print -quit)" ] \
    || [ -n "$(find "${dir}" -perm /022 ! -type l -print -quit)" ]; then
    echo "# FAIL: ${dir} is not sealed."
    return 1
  fi
}

# Atomically point LINK to TARGET and forget TARGET as pending.
activate_link() {
  local link="$1" target="$2" temporary_link="$1.new.$$" dir remaining=()
  if [ -e "${link}" ] && [ ! -L "${link}" ]; then
    echo "# FAIL: ${link} must be a symlink."
    return 1
  fi
  ln -s "${target}" "${temporary_link}" || return 1
  if ! mv -T -f "${temporary_link}" "${link}"; then
    rm -f "${temporary_link}"
    return 1
  fi
  for dir in "${PENDING_DIRS[@]}"; do
    [ "${dir}" != "${target}" ] && remaining+=("${dir}")
  done
  PENDING_DIRS=("${remaining[@]}")
}

# Remove build directories of one kind that the link no longer points to.
prune_builds() {
  local kind="$1" link="$2" active dir
  active=$(readlink -f "${link}" 2>/dev/null)
  for dir in "${INSTALL_ROOT}/${kind}"-*; do
    [ -d "${dir}" ] || continue
    [ -L "${dir}" ] && continue
    [ "${dir}" = "${active}" ] && continue
    rm -rf --one-file-system -- "${dir}"
  done
}

active_backend_commit() {
  local target
  target=$(readlink "${BACKEND_LINK}" 2>/dev/null) || return 1
  target=$(basename "${target}")
  # backend-<commit>-<timestamp>
  if [[ "${target}" =~ ^backend-([0-9a-f]{40})-[0-9]+$ ]]; then
    echo "${BASH_REMATCH[1]}"
  else
    return 1
  fi
}

active_webui_version() {
  local target
  target=$(readlink "${WEBUI_LINK}" 2>/dev/null) || return 1
  target=$(basename "${target}")
  # webui-<version>-<timestamp>
  if [[ "${target}" =~ ^webui-(v[0-9A-Za-z.-]+)-[0-9]+$ ]]; then
    echo "${BASH_REMATCH[1]}"
  else
    return 1
  fi
}

##########################
# JoinMarket-NG release
##########################

# Reads the installed JoinMarket-NG release and verifies its signatures again.
# Sets JMNG_VERSION and JMNG_COMMIT.
resolve_jmng_release() {
  local metadata verify_output verified_commit

  JMNG_VERSION=""
  JMNG_COMMIT=""
  if [ ! -x "${JMNG_VENV}/bin/python" ]; then
    echo "# JoinMarket-NG is not installed."
    return 1
  fi
  metadata=$(as_jmng_user "${JMNG_VENV}/bin/python" -I - <<'PYEOF'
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
PYEOF
  ) || {
    echo "# Could not read the installed JoinMarket-NG release."
    return 1
  }
  read -r JMNG_VERSION JMNG_COMMIT <<<"${metadata}"

  if ! [[ "${JMNG_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "# Installed JoinMarket-NG '${JMNG_VERSION}' is not a release."
    echo "# jam2 runs only on signed JoinMarket-NG releases."
    return 1
  fi
  if ! [[ "${JMNG_COMMIT}" =~ ^[0-9a-f]{40}$ ]]; then
    echo "# Installed JoinMarket-NG has no source commit provenance."
    return 1
  fi
  if ! version_at_least "${JMNG_VERSION}" "${JMNG_MIN_VERSION}"; then
    echo "# jam2 needs JoinMarket-NG ${JMNG_MIN_VERSION} or newer, ${JMNG_VERSION} is installed."
    echo "# Update JoinMarket-NG from its menu first."
    return 1
  fi

  echo "# Verifying the signatures of JoinMarket-NG ${JMNG_VERSION} again ..."
  if ! verify_output=$("${JMNG_SCRIPT}" verify-release "${JMNG_VERSION}" 2>&1); then
    printf '%s\n' "${verify_output}"
    echo "# JoinMarket-NG release verification failed."
    return 1
  fi
  verified_commit=$(printf '%s\n' "${verify_output}" \
    | awk '$1 == "#" && $2 == "Verified" && $3 == "commit:" { commit = $4 } END { print commit }')
  if [ "${verified_commit}" != "${JMNG_COMMIT}" ]; then
    echo "# Installed JoinMarket-NG commit ${JMNG_COMMIT} is not the signed"
    echo "# commit of release ${JMNG_VERSION} (${verified_commit:-none})."
    return 1
  fi
  echo "# JoinMarket-NG ${JMNG_VERSION} verified at commit ${JMNG_COMMIT}."
}

validate_jmng_data() {
  local canonical_data canonical_link
  if [ ! -d "${JMNG_DATA_DIR}" ] || [ -L "${JMNG_DATA_DIR}" ]; then
    echo "# FAIL: ${JMNG_DATA_DIR} must be the installed JoinMarket-NG data directory."
    return 1
  fi
  canonical_data=$(readlink -f "${JMNG_DATA_DIR}") || return 1
  canonical_link=$(readlink -f "${JMNG_HOME_DATA_LINK}") || return 1
  if [ ! -L "${JMNG_HOME_DATA_LINK}" ] || [ "${canonical_link}" != "${canonical_data}" ]; then
    echo "# FAIL: ${JMNG_HOME_DATA_LINK} must link to ${JMNG_DATA_DIR}."
    return 1
  fi
  if ! as_jmng_user test -f "${JMNG_DATA_DIR}/config.toml"; then
    echo "# FAIL: JoinMarket-NG config.toml is missing."
    return 1
  fi
  if [ ! -x "${JMNG_SERVICE_HELPER}" ]; then
    echo "# FAIL: JoinMarket-NG service helper is missing."
    return 1
  fi
}

##########################
# backend build
##########################

# Builds a sealed venv with jmwalletd, the orderbook watcher and their
# JoinMarket-NG dependencies at COMMIT. Sets BUILT_BACKEND.
build_backend() {
  local commit="$1" workdir src target component
  local requirements=()

  BUILT_BACKEND=""
  new_build_workdir || return 1
  workdir="${NEW_WORKDIR}"
  src="${workdir}/joinmarket-ng"

  echo "# Fetching JoinMarket-NG source at ${commit} ..."
  if ! as_build_user git init --quiet "${src}" \
    || ! as_build_user git -C "${src}" remote add origin "${JMNG_REPO}.git" \
    || ! as_build_user git -C "${src}" fetch --quiet --depth 1 --no-tags origin "${commit}" \
    || ! as_build_user git -C "${src}" -c advice.detachedHead=false checkout --quiet --detach FETCH_HEAD; then
    echo "# FAIL: Could not fetch JoinMarket-NG commit ${commit}."
    return 1
  fi
  if [ "$(as_build_user git -C "${src}" rev-parse HEAD)" != "${commit}" ]; then
    echo "# FAIL: Fetched JoinMarket-NG source is not commit ${commit}."
    return 1
  fi

  for component in "${BACKEND_COMPONENTS[@]}"; do
    if [ ! -f "${src}/${component}/pyproject.toml" ] \
      || [ ! -f "${src}/${component}/requirements.txt" ]; then
      echo "# FAIL: ${component} is missing from JoinMarket-NG ${commit}."
      return 1
    fi
    if ! grep -q -- '--hash=sha256:' "${src}/${component}/requirements.txt"; then
      echo "# FAIL: ${component}/requirements.txt is not hash-pinned."
      return 1
    fi
    requirements+=(-r "${src}/${component}/requirements.txt")
  done
  if ! build_tools_requirements | as_build_user tee "${workdir}/build-tools.txt" >/dev/null; then
    return 1
  fi

  target="${INSTALL_ROOT}/backend-${commit}-$(date +%s)"
  stage_dir "${target}" "${BUILD_USER}" || return 1

  echo "# Creating the jam2 backend venv ..."
  if ! as_build_user /usr/bin/python3 -m venv "${target}"; then
    echo "# FAIL: Could not create the backend venv."
    return 1
  fi

  local pip_env=(env PIP_CONFIG_FILE=/dev/null PIP_DISABLE_PIP_VERSION_CHECK=1
    PIP_NO_INPUT=1 PIP_NO_CACHE_DIR=1 PYTHONNOUSERSITE=1)
  echo "# Installing hash-pinned build tools ..."
  if ! as_build_user "${pip_env[@]}" "${target}/bin/python" -I -m pip install --quiet \
    --require-hashes --only-binary :all: -r "${workdir}/build-tools.txt"; then
    echo "# FAIL: Could not install the build tools."
    return 1
  fi
  echo "# Installing hash-pinned dependencies (this takes a while) ..."
  if ! as_build_user "${pip_env[@]}" "${target}/bin/python" -I -m pip install --quiet \
    --require-hashes "${requirements[@]}"; then
    echo "# FAIL: Could not install the hash-pinned dependencies."
    return 1
  fi
  echo "# Building the JoinMarket-NG packages offline ..."
  if ! as_build_user "${pip_env[@]}" /bin/bash -c '
      cd "$1" || exit 1
      shift
      exec "$@"
    ' jam2-build "${src}" "${target}/bin/python" -I -m pip install --quiet \
      --no-index --no-deps --no-build-isolation \
      ./jmcore ./jmwallet ./maker ./taker ./tumbler ./orderbook_watcher ./jmwalletd; then
    echo "# FAIL: Could not build the JoinMarket-NG packages."
    return 1
  fi
  if ! as_build_user "${pip_env[@]}" "${target}/bin/python" -I -m pip check; then
    echo "# FAIL: The backend venv has unmet dependencies."
    return 1
  fi
  # Precompile so the read-only venv never needs to write bytecode.
  as_build_user "${target}/bin/python" -I -m compileall -q "${target}/lib" >/dev/null

  stop_build_user_processes || return 1
  seal_dir "${target}" || return 1
  if [ ! -x "${target}/bin/jmwalletd" ]; then
    echo "# FAIL: jmwalletd is missing from the backend venv."
    return 1
  fi
  # Smoke test of the sealed code as the build user: importing runs package code, which must not reach the wallets.
  if ! as_build_user env PYTHONDONTWRITEBYTECODE=1 "${target}/bin/python" -I -c \
    'import jmwalletd.app, orderbook_watcher.main' >/dev/null; then
    echo "# FAIL: The backend does not import."
    return 1
  fi
  stop_build_user_processes || return 1
  BUILT_BACKEND="${target}"
}

##########################
# UI build
##########################

# Verifies the checked-out Jam tag against the local trust root.
verify_jam_tag() {
  local workdir="$1" repo="$2" version="$3" expected_commit="$4"
  local gnupg="${workdir}/gnupg" keyring="${workdir}/jam2-trusted-keys.asc"
  local fingerprints status tag_commit head_commit

  if [ ! -r "${JAM_TRUSTED_KEYRING}" ]; then
    echo "# FAIL: Local Jam trust root ${JAM_TRUSTED_KEYRING} is missing."
    return 1
  fi
  if ! install -o "${BUILD_USER}" -g "${BUILD_USER}" -m 0644 "${JAM_TRUSTED_KEYRING}" "${keyring}" \
    || ! as_build_user install -d -m 0700 "${gnupg}" \
    || ! as_build_user env GNUPGHOME="${gnupg}" gpg --batch --quiet --import "${keyring}" 2>/dev/null; then
    echo "# FAIL: Could not import the local Jam trust root."
    return 1
  fi
  fingerprints=$(as_build_user env GNUPGHOME="${gnupg}" gpg --batch --with-colons --list-keys 2>/dev/null \
    | awk -F: '$1 == "pub" { primary = 1; next } $1 == "fpr" && primary { print $10; primary = 0 }')
  if [ "${fingerprints}" != "${JAM_SIGNER_FINGERPRINT}" ]; then
    echo "# FAIL: The local Jam trust root does not hold exactly the pinned key."
    return 1
  fi

  if [ "$(as_build_user git -C "${repo}" cat-file -t "refs/tags/${version}" 2>/dev/null)" != "tag" ]; then
    echo "# FAIL: ${version} is not an annotated (signed) tag."
    return 1
  fi
  if ! status=$(as_build_user env GNUPGHOME="${gnupg}" git -C "${repo}" verify-tag --raw "${version}" 2>&1) \
    || ! printf '%s\n' "${status}" | awk -v expected="${JAM_SIGNER_FINGERPRINT}" '
      $1 == "[GNUPG:]" && $2 == "VALIDSIG" && ($3 == expected || $NF == expected) { found = 1 }
      END { exit !found }'; then
    echo "# FAIL: Jam ${version} has no valid signature by ${JAM_SIGNER_FINGERPRINT}."
    return 1
  fi
  tag_commit=$(as_build_user git -C "${repo}" rev-parse "refs/tags/${version}^{commit}")
  head_commit=$(as_build_user git -C "${repo}" rev-parse HEAD)
  if [ -z "${tag_commit}" ] || [ "${tag_commit}" != "${head_commit}" ]; then
    echo "# FAIL: The checkout is not the signed tag ${version}."
    return 1
  fi
  if [ -n "${expected_commit}" ] && [ "${tag_commit}" != "${expected_commit}" ]; then
    echo "# FAIL: Jam ${version} resolves to ${tag_commit}, pinned is ${expected_commit}."
    return 1
  fi
  echo "# Jam ${version} signature OK (${JAM_SIGNER_FINGERPRINT}), commit ${tag_commit}."
}

# Builds the Jam UI at VERSION into a sealed directory. Sets BUILT_WEBUI.
build_webui() {
  local version="$1" expected_commit="$2"
  local workdir arch sha256 repo dist target package_version

  BUILT_WEBUI=""
  arch=$(node_arch) || return 1
  sha256=$(node_sha256 "${arch}") || return 1
  new_build_workdir || return 1
  workdir="${NEW_WORKDIR}"
  repo="${workdir}/jam"

  echo "# Downloading Node.js ${NODE_VERSION} for the build ..."
  if ! as_build_user curl --fail --silent --show-error --location \
    --proto '=https' --tlsv1.2 --output "${workdir}/node.tar.xz" \
    "https://nodejs.org/dist/${NODE_VERSION}/node-${NODE_VERSION}-linux-${arch}.tar.xz"; then
    echo "# FAIL: Could not download Node.js ${NODE_VERSION}."
    return 1
  fi
  if ! echo "${sha256}  ${workdir}/node.tar.xz" | sha256sum --check --strict --quiet; then
    echo "# FAIL: Node.js ${NODE_VERSION} does not match the pinned SHA-256."
    return 1
  fi
  if ! as_build_user mkdir "${workdir}/node" \
    || ! as_build_user tar --extract --xz --file "${workdir}/node.tar.xz" \
      --directory "${workdir}/node" --strip-components=1 --no-same-owner; then
    echo "# FAIL: Could not unpack Node.js."
    return 1
  fi

  echo "# Fetching Jam ${version} ..."
  if ! as_build_user git -c advice.detachedHead=false clone --quiet --depth 1 \
    --branch "${version}" "${JAM_REPO}.git" "${repo}"; then
    echo "# FAIL: Could not fetch Jam ${version}."
    return 1
  fi
  verify_jam_tag "${workdir}" "${repo}" "${version}" "${expected_commit}" || return 1

  if [ ! -f "${repo}/package-lock.json" ]; then
    echo "# FAIL: Jam ${version} has no package-lock.json."
    return 1
  fi
  package_version=$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["version"])' \
    "${repo}/package.json" 2>/dev/null)
  if [ "v${package_version}" != "${version}" ]; then
    echo "# FAIL: package.json version '${package_version}' does not match ${version}."
    return 1
  fi

  echo "# Building Jam ${version} (npm ci from the lockfile, install scripts disabled) ..."
  if ! as_build_user env PATH="${workdir}/node/bin:/usr/bin:/bin" \
    npm_config_cache="${workdir}/npm-cache" \
    npm_config_userconfig="${workdir}/npmrc" \
    npm_config_ignore_scripts=true \
    npm_config_audit=false \
    npm_config_fund=false \
    npm_config_update_notifier=false \
    /bin/bash -c 'cd "$1" && npm ci --ignore-scripts && npm run build' jam2-build "${repo}"; then
    echo "# FAIL: The Jam build failed."
    return 1
  fi

  stop_build_user_processes || return 1
  dist="${repo}/dist"
  if [ ! -f "${dist}/index.html" ]; then
    echo "# FAIL: The Jam build has no index.html."
    return 1
  fi
  # Only plain files and directories may be published.
  if [ -n "$(find "${dist}" ! -type f ! -type d -print -quit)" ]; then
    echo "# FAIL: The Jam build contains links or special files."
    return 1
  fi

  target="${INSTALL_ROOT}/webui-${version}-$(date +%s)"
  stage_dir "${target}" root || return 1
  if ! cp -R --no-preserve=all "${dist}/." "${target}/"; then
    echo "# FAIL: Could not copy the Jam build."
    return 1
  fi
  # Check the copy itself too, not only the source.
  if [ -n "$(find "${target}" ! -type f ! -type d -print -quit)" ]; then
    echo "# FAIL: The copied Jam build contains links or special files."
    return 1
  fi
  if ! find "${target}" -type d -exec chmod 0755 {} + \
    || ! find "${target}" -type f -exec chmod 0644 {} + \
    || ! seal_dir "${target}"; then
    return 1
  fi
  BUILT_WEBUI="${target}"
}

##########################
# metadata, auth, services
##########################

write_root_file() {
  local destination="$1" owner="$2" mode="$3" temporary
  temporary=$(mktemp "${destination}.XXXXXX") || return 1
  if ! cat > "${temporary}" \
    || ! chown "${owner}" "${temporary}" \
    || ! chmod "${mode}" "${temporary}" \
    || ! mv -f "${temporary}" "${destination}"; then
    rm -f "${temporary}"
    return 1
  fi
}

write_metadata() {
  local version="$1" commit="$2"
  [[ "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  [[ "${commit}" =~ ^[0-9a-f]{40}$ ]] || return 1
  printf '{"features":{"logs":true}}\n' \
    | write_root_file "${META_DIR}/features.json" root:root 0644 \
    && printf '{"backend":{"name":"joinmarket-ng","version":"%s"}}\n' "${version}" \
      | write_root_file "${META_DIR}/info.json" root:root 0644 \
    && printf '%s %s\n' "${version}" "${commit}" \
      | write_root_file "${META_DIR}/backend.release" root:root 0644
}

# HTTP basic auth for the UI with Password B (the Bitcoin RPC password). The
# password reaches openssl on stdin, never on a command line.
refresh_basic_auth() {
  local password hash
  password=$(grep -m1 '^rpcpassword=' "${BITCOIN_CONFIG}" 2>/dev/null | cut -d '=' -f 2-)
  if [ -z "${password}" ]; then
    echo "# FAIL: Password B is not available."
    return 1
  fi
  hash=$(printf '%s\n' "${password}" | openssl passwd -6 -stdin)
  unset password
  if [[ "${hash}" != '$6$'* ]]; then
    echo "# FAIL: Could not hash Password B."
    return 1
  fi
  printf '%s:%s\n' "${BASIC_AUTH_USER}" "${hash}" \
    | write_root_file "${HTPASSWD_FILE}" root:www-data 0640
}

data_dir_real() {
  readlink -f "${JMNG_DATA_DIR}"
}

# Sandbox shared by both services.
service_hardening() {
  local data_real
  data_real=$(data_dir_real)
  cat <<EOF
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
ReadWritePaths=${data_real}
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
EOF
}

api_unit_contents() {
  cat <<EOF
# jam2: JoinMarket-NG wallet daemon (jmwalletd) for the Jam web UI
# Managed by /home/admin/config.scripts/bonus.jam2.sh - do not edit.

[Unit]
Description=jam2 JoinMarket-NG wallet daemon (jmwalletd)
Wants=${bitcoind_service}.service tor.service ${OBWATCH_SERVICE}.service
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
Environment="OBWATCH_URL=http://127.0.0.1:${OBWATCH_PORT}"
# Refresh the root-owned Bitcoin RPC cookie (fixed JoinMarket-NG helper).
ExecStartPre=+${JMNG_SERVICE_HELPER} prepare
ExecStart=${BACKEND_LINK}/bin/jmwalletd --host 127.0.0.1 --port ${API_PORT}
Restart=on-failure
RestartSec=30
TimeoutStopSec=60
$(service_hardening)

[Install]
WantedBy=multi-user.target
EOF
}

obwatch_unit_contents() {
  cat <<EOF
# jam2: JoinMarket-NG orderbook watcher for the Jam web UI
# Managed by /home/admin/config.scripts/bonus.jam2.sh - do not edit.

[Unit]
Description=jam2 JoinMarket-NG orderbook watcher
Wants=${bitcoind_service}.service tor.service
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
Environment="ORDERBOOK_WATCHER__HTTP_HOST=127.0.0.1"
Environment="ORDERBOOK_WATCHER__HTTP_PORT=${OBWATCH_PORT}"
ExecStartPre=+${JMNG_SERVICE_HELPER} prepare
ExecStart=${BACKEND_LINK}/bin/python -I -m orderbook_watcher.main
Restart=on-failure
RestartSec=30
TimeoutStopSec=60
$(service_hardening)

[Install]
WantedBy=multi-user.target
EOF
}

install_units() {
  api_unit_contents | write_root_file "/etc/systemd/system/${API_SERVICE}.service" root:root 0644 \
    && obwatch_unit_contents | write_root_file "/etc/systemd/system/${OBWATCH_SERVICE}.service" root:root 0644 \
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
        "https://127.0.0.1:${API_PORT}/api/v1/session")
      obwatch=$(curl --silent --output /dev/null --write-out '%{http_code}' --max-time 5 \
        "http://127.0.0.1:${OBWATCH_PORT}/health")
      if [ "${api}" = "200" ] && [ "${obwatch}" = "200" ]; then
        return 0
      fi
    fi
    sleep 3
  done
  echo "# The jam2 services do not answer. See: sudo journalctl -u ${API_SERVICE} -u ${OBWATCH_SERVICE}"
  return 1
}

# Points the backend back to PREVIOUS (a backend directory) with its release line and restarts on it.
rollback_backend() {
  local previous="$1" release="$2"
  case "${previous}" in
    "${INSTALL_ROOT}"/backend-*) ;;
    *) return 1 ;;
  esac
  if [ ! -d "${previous}" ] || [ -L "${previous}" ]; then
    return 1
  fi
  echo "# Switching back to the previous backend ${previous} ..."
  activate_link "${BACKEND_LINK}" "${previous}" || return 1
  write_metadata "${release%% *}" "${release#* }" || echo "# WARNING: Could not restore the backend metadata."
  restart_services
}

# Points the backend back to PREVIOUS after a failed activation step, without a restart, and prunes the new build.
undo_backend_switch() {
  local previous="$1" release="$2"
  case "${previous}" in
    "${INSTALL_ROOT}"/backend-*) ;;
    *) return 1 ;;
  esac
  if [ ! -d "${previous}" ] || [ -L "${previous}" ]; then
    return 1
  fi
  activate_link "${BACKEND_LINK}" "${previous}" || return 1
  write_metadata "${release%% *}" "${release#* }" || return 1
  prune_builds backend "${BACKEND_LINK}"
}

# Starts the services; on failure switches back to PREVIOUS (when set and different) and prunes the failed build.
start_or_roll_back() {
  local previous="$1" release="$2"
  if restart_services; then
    return 0
  fi
  if [ -n "${previous}" ] && [ "${previous}" != "$(readlink "${BACKEND_LINK}")" ]; then
    if ! rollback_backend "${previous}" "${release}"; then
      echo "# WARNING: The previous backend does not start either."
    fi
    prune_builds backend "${BACKEND_LINK}"
  fi
  return 1
}

remove_nginx_config() {
  local file
  for file in "${NGINX_SITES[@]}"; do
    rm -f "/etc/nginx/sites-enabled/${file}" "/etc/nginx/sites-available/${file}"
  done
  for file in "${NGINX_SNIPPETS[@]}"; do
    rm -f "/etc/nginx/snippets/${file}"
  done
}

# Copies the managed jam2 nginx files (and which sites are enabled) to BACKUP.
backup_nginx_config() {
  local backup="$1" file
  mkdir -p "${backup}/snippets" "${backup}/sites-available" "${backup}/sites-enabled" || return 1
  for file in "${NGINX_SNIPPETS[@]}"; do
    if [ -f "/etc/nginx/snippets/${file}" ]; then
      cp -p "/etc/nginx/snippets/${file}" "${backup}/snippets/" || return 1
    fi
  done
  for file in "${NGINX_SITES[@]}"; do
    if [ -f "/etc/nginx/sites-available/${file}" ]; then
      cp -p "/etc/nginx/sites-available/${file}" "${backup}/sites-available/" || return 1
    fi
    if [ -L "/etc/nginx/sites-enabled/${file}" ]; then
      touch "${backup}/sites-enabled/${file}" || return 1
    fi
  done
}

# Replaces the managed jam2 nginx files with the state saved by backup_nginx_config (none on a fresh install).
restore_nginx_config() {
  local backup="$1" file
  remove_nginx_config
  for file in "${NGINX_SNIPPETS[@]}"; do
    if [ -f "${backup}/snippets/${file}" ]; then
      cp -p "${backup}/snippets/${file}" "/etc/nginx/snippets/${file}"
    fi
  done
  for file in "${NGINX_SITES[@]}"; do
    if [ -f "${backup}/sites-available/${file}" ]; then
      cp -p "${backup}/sites-available/${file}" "/etc/nginx/sites-available/${file}"
    fi
    if [ -e "${backup}/sites-enabled/${file}" ]; then
      ln -sfn "/etc/nginx/sites-available/${file}" "/etc/nginx/sites-enabled/${file}"
    fi
  done
}

install_nginx_config() {
  local file backup failed=0
  backup=$(mktemp -d) || return 1
  WORKDIRS+=("${backup}")
  if ! backup_nginx_config "${backup}"; then
    rm -rf "${backup}"
    return 1
  fi
  for file in "${NGINX_SNIPPETS[@]}"; do
    install -o root -g root -m 0644 "${NGINX_ASSETS}/snippets/${file}" "/etc/nginx/snippets/${file}" \
      || { failed=1; break; }
  done
  if [ "${failed}" -eq 0 ]; then
    for file in "${NGINX_SITES[@]}"; do
      install -o root -g root -m 0644 "${NGINX_ASSETS}/sites-available/${file}" "/etc/nginx/sites-available/${file}" \
        && ln -sfn "/etc/nginx/sites-available/${file}" "/etc/nginx/sites-enabled/${file}" \
        || { failed=1; break; }
    done
  fi
  if [ "${failed}" -ne 0 ] || ! nginx -t || ! systemctl reload nginx; then
    echo "# FAIL: The jam2 nginx config could not be installed, restoring the previous one."
    restore_nginx_config "${backup}"
    rm -rf "${backup}"
    nginx -t && systemctl reload nginx
    return 1
  fi
  rm -rf "${backup}"
}

##########################
# STATUS
##########################

if [ "$1" = "status" ]; then
  toraddress=$(sudo -n cat "/mnt/hdd/app-data/tor/${APPID}/hostname" 2>/dev/null)
  uiVersion=$(active_webui_version)
  backendRelease=$(cat "${META_DIR}/backend.release" 2>/dev/null)
  apiRunning=$(systemctl is-active --quiet "${API_SERVICE}" 2>/dev/null && echo 1 || echo 0)
  echo "appID='${APPID}'"
  echo "version='${uiVersion:-${JAM_VERSION}}'"
  echo "pinnedVersion='${JAM_VERSION}'"
  echo "backendVersion='${backendRelease%% *}'"
  echo "backendCommit='$(active_backend_commit)'"
  echo "installed='${isInstalled}'"
  echo "isRunning='${apiRunning}'"
  echo "localIP='${localip}'"
  echo "httpsPort='${HTTPS_PORT}'"
  echo "httpsForced='1'"
  echo "httpsSelfsigned='1'"
  echo "authMethod='password_b'"
  echo "toraddress='${toraddress}'"
  exit 0
fi

##########################
# MENU
##########################

if [ "$1" = "menu" ]; then
  if [ "${isInstalled}" != "1" ]; then
    echo "# *** JAM2 NOT INSTALLED ***"
    exit 0
  fi
  toraddress=$(sudo cat "/mnt/hdd/app-data/tor/${APPID}/hostname" 2>/dev/null)
  fingerprint=$(openssl x509 -in /mnt/hdd/app-data/nginx/tls.cert -fingerprint -noout 2>/dev/null | cut -d"=" -f2)
  uiVersion=$(active_webui_version)
  backendRelease=$(cat "${META_DIR}/backend.release" 2>/dev/null)
  notice="Jam ${uiVersion:-?} is BETA software, on JoinMarket-NG ${backendRelease%% *}.
Login: user '${BASIC_AUTH_USER}' with Password B, then your wallet password.
Do not run Jam's Earn (maker) and the JoinMarket-NG maker service
on the same wallet at the same time."

  if [ "${runBehindTor}" = "on" ] && [ ${#toraddress} -gt 0 ]; then
    sudo /home/admin/config.scripts/blitz.display.sh qr "${toraddress}"
    whiptail --title " jam2 (Jam v2 on JoinMarket-NG) " --msgbox "Open in your local web browser & accept the self-signed cert:
https://${localip}:${HTTPS_PORT}\n
with Fingerprint:
${fingerprint}\n
Hidden Service address for Tor Browser (see LCD for QR):
${toraddress}\n
${notice}
" 22 74
    sudo /home/admin/config.scripts/blitz.display.sh hide
  else
    whiptail --title " jam2 (Jam v2 on JoinMarket-NG) " --msgbox "Open in your local web browser & accept the self-signed cert:
https://${localip}:${HTTPS_PORT}\n
with Fingerprint:
${fingerprint}\n
${notice}
" 18 74
  fi
  echo "# please wait ..."
  exit 0
fi

##########################
# REFRESH-AUTH
# Called after a Password B change (blitz.passwords.sh), once bitcoin.conf
# holds the new password.
##########################

if [ "$1" = "refresh-auth" ]; then
  if [ "${isInstalled}" != "1" ]; then
    echo "# jam2 is not installed."
    exit 0
  fi
  acquire_lock
  refresh_basic_auth || fail "Could not renew the jam2 basic auth."
  # Both services read the Bitcoin RPC cookie at start. Restarting jmwalletd
  # locks an open wallet in Jam.
  echo "# Restarting jam2 services to pick up the new RPC password ..."
  if [ "${state}" = "ready" ]; then
    restart_services || fail "The jam2 services did not restart."
  else
    systemctl try-restart "${OBWATCH_SERVICE}" "${API_SERVICE}" \
      || fail "Could not restart the jam2 services."
  fi
  echo "result='OK'"
  exit 0
fi

##########################
# ON / INSTALL
##########################

if [ "$1" = "1" ] || [ "$1" = "on" ]; then
  acquire_lock

  if [ "${runBehindTor}" != "on" ]; then
    fail "jam2 needs Tor. Activate Tor in SERVICES first."
  fi
  check_platform

  # JoinMarket-NG is the backend. Install it first when missing, then repair
  # its system integration so the RPC cookie and service helper are current.
  if [ "${joinmarketNG}" != "on" ] || [ ! -x "${JMNG_VENV}/bin/python" ]; then
    echo "# Installing JoinMarket-NG first ..."
    "${JMNG_SCRIPT}" on || fail "JoinMarket-NG installation failed."
    # shellcheck source=/dev/null
    source "${RASPIBLITZ_CONF}"
  fi
  "${JMNG_SCRIPT}" reconcile || fail "Could not reconcile JoinMarket-NG."
  validate_jmng_data || fail "JoinMarket-NG data directory is not usable."
  resolve_jmng_release || fail "No verified JoinMarket-NG release."

  echo "# *** INSTALL JAM2 ***"
  ensure_build_user || fail "Could not set up the ${BUILD_USER} build user."
  ensure_install_root || fail "Could not set up ${INSTALL_ROOT}."

  previous_backend=$(readlink "${BACKEND_LINK}" 2>/dev/null)
  previous_release=$(cat "${META_DIR}/backend.release" 2>/dev/null)
  if [ "$(active_backend_commit)" = "${JMNG_COMMIT}" ] && [ -x "${BACKEND_LINK}/bin/jmwalletd" ]; then
    echo "# Backend already at JoinMarket-NG ${JMNG_VERSION}."
  else
    build_backend "${JMNG_COMMIT}" || fail "Backend build failed."
    activate_link "${BACKEND_LINK}" "${BUILT_BACKEND}" || fail "Could not activate the backend."
  fi
  if ! write_metadata "${JMNG_VERSION}" "${JMNG_COMMIT}"; then
    if [ -n "${previous_backend}" ] && [ "${previous_backend}" != "$(readlink "${BACKEND_LINK}")" ]; then
      undo_backend_switch "${previous_backend}" "${previous_release}" \
        || echo "# WARNING: Could not switch back to the previous backend."
    fi
    fail "Could not write metadata."
  fi

  if [ -n "$(active_webui_version)" ] && [ -f "${WEBUI_LINK}/index.html" ]; then
    echo "# UI $(active_webui_version) already installed."
  else
    build_webui "${JAM_VERSION}" "${JAM_COMMIT}" || fail "UI build failed."
    activate_link "${WEBUI_LINK}" "${BUILT_WEBUI}" || fail "Could not activate the UI."
  fi

  # nothing the build user left behind may meet the root activation steps below
  reset_build_user_state || fail "Could not reset the ${BUILD_USER} build user."
  echo "# *** ACTIVATING JAM2 ***"
  refresh_basic_auth || fail "Could not set up basic auth."
  # nginx first: a rejected config must not leave enabled services behind.
  install_nginx_config || fail "Could not install the nginx config."
  install_units || fail "Could not install the jam2 services."

  echo "# Updating Firewall"
  ufw allow from any to any port "${HTTPS_PORT}" comment 'allow jam2 HTTPS'

  # Tor listeners are loopback-only, reachable through the onion service.
  /home/admin/config.scripts/tor.onion-service.sh "${APPID}" 80 "${TOR_HTTP_PORT}" 443 "${TOR_HTTPS_PORT}"

  /home/admin/config.scripts/blitz.conf.sh set "${CONFIGKEY}" "on" "${RASPIBLITZ_CONF}"

  # shellcheck source=/dev/null
  source "${RASPIBLITZ_INFO}"
  if [ "${state}" = "ready" ]; then
    echo "# Starting the jam2 services"
    if ! start_or_roll_back "${previous_backend}" "${previous_release}"; then
      fail "jam2 is installed, but its services did not start. Check the logs, then run 'on' again or 'off'."
    fi
  else
    echo "# jam2 services are enabled and start with the system."
  fi
  # Old builds go only after the services run on the active ones.
  prune_builds backend "${BACKEND_LINK}"
  prune_builds webui "${WEBUI_LINK}"
  echo "# For the connection details run: /home/admin/config.scripts/bonus.jam2.sh menu"
  echo "result='OK'"
  exit 0
fi

##########################
# UPDATE
##########################

if [ "$1" = "update" ]; then
  if [ "${isInstalled}" != "1" ]; then
    echo "*** JAM2 IS NOT INSTALLED ***"
    exit 0
  fi
  acquire_lock
  check_platform

  part="${2:-all}"
  case "${part}" in
    all|ui|backend) ;;
    *) fail "Unknown update part '${part}'. Use all, ui or backend." ;;
  esac
  target_version="${3:-${JAM_VERSION}}"
  if ! [[ "${target_version}" =~ ^v2\.[0-9]+\.[0-9]+(-(alpha|beta|rc)\.[0-9]+)?$ ]]; then
    fail "'${target_version}' is not a Jam v2 release tag."
  fi
  expected_commit=""
  if [ "${target_version}" = "${JAM_VERSION}" ]; then
    expected_commit="${JAM_COMMIT}"
  else
    echo "# WARNING: ${target_version} is not the version pinned by RaspiBlitz (${JAM_VERSION})."
    echo "# It is installed only with a valid signature by the pinned Jam release key."
  fi
  ensure_build_user || fail "Could not set up the ${BUILD_USER} build user."
  ensure_install_root || fail "Could not set up ${INSTALL_ROOT}."

  if [ "${part}" = "all" ] || [ "${part}" = "backend" ]; then
    "${JMNG_SCRIPT}" reconcile || fail "Could not reconcile JoinMarket-NG."
    validate_jmng_data || fail "JoinMarket-NG data directory is not usable."
    resolve_jmng_release || fail "No verified JoinMarket-NG release."
    if [ "$(active_backend_commit)" = "${JMNG_COMMIT}" ]; then
      echo "# Backend already at JoinMarket-NG ${JMNG_VERSION}."
    else
      previous_backend=$(readlink "${BACKEND_LINK}" 2>/dev/null)
      previous_release=$(cat "${META_DIR}/backend.release" 2>/dev/null)
      build_backend "${JMNG_COMMIT}" || fail "Backend build failed, the active backend is unchanged."
      reset_build_user_state || fail "Could not reset the ${BUILD_USER} build user."
      activate_link "${BACKEND_LINK}" "${BUILT_BACKEND}" || fail "Could not activate the backend."
      # Units may change with the integration, rewrite them before restart.
      if ! write_metadata "${JMNG_VERSION}" "${JMNG_COMMIT}" || ! install_units; then
        # otherwise a retry would find the new build active and skip its start check
        undo_backend_switch "${previous_backend}" "${previous_release}" \
          || echo "# WARNING: Could not switch back to the previous backend."
        fail "Could not activate the new backend."
      fi
      echo "# Restarting jam2 services on the new backend ..."
      if [ "${state}" != "ready" ]; then
        systemctl try-restart "${OBWATCH_SERVICE}" "${API_SERVICE}"
      elif ! start_or_roll_back "${previous_backend}" "${previous_release}"; then
        fail "The new backend did not start."
      fi
      prune_builds backend "${BACKEND_LINK}"
      echo "# Backend updated to JoinMarket-NG ${JMNG_VERSION}."
    fi
  fi

  if [ "${part}" = "all" ] || [ "${part}" = "ui" ]; then
    if [ "$(active_webui_version)" = "${target_version}" ]; then
      echo "# UI already at ${target_version}."
    else
      build_webui "${target_version}" "${expected_commit}" || fail "UI build failed, the active UI is unchanged."
      activate_link "${WEBUI_LINK}" "${BUILT_WEBUI}" || fail "Could not activate the UI."
      prune_builds webui "${WEBUI_LINK}"
      echo "# UI updated to ${target_version}."
    fi
  fi

  echo "result='OK'"
  exit 0
fi

##########################
# OFF / UNINSTALL
# Wallets and config belong to JoinMarket-NG and are never touched.
##########################

if [ "$1" = "0" ] || [ "$1" = "off" ] || [ "$1" = "uninstall" ]; then
  acquire_lock
  echo "# *** DEACTIVATE JAM2 ***"

  systemctl disable --now "${API_SERVICE}" "${OBWATCH_SERVICE}" 2>/dev/null
  rm -f "/etc/systemd/system/${API_SERVICE}.service" "/etc/systemd/system/${OBWATCH_SERVICE}.service"
  systemctl daemon-reload

  remove_nginx_config
  rm -f "${HTPASSWD_FILE}"
  rm -f /var/log/nginx/access_jam2.log /var/log/nginx/error_jam2.log
  if nginx -t 2>/dev/null; then
    systemctl reload nginx
  else
    echo "# WARNING: nginx config test failed after removing jam2."
  fi

  ufw delete allow from any to any port "${HTTPS_PORT}" 2>/dev/null

  if [ "${runBehindTor}" = "on" ]; then
    /home/admin/config.scripts/tor.onion-service.sh off "${APPID}"
  fi

  # rm -rf on a symlink removes only the link.
  rm -rf --one-file-system -- "${INSTALL_ROOT}"
  /home/admin/config.scripts/blitz.conf.sh set "${CONFIGKEY}" "off" "${RASPIBLITZ_CONF}"
  if id -u "${BUILD_USER}" >/dev/null 2>&1; then
    reset_build_user_state
    if ! userdel -r "${BUILD_USER}" 2>/dev/null && ! userdel "${BUILD_USER}"; then
      fail "Could not remove the ${BUILD_USER} build user."
    fi
  fi

  echo "# OK, jam2 is removed."
  echo "# JoinMarket-NG wallets in ${JMNG_DATA_DIR} were kept."
  echo "result='OK'"
  exit 0
fi

echo "FAIL - Unknown Parameter $1"
exit 1
