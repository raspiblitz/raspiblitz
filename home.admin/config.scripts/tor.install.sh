#!/usr/bin/env bash

#### INFO ####

## Lines that begin with "## " try to explain what's going on. Lines
## that begin with just "#" are disabled commands: you can enable them
## by removing the "#" symbol.

## https://onion.torproject.org/ or http://xao2lxsmia2edq2n5zxg6uahx6xox2t7bfjw6b5vdzsxi7ezmqob6qid.onion/
## https://support.torproject.org/apt/ or http://rzuwtpc4wb3xdzrj3yeajsvm3fkq4vbeubm2tdxaqruzzzgs5dwemlad.onion/apt/
## https://support.torproject.org/apt/tor-deb-repo/
## https://support.torproject.org/apt/apt-over-tor/

# command info
usage(){
 echo "script to switch Tor on or off"
 echo "tor.install.sh [install|enable|update]"
 exit 1
}

#### VARIABLES (some might be reset by prepare) ####

hdd_path="/mnt/hdd/app-data"
download_dir="/home/admin/download"
tor_data_dir="${hdd_path}/tor"
tor_conf_dir="${hdd_path}/tor"
torrc="/etc/tor/torrc"
torrc_bridges="${tor_conf_dir}/torrc.d/bridges"
torrc_services="${tor_conf_dir}/torrc.d/services"
tor_pkgs="torsocks nyx obfs4proxy python3-stem apt-transport-tor curl gpg"
tor_deb_repo="tor+http://apow7mjfryruh65chtdydfmqfpj5btws7nbocgtaovhvezgccyjazpqd.onion"
#tor_deb_repo="tor+https://deb.torproject.org"
#tor_deb_repo="https://deb.torproject.org"
tor_deb_repo_clean="${tor_deb_repo#*tor+}"
tor_deb_repo_pgp_fingerprint="A3C4F0F979CAA22CDBA8F512EE8CBC9E886DDD89"

## https://github.com/keroserene/snowflake/commits/master
snowflake_commit_hash="af6e2c30e1a6aacc6e7adf9a31df0a387891cc37"

distribution=$(lsb_release -sc)
architecture=$(dpkg --print-architecture)

#### FUNCTIONS ####

add_tor_sources(){
  echo -e "\n*** Adding deb.torproject.org keyring ***"
  curl -s -x socks5h://127.0.0.1:9050 --connect-timeout 60 \
   "${tor_deb_repo_clean}/torproject.org/${tor_deb_repo_pgp_fingerprint}.asc" \
   | gpg --dearmor | sudo tee /etc/apt/trusted.gpg.d/torproject.gpg 1>/dev/null
  validSignature=$(sudo gpg --show-keys --with-fingerprint /etc/apt/trusted.gpg.d/torproject.gpg | grep -c "${tor_deb_repo_pgp_fingerprint::4}")
  if [ ${validSignature} -gt 0 ]; then
    echo "- OK key added over Tor"
  else
    echo "WARN: Was not able to import deb.torproject.org key over Tor";
    curl -s "https://deb.torproject.org/torproject.org/${tor_deb_repo_pgp_fingerprint}.asc" \
     | gpg --dearmor | sudo tee /etc/apt/trusted.gpg.d/torproject.gpg 1>/dev/null
    validSignature=$(sudo gpg --show-keys --with-fingerprint /etc/apt/trusted.gpg.d/torproject.gpg | grep -c "${tor_deb_repo_pgp_fingerprint::4}")
    if [ ${validSignature} -gt 0 ]; then
      echo "- OK key added over clearnet"
    else
      echo "! FAIL: Was not able to import deb.torproject.org key over clearnet - see: sudo gpg --show-keys --with-fingerprint /etc/apt/trusted.gpg.d/torproject.gpg";
      exit 1
    fi
  fi

  echo -e "\n*** Adding Tor Sources ***"
  echo "\
deb [arch=${architecture}] ${tor_deb_repo}/torproject.org ${distribution} main
deb-src [arch=${architecture}] ${tor_deb_repo}/torproject.org  ${distribution} main
" | sudo tee /etc/apt/sources.list.d/tor.list
  echo "- OK sources added"
}

