#!/bin/bash

# NOTICE: Loop is also part of the 'bonus.lit.sh' bundle.
# this single install script will still be available for now
# but main focus for the future development should be on LIT

# https://github.com/lightninglabs/loop/releases
pinnedVersion="v0.36.0-beta"
pinnedCommit="74996ff06efacf838cbfee19223e49b50aaf8d55"
loopRepository="https://github.com/lightninglabs/loop.git"
goVersion="1.27.3"

# command info
if [ $# -eq 0 ] || [ "$1" = "-h" ] || [ "$1" = "-help" ]; then
 echo "config script to switch the Lightning Loop Service on,off or update"
 echo "bonus.loop.sh [on|off|menu|update]"
 echo "# DEPRECATED use instead: bonus.lit.sh"
 exit 1
fi

# show info menu
if [ "$1" = "menu" ]; then
  dialog --title " Info Loop Service " --msgbox "\n\
Usage and examples: https://github.com/lightninglabs/loop#loop-out-swaps\n
Use the shortcut 'loop' in the terminal to switch to the dedicated user.\n
Type 'loop' again to see the available options.
" 10 56
  exit 0
fi

checkoutLoopRelease() {
  local releaseCommit
  releaseCommit=$(sudo -u loop git rev-parse --verify "refs/tags/${pinnedVersion}^{commit}") || return 1
  if [ "$releaseCommit" != "$pinnedCommit" ]; then
    echo "# Unexpected commit for Loop ${pinnedVersion}" >&2
    return 1
  fi
  # Authenticate Alex Bosworth's release tag as well as the GitHub-signed source commit.
  sudo -u loop /home/admin/config.scripts/blitz.git-verify.sh \
    alexbosworth https://github.com/alexbosworth.gpg \
    DE23E73BFA8A0AD5587D2FCDE80D2F3F311FD87E "refs/tags/${pinnedVersion}" || return 1
  sudo -u loop git checkout --detach "$pinnedCommit" || return 1
  sudo -u loop /home/admin/config.scripts/blitz.git-verify.sh \
    web-flow https://github.com/web-flow.gpg 968479A1AFF927E37D1A566BB5690EEEBB952194
}

buildLoopRelease() (
  local arch checksum archive toolchain stage
  case "$(dpkg --print-architecture)" in
    amd64) arch=amd64; checksum=65efbc80fdc1fa2cd2631cad5b481777a68e8725f34e89f50fc6ac714e379b40 ;;
    arm64) arch=arm64; checksum=a06e99309dbcbdca1a8ccd2282c3ee146e55930886e26b4f1193269587165f49 ;;
    armhf) arch=armv6l; checksum=d6f4e11dd7157030d7ac11c51c8f73201a2db932d593c3106b1da11cc32bfdf8 ;;
    *) echo "# Unsupported Loop build architecture" >&2; exit 1 ;;
  esac
  # Loop's go.mod requires Go 1.27.3. Keep this toolchain scoped to Loop.
  toolchain="/home/loop/.cache/raspiblitz/go${goVersion}"
  stage=$(sudo -u loop mktemp -d /home/loop/loop-build.XXXXXX) || exit 1
  trap 'sudo -u loop rm -rf -- "$stage"' EXIT
  if ! sudo -u loop test -x "$toolchain/bin/go"; then
    archive="$stage/go${goVersion}.linux-${arch}.tar.gz"
    sudo -u loop curl -fsSL "https://dl.google.com/go/${archive##*/}" -o "$archive" || exit 1
    printf '%s  %s\n' "$checksum" "$archive" | sudo -u loop sha256sum --check || exit 1
    sudo -u loop tar -xzf "$archive" -C "$stage" || exit 1
    sudo -u loop mkdir -p "${toolchain%/*}" || exit 1
    sudo -u loop mv -T "$stage/go" "$toolchain" || exit 1
  fi
  cd /home/loop/loop/cmd || exit 1
  sudo -u loop env -u GOROOT -u GOPATH GOTOOLCHAIN=local GOTMPDIR="$stage" GOBIN="$stage" \
    "$toolchain/bin/go" install ./... || exit 1
  sudo -u loop install -d /home/loop/go/bin || exit 1
  sudo -u loop install -m 0755 -t /home/loop/go/bin "$stage/loop" "$stage/loopd"
)

if [ "$1" != "update" ]; then
  echo "making sure the loopd.service is not running"
  sudo systemctl stop loopd 2>/dev/null
fi

