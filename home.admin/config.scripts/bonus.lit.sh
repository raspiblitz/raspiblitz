#!/bin/bash

# https://github.com/lightninglabs/lightning-terminal/releases
LITVERSION="0.17.12"

# command info
if [ $# -eq 0 ] || [ "$1" = "-h" ] || [ "$1" = "-help" ]; then
  echo "config script to switch the Lightning Terminal Service on or off"
  echo "installs the version $LITVERSION"
  echo "bonus.lit.sh [on|off|menu|update]"
  exit 1
fi

# Select the signer named on the detached manifest for this release.
PGPsigner="jtobin"
LITKEYURL=""
LITSIGNER=""
case "$PGPsigner" in
  ellemouton)
    LITPRIMARY="26984CB69EB8C4A26196F7A4D7D916376026F177" ;;
  guggero)
    LITPRIMARY="F4FC70F07310028424EFC20A8E4256593F177720" ;;
  roasbeef)
    LITPRIMARY="E4D85299674B2D31FAA1892E372CBD7633C61696" ;;
  ViktorTigerstrom)
    LITPRIMARY="187F6ADD93AE3B0CF335AA6AB984570980684DCC" ;;
  jtobin)
    # Lightning Labs publishes this certificate in the Taproot Assets repository.
    LITKEYURL="https://raw.githubusercontent.com/lightninglabs/taproot-assets/7c5768dbbd2b625502c8e2c0a377182776b61ba8/scripts/keys/jtobin.asc"
    LITPRIMARY="CA3287ADA03802AD031C8543B77DC7C964AAD99A"
    LITSIGNER="7363F82F43B1324E1B0761310E4647D58F8A69E4" ;;
  *)
    echo "# Unknown Lightning Terminal release signer: $PGPsigner" >&2
    exit 1 ;;
esac

verifyLitManifest() {
  local base="$1" manifest="$2" release="$3"
  local signature="manifest-${PGPsigner}-${release}.sig"
  mkdir -m 0700 gnupg || return 1
  if [ -n "$LITKEYURL" ]; then
    curl -fsSL "$LITKEYURL" -o signer.asc || return 1
    gpg --batch --homedir "$PWD/gnupg" --import signer.asc || return 1
  else
    gpg --batch --homedir "$PWD/gnupg" --keyserver hkps://keyserver.ubuntu.com \
      --recv-keys "$LITPRIMARY" || return 1
  fi
  curl -fsSL "$base/$manifest" -o "$manifest" || return 1
  curl -fsSL "$base/$signature" -o "$signature" || return 1
  gpg --batch --homedir "$PWD/gnupg" --status-fd 1 \
    --verify "$signature" "$manifest" >verify.status || return 1
  awk -v signer="$LITSIGNER" -v primary="$LITPRIMARY" '
    $1 == "[GNUPG:]" && $2 ~ /^(EXPSIG|EXPKEYSIG|REVKEYSIG)$/ { rejected=1 }
    $1 == "[GNUPG:]" && $2 == "VALIDSIG" &&
      ($3 == primary || $12 == primary) && (signer == "" || $3 == signer) { valid=1 }
    END { exit !(valid && !rejected) }
  ' verify.status || { echo "# Invalid Lightning Terminal manifest signature for $PGPsigner" >&2; return 1; }
}

installLitRelease() (
  set -euo pipefail

  case "$(uname -m)" in
    aarch64) arch=arm64 ;;
    armv6l) arch=armv6 ;;
    armv7l) arch=armv7 ;;
    x86_64) arch=amd64 ;;
    i?86) arch=386 ;;
    *) echo "# Unsupported Lightning Terminal architecture $(uname -m)" >&2; exit 1 ;;
  esac
  mkdir -p /home/admin/download || exit 1
  stage=$(mktemp -d /home/admin/download/lit-release.XXXXXX) || exit 1
  trap 'rm -rf -- "$stage"' EXIT
  cd "$stage" || exit 1
  release="v${LITVERSION}"
  base="https://github.com/lightninglabs/lightning-terminal/releases/download/${release}"
  manifest="manifest-${release}.txt"
  archive="lightning-terminal-linux-${arch}-${release}.tar.gz"
  verifyLitManifest "$base" "$manifest" "$release" || exit 1
  checksum=$(awk -v artifact="$archive" '
    { sub(/^\*/, "", $2) }
    $2 == artifact { digest=$1; matches++ }
    END { if (matches != 1 || length(digest) != 64 || digest !~ /^[[:xdigit:]]+$/) exit 1; print digest }
  ' "$manifest") || exit 1
  curl -fsSL "$base/$archive" -o "$archive" || exit 1
  printf '%s  %s\n' "$checksum" "$archive" | sha256sum --check || exit 1
  tar -xzf "$archive" || exit 1
  cd "${archive%.tar.gz}" || exit 1
  # Confirm the exact binaries exist before stopping an existing installation.
  for binary in frcli litcli loop pool litd; do
    test -x "$binary" || exit 1
  done
  if [ "$1" = update ]; then
    sudo systemctl stop litd || exit 1
  fi
  sudo install -m 0755 -o root -g root -t /usr/local/bin frcli litcli loop pool litd
)

