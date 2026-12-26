#!/usr/bin/env bash
# Run from a private, trusted /tmp/ehand-pcie staging directory as root.
set -euo pipefail
id=$1
[[ $EUID == 0 && $id =~ ^[0-9]+$ && $2 =~ ^[a-f0-9]{64}$ ]]
exec 9>session.lock
flock -n 9
D=/sys/bus/pci/devices/0000:01:00.0
rescan=/sys/bus/pci/devices/0000:00:00.0/rescan
loader=./openFPGALoader
L=("$loader" -c ft2232 --freq 15000000)
fs=image$id.svf
[[ ! -e finish$id && ! -e load$id.log ]]
echo "9e16e2c448cf8c9cba3e4aeb942ed77dbad019e036c7292c8b428690352a4acc  $loader" | sha256sum -c -
echo "$2  $fs" | sha256sum -c -
[[ $(lsusb -d 0403:6010 | wc -l) == 1 ]]
read -r _ bus _ addr _ <<< "$(lsusb -d 0403:6010)"
usb="/dev/bus/usb/$bus/${addr%:}"
[[ -c "$usb" && "$(cat /sys/class/tty/ttyUSB1/device/../bInterfaceNumber)" == 01 ]]
command -v fuser >/dev/null
if fuser -s /dev/ttyUSB* "$usb"; then echo BUSY; exit 3; fi

info(){
    date -u
    lspci -ns 01:00.0
    echo "speed=$(cat "$D/current_link_speed") width=$(cat "$D/current_link_width") command=$(setpci -s 01:00.0 COMMAND)"
}
idle(){
    [[ $(cat "$D/vendor") == 0x22c2 && $(cat "$D/device") == 0x1100 &&
        ! -e $D/driver && $(cat "$D/enable") == 0 &&
        $(setpci -s 01:00.0 COMMAND) == 0000 &&
        $(cat "$D/current_link_width") =~ ^(${1:-4})$ && $(cat "$D/current_link_speed") == "5.0 GT/s PCIe" ]]
}
enumerate(){
    sleep 9
    if [[ ! -e "$D/vendor" ]]; then
        echo 1 > "$rescan"
        sleep 4
    fi
    info
    idle "${1:-4}"
}
restore(){
    rc=$?
    trap - EXIT
    trap '' INT TERM HUP
    echo RESTORING
    if [[ -e $D/vendor ]]; then
        [[ $(cat "$D/vendor") == 0x22c2 && $(cat "$D/device") == 0x1100 &&
           ! -e $D/driver && $(cat "$D/enable") == 0 ]]
        setpci -s 01:00.0 COMMAND=0000:0002
        [[ $(setpci -s 01:00.0 COMMAND) == 0000 ]]
        echo 1 > "$D/remove"
    fi
    timeout 20 "${L[@]}" -r
    enumerate
    echo RESTORED
    exit "$rc"
}
echo ORIGINAL
info
idle
trap 'exit 1' INT TERM HUP
echo 1 > "$D/remove"
trap restore EXIT
timeout 110 "${L[@]}" -m "$fs" >load$id.log 2>&1
grep -iE 'TDO32|end of SVF' load$id.log |tail -10
grep -q 'end of SVF file' load$id.log
grep -q 'TDO32=0011081B expected=0011081B mask=FFFFFFFF' load$id.log
grep -q 'TDO32=00006020 expected=00006020 mask=0000602F' load$id.log
echo SRAM
enumerate '1|4'
setpci -s 01:00.0 COMMAND=0002:0002
[[ $(setpci -s 01:00.0 COMMAND) == 0002 ]]
info
timeout 5 ./msocctl
echo READY
for ((i=0; i<300; i++)); do
    [[ ! -f finish$id ]] || exit 0
    sleep 1
done
echo EXPIRED
exit 2