# switch on
if [ "$1" = "1" ] || [ "$1" = "on" ]; then
  echo "# Install Lightning Loop"
  
  isInstalled=$(sudo ls /etc/systemd/system/loopd.service 2>/dev/null | grep -c 'loopd.service')
  if [ ${isInstalled} -eq 0 ]; then

    # create dedicated user
    sudo adduser --system --group --home /home/loop loop

    # set PATH for the user
    sudo bash -c "echo 'PATH=\$PATH:/home/loop/go/bin/' >> /home/loop/.profile"

    # make sure symlink to central app-data directory exists
    sudo rm -rf /home/loop/.lnd  # not a symlink.. delete it silently
    # create symlink
    sudo ln -s /mnt/hdd/app-data/lnd/ /home/loop/.lnd

    echo "# persist settings in app-data"
    # move old data if present
    sudo mv /home/loop/.loop /mnt/hdd/app-data/ 2>/dev/null
    echo "# make sure the data directory exists"
    sudo mkdir -p /mnt/hdd/app-data/.loop
    echo "# symlink"
    sudo rm -rf /home/loop/.loop # not a symlink.. delete it silently
    sudo ln -s /mnt/hdd/app-data/.loop/ /home/loop/.loop
    sudo chown loop:loop -R /mnt/hdd/app-data/.loop

    # install from source
    cd /home/loop || exit 1
    sudo -u loop git clone --branch "$pinnedVersion" "$loopRepository" || exit 1
    cd /home/loop/loop || exit 1
    checkoutLoopRelease || exit 1
    buildLoopRelease || exit 1

    # sync all macaroons and unix groups for access
    /home/admin/config.scripts/lnd.credentials.sh sync "${chain:-main}net"
    # macaroons will be checked after install

    # add user to group with admin access to lnd
    sudo /usr/sbin/usermod --append --groups lndadmin loop
    # add user to group with readonly access on lnd
    sudo /usr/sbin/usermod --append --groups lndreadonly loop
    # add user to group with invoice access on lnd
    sudo /usr/sbin/usermod --append --groups lndinvoice loop
    # add user to groups with all macaroons
    sudo /usr/sbin/usermod --append --groups lndinvoices loop
    sudo /usr/sbin/usermod --append --groups lndchainnotifier loop
    sudo /usr/sbin/usermod --append --groups lndsigner loop
    sudo /usr/sbin/usermod --append --groups lndwalletkit loop
    sudo /usr/sbin/usermod --append --groups lndrouter loop

    # make systemd service
    if [ "${runBehindTor}" = "on" ]; then
      echo "# Will connect to Loop server through Tor"
      proxy="--server.proxy=127.0.0.1:9050"
    else
      echo "# Will connect to Loop server through clearnet"
      proxy=""
    fi

    # sudo nano /etc/systemd/system/loopd.service 
    echo "
[Unit]
Description=Loopd Service
After=lnd.service
PartOf=lnd.service

[Service]
WorkingDirectory=/home/loop/loop
ExecStart=/home/loop/go/bin/loopd --network=${chain}net ${proxy}
User=loop
Group=loop
Type=simple
TimeoutSec=60
Restart=always
RestartSec=60

# Hardening measures
PrivateTmp=true
ProtectSystem=full
NoNewPrivileges=true
PrivateDevices=true

[Install]
WantedBy=multi-user.target
" | sudo tee -a /etc/systemd/system/loopd.service
    sudo systemctl enable loopd
    echo "# OK - the Lightning Loop service is now enabled"

  else 
    echo "# The Loop service already installed."
  fi

  # in case RTL is installed - check to connect
  sudo /home/admin/config.scripts/bonus.rtl.sh connect-services

  # setting value in raspi blitz config
  /home/admin/config.scripts/blitz.conf.sh set loop "on"
  
  isInstalled=$(sudo -u loop /home/loop/go/bin/loop | grep -c loop)
  if [ ${isInstalled} -gt 0 ] ; then
    echo "# Find info on how to use on https://github.com/lightninglabs/loop#loop-out-swaps"
  else
    echo "# Failed to install Lightning Loop "
    exit 1
  fi
  
  exit 0
fi

# switch off
if [ "$1" = "0" ] || [ "$1" = "off" ]; then

  # setting value in raspi blitz config
  /home/admin/config.scripts/blitz.conf.sh set loop "off"

  isInstalled=$(sudo ls /etc/systemd/system/loopd.service 2>/dev/null | grep -c 'loopd.service')
  if [ ${isInstalled} -eq 1 ]; then
    echo "# Removing the Lightning Loop service"
    # remove the systemd service
    sudo systemctl stop loopd
    sudo systemctl disable loopd
    sudo rm /etc/systemd/system/loopd.service
    # delete user and it's home directory
    sudo userdel -rf loop
    echo "# OK, the Loop Service is removed."
  else 
    echo "# Loop is not installed."
  fi

  exit 0
fi

# update
if [ "$1" = "update" ]; then
  echo "# Updating Loop "
  cd /home/loop/loop || exit 1
  localVersion=$(sudo -u loop git describe --tags --exact-match 2>/dev/null || true)
  if [[ "$localVersion" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-beta)?$ ]] &&
    [ "$localVersion" != "$pinnedVersion" ] &&
    [ "$(printf '%s\n' "$localVersion" "$pinnedVersion" | sort -V | tail -1)" = "$localVersion" ]; then
    echo "# Loop ${localVersion} is newer than ${pinnedVersion}"
    exit 0
  fi
  sudo -u loop git fetch --no-tags "$loopRepository" \
    "refs/tags/${pinnedVersion}:refs/tags/${pinnedVersion}" || exit 1
  checkoutLoopRelease || exit 1
  buildLoopRelease || exit 1
  sudo systemctl restart loopd || exit 1
  echo "# Updated Loop to ${pinnedVersion}"
  exit 0
fi

echo "# FAIL - Unknown Parameter $1"
echo "# may need reboot to run normal again"
exit 1
