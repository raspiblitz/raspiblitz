#!/bin/bash

# basic background on this feature
# see: https://github.com/rootzoll/raspiblitz/issues/936

# command info
if [ "$1" == "" ] || [ "$1" = "-h" ] || [ "$1" = "-help" ]; then
 echo "# tools for the boot drive / sd card"
 echo "# blitz.bootdrive.sh status"
 echo "# blitz.bootdrive.sh fsexpand"
 exit 1
fi

# check if su
if [ "$EUID" -ne 0 ]
  then echo "Please run as root (with sudo)"
  exit 1
fi

# 1st PARAMETER: action
action=$1
resizeJob="/etc/init.d/resize2fs_once"

if [ "${action}" = "resize-root" ]; then
    [ -f "${resizeJob}" ] || exit 0
    # Resolve the current ext4 root by its kernel device number at boot.
    # USB device names can change between partition growth and this step.
    rootDeviceNumber=$(findmnt -nro MAJ:MIN --mountpoint / --types ext4) || exit 1
    rootDevice="/dev/block/${rootDeviceNumber}"
    if [ ! -b "${rootDevice}" ]; then
        echo "# FAIL: Could not identify the mounted root block device" >&2
        exit 1
    fi
    resize2fs "${rootDevice}" || exit 1
    update-rc.d -f resize2fs_once remove || exit 1
    rm -- "${resizeJob}"
    exit $?
fi

# These are the same system settings used by the setup dialog.
source /home/admin/raspiblitz.info </dev/null

#########################
# STATUS

# gather data on SDcard / OS drive
minimumSizeByte=28023152640
rootPartitionLine=$(sudo mount | grep " / " | cut -d " " -f 1)
rootPartition=$(basename ${rootPartitionLine})
rootDrive=$(basename "$(readlink -f "/sys/class/block/$rootPartition/..")")
rootPartitionBytes=$(lsblk -b -o NAME,SIZE | grep "${rootPartition}" | awk '{print $2}')
rootDriveBytes=$(lsblk -b -o NAME,SIZE | grep "${rootDrive} " | awk '{print $2}')

# make conclusions
needsExpansion=0
tooSmall=0
if [ $rootPartitionBytes -lt $minimumSizeByte ]; then
    needsExpansion=1
    if [ "${fsexpanded}" == "1" ]; then
        tooSmall=1
    fi
fi

# only if sd card
if [ "${rootDrive}" == "mmcblk0" ]; then
    bytesDiff=$((rootDriveBytes - rootPartitionBytes))
    # if the system partition is 1GB smaller than the whole drive - expand
    if [ $bytesDiff -gt 1000000000 ]; then
        echo "# rootDrive has ${bytesDiff} bytes more than rootPartition"
        if [ "${fsexpanded}" != "1" ]; then
            needsExpansion=1
        fi
    fi
fi

if [ "${action}" == "status" ]; then

    echo "rootPartition='${rootPartition}'"
    echo "rootPartitionBytes=${rootPartitionBytes}"
    echo "rootDrive='${rootDrive}'"
    echo "rootDriveBytes=${rootDriveBytes}"
    echo "needsExpansion=${needsExpansion}"
    echo "fsexpanded=${fsexpanded}" # from raspiblitz.info
    echo "tooSmall=${tooSmall}"
    exit 0
fi

###########################
# EXPAND FILE SYSTEM OF SD

if [ "${action}" == "fsexpand" ]; then

    echo "# blitz.bootdrive.sh fsexpand"
    echo "# starting expand of file system of sd card"
    if [ "${baseimage}" != "raspios_arm64" ]; then
        echo "#FAIL no implementation for: ${baseimage}"
        echo "err='missing implementation'"
        exit 1
    fi

    # Install the native unit first. It takes precedence over the SysV
    # script raspi-config generates, which embeds the old device name.
    resizeUnit="/etc/systemd/system/resize2fs_once.service"
    resizeTemplate="/home/admin/assets/resize2fs_once.service"
    if [ -L "${resizeUnit}" ] || { [ -e "${resizeUnit}" ] && ! cmp -s "${resizeTemplate}" "${resizeUnit}"; }; then
        echo "err='local resize2fs_once.service already exists'"
        exit 1
    fi
    if [ ! -e "${resizeUnit}" ]; then
        install -m 0644 "${resizeTemplate}" "${resizeUnit}" || exit 1
    fi
    if ! systemctl enable resize2fs_once.service ||
        ! raspi-config nonint do_expand_rootfs >&2 ||
        [ ! -x "${resizeJob}" ]; then
        echo "err='could not schedule root filesystem expansion'"
        exit 1
    fi
    touch /forcefsck || exit 1
    sed -i "s/^fsexpanded=.*/fsexpanded=1/g" /home/admin/raspiblitz.info || exit 1
    echo "# DONE - please reboot"
    exit 0
fi

echo "err='unknown parameter'"
exit 1