source /mnt/hdd/app-data/raspiblitz.conf

# show info menu
if [ "$1" = "menu" ]; then

  # get network info
  localip=$(hostname -I | awk '{print $1}')
  toraddress=$(sudo cat /mnt/hdd/app-data/tor/lit/hostname 2>/dev/null)
  fingerprint=$(sudo openssl x509 -in /home/lit/.lit/tls.cert -fingerprint -noout | cut -d"=" -f2)

  if [ "${runBehindTor}" = "on" ] && [ ${#toraddress} -gt 0 ]; then
    # Info with TOR
    sudo /home/admin/config.scripts/blitz.display.sh qr "${toraddress}"
    whiptail --title " Lightning Terminal " --msgbox "Open in your local web browser & accept self-signed cert:
https://${localip}:8443\n
SHA1 Thumb/Fingerprint:
${fingerprint}\n
Use your Password B to login.\n
Hidden Service address for the Tor Browser (see LCD for QR):
https://${toraddress}\n
For the command line switch to 'lit' user with: 'sudo su - lit'
use the commands: 'lncli', 'lit-loop', 'lit-pool' and 'lit-frcli'.
" 19 74
    sudo /home/admin/config.scripts/blitz.display.sh hide
  else
    # Info without TOR
    whiptail --title " Lightning Terminal " --msgbox "Open in your local web browser & accept self-signed cert:
https://${localip}:8443\n
SHA1 Thumb/Fingerprint:
${fingerprint}\n
Use your Password B to login.\n
Activate TOR to access the web interface from outside your local network.\n
For the command line switch to 'lit' user with: 'sudo su - lit'
use the commands: 'lncli', 'lit-loop', 'lit-pool' and 'lit-frcli'.
" 19 63
  fi
  echo "please wait ..."
  exit 0
fi

# Download the verified release before stopping the service. Existing
# configuration, service settings and application data stay in place.
if [ "$1" = "update" ]; then
  if ! sudo test -f /etc/systemd/system/litd.service; then
    echo "# Lightning Terminal is not installed."
    exit 1
  fi
  wasActive=0
  if systemctl is-active --quiet litd; then wasActive=1; fi
  if ! installLitRelease update; then
    if [ "$wasActive" = 1 ]; then sudo systemctl start litd; fi
    exit 1
  fi
  if [ "$wasActive" = 1 ]; then sudo systemctl start litd || exit 1; fi
  echo "# OK - Lightning Terminal v${LITVERSION} installed"
  exit 0
fi

# stop services
echo "making sure the lit service is not running"
sudo systemctl stop litd 2>/dev/null

# switch on
if [ "$1" = "1" ] || [ "$1" = "on" ]; then
  echo "# INSTALL LIGHTNING TERMINAL"

  # switching off single installs of pool, loop or faraday if installed
  if [ "${loop}" = "on" ]; then
    echo "# Replacing single install of: LOOP"
    /home/admin/config.scripts/bonus.loop.sh off
  fi
  if [ "${pool}" = "on" ]; then
    echo "# Replacing single install of: POOL"
    /home/admin/config.scripts/bonus.pool.sh off
  fi
  if [ "${faraday}" = "on" ]; then
    echo "# Replacing single install of: FARADAY"
    /home/admin/config.scripts/bonus.faraday.sh off
  fi

  isInstalled=$(sudo ls /etc/systemd/system/litd.service 2>/dev/null | grep -c 'litd.service')
  if [ ${isInstalled} -eq 0 ]; then

    # create dedicated user
    USERNAME=lit
    echo "# add the user: ${USERNAME}"
    sudo adduser --system --group --shell /bin/bash --home /home/${USERNAME} ${USERNAME}
    echo "Copy the skeleton files for login"
    sudo -u ${USERNAME} cp -r /etc/skel/. /home/${USERNAME}/
    # make sure symlink to central app-data directory exists
    sudo rm -rf /home/lit/.lnd # not a symlink.. delete it silently
    # create symlink
    sudo ln -s "/mnt/hdd/app-data/lnd/" "/home/lit/.lnd"

    # sync all macaroons and unix groups for access
    /home/admin/config.scripts/lnd.credentials.sh sync "${chain:-main}net"
    # macaroons will be checked after install

    # add user to group with admin access to lnd
    sudo /usr/sbin/usermod --append --groups lndadmin lit
    # add user to group with readonly access on lnd
    sudo /usr/sbin/usermod --append --groups lndreadonly lit
    # add user to group with invoice access on lnd
    sudo /usr/sbin/usermod --append --groups lndinvoice lit
    # add user to groups with all macaroons
    sudo /usr/sbin/usermod --append --groups lndinvoices lit
    sudo /usr/sbin/usermod --append --groups lndchainnotifier lit
    sudo /usr/sbin/usermod --append --groups lndsigner lit
    sudo /usr/sbin/usermod --append --groups lndwalletkit lit
    sudo /usr/sbin/usermod --append --groups lndrouter lit

    echo "# persist settings in app-data"
    # move old data if present
    sudo mv /home/lit/.lit /mnt/hdd/app-data/ 2>/dev/null
    echo "# make sure the data directory exists"
    sudo mkdir -p /mnt/hdd/app-data/.lit
    echo "# symlink"
    sudo rm -rf /home/lit/.lit # not a symlink.. delete it silently
    sudo ln -s /mnt/hdd/app-data/.lit/ /home/lit/.lit
    sudo chown lit:lit -R /mnt/hdd/app-data/.lit

    echo "# move the standalone Loop and Pool data to LiT"
    echo "# Loop"
    # move old data if present
    sudo mv /home/loop/.loop /mnt/hdd/app-data/ 2>/dev/null
    echo "# remove so can't be used parallel with LiT"
    config.scripts/bonus.loop.sh off
    echo "# make sure the data directory exists"
    sudo mkdir -p /mnt/hdd/app-data/.loop
    echo "# symlink"
    sudo rm -rf /home/lit/.loop # not a symlink.. delete it silently
    sudo ln -s /mnt/hdd/app-data/.loop/ /home/lit/.loop
    sudo chown lit:lit -R /mnt/hdd/app-data/.loop

    echo "# Pool"
    echo "# remove so can't be used parallel with LiT"
    config.scripts/bonus.pool.sh off
    echo "# make sure the data directory exists"
    sudo mkdir -p /mnt/hdd/app-data/.pool
    echo "# symlink"
    sudo rm -rf /home/lit/.pool # not a symlink.. delete it silently
    sudo ln -s /mnt/hdd/app-data/.pool/ /home/lit/.pool
    sudo chown lit:lit -R /mnt/hdd/app-data/.pool

    installLitRelease install || exit 1

    ###########
    # config  #
    ###########
    # check if lnd.conf has rpcmiddleware.enable entry under [rpcmiddleware]
    if sudo grep rpcmiddleware /mnt/hdd/app-data/lnd/lnd.conf; then
      sudo sed -i "s/^rpcmiddleware.enable=.*/rpcmiddleware.enable=true/g" /mnt/hdd/app-data/lnd/lnd.conf
    else
      sudo bash -c "echo '[rpcmiddleware]' >> /mnt/hdd/app-data/lnd/lnd.conf"
      sudo bash -c "echo 'rpcmiddleware.enable=true' >> /mnt/hdd/app-data/lnd/lnd.conf"
    fi

    if [ "${runBehindTor}" = "on" ]; then
      echo "# Connect to the Pool, Loop and Terminal server through Tor"
      LOOPPROXY="loop.server.proxy=127.0.0.1:9050"
      POOLPROXY="pool.proxy=127.0.0.1:9050"
    else
      echo "# Connect to Pool, Loop and Terminal server through clearnet"
      LOOPPROXY=""
      POOLPROXY=""
    fi
    PASSWORD_B=$(sudo cat /mnt/hdd/app-data/bitcoin/bitcoin.conf | grep rpcpassword | cut -c 13-)
    echo "
# Application Options
httpslisten=0.0.0.0:8443
uipassword=$PASSWORD_B

# Remote options
remote.lit-debuglevel=debug

# Remote lnd options
remote.lnd.rpcserver=127.0.0.1:10009
remote.lnd.macaroonpath=/home/lit/.lnd/data/chain/bitcoin/${chain}net/admin.macaroon
remote.lnd.tlscertpath=/home/lit/.lnd/tls.cert

# Loop
loop.loopoutmaxparts=5
$LOOPPROXY

# Pool
pool.newnodesonly=true
$POOLPROXY

# Faraday
faraday.min_monitored=48h

# Faraday - bitcoin
faraday.connect_bitcoin=true
faraday.bitcoin.host=localhost
faraday.bitcoin.user=raspibolt
faraday.bitcoin.password=$PASSWORD_B
" | sudo tee /mnt/hdd/app-data/.lit/lit.conf

    # secure
    sudo chown lit:lit /mnt/hdd/app-data/.lit/lit.conf
    sudo chmod 600 /mnt/hdd/app-data/.lit/lit.conf || exit 1

    ############
    # service  #
    ############
    # sudo nano /etc/systemd/system/litd.service
    echo "
[Unit]
Description=litd Service
After=lnd.service

[Service]
ExecStart=/usr/local/bin/litd
User=lit
Group=lit
Type=simple
TimeoutSec=60
Restart=on-failure
RestartSec=60
StandardOutput=journal
StandardError=journal
LogLevelMax=4

# Hardening measures
PrivateTmp=true
ProtectSystem=full
NoNewPrivileges=true
PrivateDevices=true

[Install]
WantedBy=multi-user.target
" | sudo tee -a /etc/systemd/system/litd.service
    sudo systemctl enable litd
    echo "OK - the Lightning lit service is now enabled"

  else
    echo "# The Lightning Terminal is already installed."
  fi

  # aliases
  echo "
alias lit-loop=\"loop --rpcserver=localhost:8443 \
  --tlscertpath=/home/lit/.lit/tls.cert \
  --macaroonpath=/home/lit/.loop/${chain}net/loop.macaroon\"
alias lit-pool=\"pool --rpcserver=localhost:8443 \
  --tlscertpath=/home/lit/.lit/tls.cert \
  --macaroonpath=/home/lit/.pool/${chain}net/pool.macaroon\"
alias lit-frcli=\"frcli --rpcserver=localhost:8443 \
  --tlscertpath=/home/lit/.lit/tls.cert \
  --macaroonpath=/home/lit/.faraday/${chain}net/faraday.macaroon\"
" | sudo tee -a /home/lit/.bashrc

  # open ports on firewall
  sudo ufw allow 8443 comment "Lightning Terminal"

  # setting value in raspi blitz config
  /home/admin/config.scripts/blitz.conf.sh set lit "on"

  # Hidden Service if Tor is active
  if [ "${runBehindTor}" = "on" ]; then
    # make sure to keep in sync with tor.network.sh script
    /home/admin/config.scripts/tor.onion-service.sh lit 443 8443
  fi

  # in case RTL is installed - check to connect
  if [ -d /home/rtl ]; then
    sudo /home/admin/config.scripts/bonus.rtl.sh connect-services
    sudo systemctl restart RTL 2>/dev/null
  fi

  source <(/home/admin/_cache.sh get state)
  if [ "${state}" == "ready" ]; then
    echo "# OK - the litd.service is enabled, system is ready so starting service"
    sudo systemctl restart lnd
    sudo systemctl start litd
  else
    echo "# OK - the litd.service is enabled, to start manually use: 'sudo systemctl start litd'"
  fi

  exit 0
fi

# switch off
if [ "$1" = "0" ] || [ "$1" = "off" ]; then

  isInstalled=$(sudo ls /etc/systemd/system/litd.service 2>/dev/null | grep -c 'litd.service')
  if [ ${isInstalled} -eq 1 ]; then
    echo "*** REMOVING LIT ***"
    # remove the systemd service
    sudo systemctl stop litd
    sudo systemctl disable litd
    sudo rm /etc/systemd/system/litd.service
    # close ports on firewall
    sudo ufw deny 8443
    # delete Go package
    sudo rm /usr/local/bin/litd
    echo "# OK, the lit.service is removed."
    # Hidden Service if Tor is active
    if [ "${runBehindTor}" = "on" ]; then
      /home/admin/config.scripts/tor.onion-service.sh off lit
    fi
  else
    echo "# LiT is not installed."
  fi

  # clean up anyway
  # delete user
  sudo userdel -rf lit
  # delete group
  sudo groupdel lit
  # setting value in raspi blitz config
  /home/admin/config.scripts/blitz.conf.sh set lit "off"

  exit 0
fi

echo "FAIL - Unknown Parameter $1"
echo "may need reboot to run normal again"
exit 1