configure_default_torrc(){
  echo -e "\n*** updating Tor config ${torrc} ***"
  echo "## raspiblitz torrc (anchor, do not remove this line)
## See 'man tor', or https://2019.www.torproject.org/docs/tor-manual.html.en
## See https://github.com/torproject/tor/blob/main/src/config/torrc.sample.in

%include ${tor_conf_dir}/torrc.d

DataDirectory ${tor_data_dir}/sys
PidFile ${tor_data_dir}/sys/tor.pid

SafeLogging 0
Log notice stdout
Log notice file ${tor_data_dir}/notice.log
Log info file ${tor_data_dir}/info.log

RunAsDaemon 1
ControlPort 9051
SocksPort 9050 IsolateDestAddr
ExitRelay 0
CookieAuthentication 1
CookieAuthFileGroupReadable 1
" | sudo tee ${torrc}
}


configure_bridges_torrc(){
  echo -e "\n*** updating Tor config ${torrc_bridges} ***"
  echo "
#UseBridges 1
#UpdateBridgesFromAuthority 1
#ClientTransportPlugin meek_lite,obfs4 exec /usr/bin/obfs4proxy
#ClientTransportPlugin snowflake exec /usr/bin/snowflake-client -url https://snowflake-broker.torproject.net.global.prod.fastly.net/ -front cdn.sstatic.net -ice stun:stun.l.google.com:19302,stun:stun.voip.blackberry.com:3478,stun:stun.altar.com.pl:3478,stun:stun.antisip.com:3478,stun:stun.bluesip.net:3478,stun:stun.dus.net:3478,stun:stun.epygi.com:3478,stun:stun.sonetel.com:3478,stun:stun.sonetel.net:3478,stun:stun.stunprotocol.org:3478,stun:stun.uls.co.za:3478,stun:stun.voipgate.com:3478,stun:stun.voys.nl:3478

## Meek-Azure
#Bridge meek_lite 192.0.2.2:2 97700DFE9F483596DDA6264C4D7DF7641E1E39CE url=https://meek.azureedge.net/ front=ajax.aspnetcdn.com

## Snowflake
#Bridge snowflake 192.0.2.3:1 2B280B23E1107BB62ABFC40DDCC8824814F80A72

## Obfs4
##Bridge obfs4 IP:PORT FINGERPRINT cert=CERTIFICATE iat-mode=[0|1|2]
" | sudo tee ${torrc_bridges}
}


action=$1

#### INSTALL ####
if [ "${action}" = "install" ]; then

  echo -e "*** Installing tor (but not run it yet - needs HDD connected )***\n"

  echo -e "\n--> Configuring pluggable transports ***"

  ## https://github.com/radio24/TorBox/blob/master/install/run_install.sh
  ## Configuring Tor with the pluggable transports
  sudo apt install -y obfs4proxy
  sudo setcap 'cap_net_bind_service=+ep' /usr/bin/obfs4proxy

  ## Install Snowflake
  ## nyxnor: unfortunately it reaches TPO domain for a lib which I can't fix
  if [ ! -f /usr/bin/snowflake-proxy ] || [ ! -f /usr/bin/snowflake-client ]; then
    sudo rm -rf "${download_dir}"/snowflake
    git clone https://github.com/keroserene/snowflake.git "${download_dir}"/snowflake
    if [ ! -d "${download_dir}"/snowflake ]; then
      echo "FAIL: COULDN'T CLONE THE SNOWFLAKE REPOSITORY!"
      echo "INFO: The Snowflake repository may be blocked or offline!"
      echo "INFO: Please try again later and if the problem persists, please report it"
    else
      git -C "${download_dir}"/snowflake -c advice.detachedHead=false checkout "${snowflake_commit_hash}"
      echo; sudo bash /home/admin/config.scripts/bonus.go.sh on
      . /etc/profile ## GOPATH
      export GO111MODULE="on"
      cd "${download_dir}"/snowflake/proxy || exit 1
      echo -e "\n*** Installing snowflake-proxy ***"
      go get
      go build
      sudo cp proxy /usr/bin/snowflake-proxy
      cd "${download_dir}"/snowflake/client || exit 1
      echo -e "\n*** Installing snowflake-client ***"
      go get
      go build
      sudo cp client /usr/bin/snowflake-client
      cd ~ || exit 1
      sudo rm -rf "${download_dir}"/snowflake
    fi
  else
    echo -e "\n--> Snowflake client and proxy already installed ***\n"
  fi

  # install tor
  echo -e "\n*** Install Tor ***"
  sudo apt -o Dpkg::Options::="--force-confold" install -y tor
  # shellcheck disable=SC2086
  sudo apt install -y ${tor_pkgs}

  add_tor_sources

  echo -e "\n*** Reinstall ***"
  sudo apt update -y
  sudo apt -o Dpkg::Options::="--force-confold" install -y tor
  # shellcheck disable=SC2086
  sudo apt install -y ${tor_pkgs}

  # make sure tor is not running after is was installed
  # should be enabled after main menu when HDD is mounted
  # while user has options to configure
  sudo systemctl disable --now tor@default

  echo
  exit
fi

#### ENABLE (once HDD is available) ####
if [ "${action}" = "enable" ]; then

  echo -e "\n*** Enable Tor Service ***"

  # check if /mnt/hdd/app-data is available and symbolic link
  if [ ! -L /mnt/hdd/app-data ]; then
    echo "# FAIL: '/mnt/hdd/app-data' needs to be mounted/linked to enable Tor"
    exit 1
  fi

  if [ "$EUID" -ne 0 ]; then
    exec sudo -- /bin/bash "$0" "$@"
  fi
  exec 8>/run/raspiblitz-tor-enable.lock || exit 1
  flock 8 || exit 1

  echo -e "*** Create directories and set permissions ***"
  # Configuration and runtime data share a parent. Keep the parent and
  # torrc.d root-owned while Tor is being configured.
  if sudo test -L "${tor_data_dir}"; then
    echo "# FAIL: Tor directory is a symbolic link: ${tor_data_dir}" >&2
    exit 1
  fi
  sudo mkdir -p "${tor_data_dir}" || exit 1
  previousPermissions=$(stat -c '%u:%g %a' -- "${tor_data_dir}") || exit 1
  restore_tor_directory() {
    if [ "$?" -ne 0 ] && [ ! -L "${tor_data_dir}" ]; then
      chown -h "${previousPermissions% *}" "${tor_data_dir}"
      chmod "${previousPermissions##* }" "${tor_data_dir}"
    fi
  }
  trap restore_tor_directory EXIT
  trap 'exit 1' HUP INT TERM
  sudo chown -h root:root "${tor_conf_dir}" || exit 1
  sudo chmod 755 "${tor_conf_dir}" || exit 1
  for directory in "${tor_conf_dir}/torrc.d" "${tor_data_dir}/sys" \
    "${tor_data_dir}/services" "${tor_data_dir}/onion_auth"; do
    if sudo test -L "${directory}"; then
      echo "# FAIL: Tor directory is a symbolic link: ${directory}" >&2
      exit 1
    fi
  done
  sudo mkdir -p "${tor_conf_dir}/torrc.d" "${tor_data_dir}/sys" \
    "${tor_data_dir}/services" "${tor_data_dir}/onion_auth" || exit 1
  sudo chown -hR root:root "${tor_conf_dir}/torrc.d" || exit 1
  sudo chown -hR debian-tor:debian-tor "${tor_data_dir}/sys" \
    "${tor_data_dir}/services" "${tor_data_dir}/onion_auth" || exit 1
  sudo chmod 755 "${tor_conf_dir}/torrc.d" || exit 1
  sudo chmod 700 "${tor_data_dir}/sys" "${tor_data_dir}/services" "${tor_data_dir}/onion_auth" || exit 1
  sudo -u debian-tor mkdir -p -m 700 "${tor_data_dir}/sys/keys" || exit 1
  if sudo test -L "${torrc}" || ! sudo test -f "${torrc}"; then
    echo "# FAIL: Tor configuration is not a regular file: ${torrc}" >&2
    exit 1
  fi
  sudo chmod 644 "${torrc}" || exit 1
  sudo find "${tor_conf_dir}/torrc.d" -maxdepth 1 -type f -exec chmod 644 -- {} + || exit 1

  # Tor can append to these logs as its service account on the first start.
  for log in "${tor_data_dir}/notice.log" "${tor_data_dir}/info.log"; do
    if sudo test -L "${log}" || { sudo test -e "${log}" && ! sudo test -f "${log}"; }; then
      echo "# FAIL: Tor log is not a regular file: ${log}" >&2
      exit 1
    fi
    if ! sudo test -f "${log}"; then
      sudo touch -- "${log}" || exit 1
    fi
    sudo chown -h debian-tor:debian-tor "${log}" || exit 1
    sudo chmod 0640 "${log}" || exit 1
  done

  # create tor config if not existent
  if sudo grep -q "raspiblitz" "${torrc}"; then
    echo "- ${torrc} already edited"
  elif [ "$?" -eq 1 ]; then
    echo "- ${torrc} will get edited"
    configure_default_torrc || exit 1
  else
    exit 1
  fi
  if sudo test -L "${torrc_bridges}" || { sudo test -e "${torrc_bridges}" && ! sudo test -f "${torrc_bridges}"; }; then
    echo "# FAIL: Tor bridge configuration is not a regular file: ${torrc_bridges}" >&2
    exit 1
  fi
  if ! sudo test -e "${torrc_bridges}"; then
    echo "- ${torrc_bridges} will get edited"
    configure_bridges_torrc || exit 1
  else
    echo "- ${torrc_bridges} already edited"
  fi

  # edit tor services
  sudo sed -i "s/^NoNewPrivileges=yes/NoNewPrivileges=no/g" /lib/systemd/system/tor@default.service
  sudo mkdir -p /etc/systemd/system/tor@default.service.d
  echo "# DO NOT EDIT! This file is generated by raspiblitz and will be overwritten
[Service]
ReadWriteDirectories=-${tor_data_dir}
[Unit]
After=network.target nss-lookup.target mnt-hdd.mount
" | sudo tee /etc/systemd/system/tor@default.service.d/raspiblitz.conf

  # fix apparmor - https://github.com/rootzoll/raspiblitz/issues/2531
  if [ $(systemctl --type=service | grep -c apparmor) -gt 0 ]; then
    echo "- add custom directories to apparmor"
    echo "\
    # vim:syntax=apparmor
#include <tunables/global>

profile system_tor flags=(attach_disconnected) {
  #include <abstractions/tor>

  owner /var/lib/tor/** rwk,
  owner /var/lib/tor/ r,
  owner /var/log/tor/* w,

  owner ${tor_data_dir}/** rwk,
  owner ${tor_data_dir}/ r,
  owner ${tor_conf_dir}/** rwk,

  /mnt/hdd/app-data/tor/              rUx,
  /mnt/hdd/app-data/tor/**            rwkix,
  /mnt/disk_data/app-data/tor/        rUx,
  /mnt/disk_data/app-data/tor/**      rwkix,
  /mnt/disk_storage/app-data/tor/     rUx,
  /mnt/disk_storage/app-data/tor/**   rwkix,

  # During startup, tor (as root) tries to open various things such as
  # directories via check_private_dir().  Let it.
  /var/lib/tor/** r,
  ${tor_data_dir}/** r,
  ${tor_conf_dir}/** r,

  /{,var/}run/tor/ r,
  /{,var/}run/tor/control w,
  /{,var/}run/tor/socks w,
  /{,var/}run/tor/tor.pid w,
  /{,var/}run/tor/control.authcookie w,
  /{,var/}run/tor/control.authcookie.tmp rw,
  /{,var/}run/systemd/notify w,

  # Site-specific additions and overrides. See local/README for details.
  #include <local/system_tor>
}"  | sudo tee /etc/apparmor.d/system_tor
    sudo systemctl restart apparmor
  fi

  # enable tor services
  # Match the mounted DATA layout so Tor can create onion-service directories
  # and logrotate can replace files as debian-tor.
  sudo chmod 700 "${tor_data_dir}" || exit 1
  sudo chown -h debian-tor:debian-tor "${tor_data_dir}" || exit 1
  sudo systemctl unmask tor@default || exit 1
  sudo systemctl daemon-reload || exit 1
  # Debian's generator adds the static default instance to tor.service.
  sudo systemctl enable tor.service || exit 1
  if systemctl is-failed --quiet tor@default; then
    sudo systemctl reset-failed tor@default || exit 1
  fi
  sudo systemctl restart tor@default || exit 1

  echo
  exit
fi

if [ "${action}" = "update" ]; then
    case "$2" in
      source)
        # as in https://2019.www.torproject.org/docs/debian#source
        echo "# Install the dependencies"
        sudo apt update
        sudo apt install -y build-essential fakeroot devscripts
        sudo apt build-dep -y tor deb.torproject.org-keyring
        rm -rf /home/admin/download/debian-packages
        mkdir -p /home/admin/download/debian-packages
        cd /home/admin/download/debian-packages || exit 1
        echo "# Building Tor from the source code ..."
        apt source tor
        cd tor-* || exit 1
        debuild -rfakeroot -uc -us
        cd ..
        echo "# Stopping the tor.service before updating"
        sudo systemctl stop tor
        echo "# Update ..."
        sudo dpkg -i tor_*.deb
        echo "# Starting the tor.service "
        sudo systemctl start tor
        echo "# Installed $(tor --version)"
      ;;
      *)
        add_tor_sources
        sudo apt update && sudo apt install tor && sudo systemctl restart tor
      ;;
    esac
  echo
  exit
fi

# if above didnt matched - show info onf usage
usage
