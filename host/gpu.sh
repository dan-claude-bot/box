#!/usr/bin/env bash
# The host's half of 'box gpu'. bin/box does Incus's half, and holds the lock.
#
#   list               the NVIDIA cards, one a line        (needs no root)
#   holders            the instances that have a card      (needs no root)
#   claim <address>    take the card from the host's driver, and keep it for boxes
#   release <address>  give it back to the host's driver
#   boot               claim every kept card again: box-gpu.service, at each boot
#   install            put that service in place
#
# A kept card is one line in /etc/box/gpus and stays on the driver vfio-pci, also
# while its box is down. Incus alone would give it back to the host at each stop.
#
# A live nvidia driver is never unbound from its card: it waits for its last user
# for ever, and whoever asked hangs with it. 'rmmod' refuses a driver in use.
set -euo pipefail

R="${BOX_GPU_ROOT:-}"   # the tests' fake host
pci="$R/sys/bus/pci"; record="$R/etc/box/gpus"
unit="$R/etc/systemd/system/box-gpu.service"; copy="$R/usr/local/sbin/box-gpu"
PATH="$PATH:/usr/sbin:/sbin"   # rmmod and modprobe, for a root who came by a plain 'su'

die() { echo "box: $*" >&2; exit 1; }
put() { printf '%s\n' "$1" | tee "$2" >/dev/null; }

driver_of() { local l; l="$(readlink "$pci/devices/$1/driver")" || return 0; echo "${l##*/}"; }
id_of() { local v d; v="$(cat "$pci/devices/$1/vendor")"; d="$(cat "$pci/devices/$1/device")"; echo "${v#0x}:${d#0x}"; }
kept_id() { [ ! -e "$record" ] || awk -v a="$1" '$1 == a { print $2 }' "$record"; }

cards() {   # the addresses of the NVIDIA cards in this host
  local d
  for d in "$pci"/devices/*; do
    [ -e "$d/class" ] || continue
    case "$(cat "$d/vendor") $(cat "$d/class")" in "0x10de 0x03"*) echo "${d##*/}" ;; esac
  done
}

name_of() {   # "GeForce RTX 4060 Ti", or the numbers where lspci is missing
  local n
  n="$(lspci -s "$1" 2>/dev/null | sed -n 's/.*\[\(.*\)\].*/\1/p')" || n=""
  echo "${n:-NVIDIA $(id_of "$1")}"
}

why_not() {   # why_not <address>: what is in the way of giving it, or nothing
  local a="$1" d="$pci/devices/$1" m others="" id
  id="$(kept_id "$a")"
  [ -e "$d" ] || { echo "it is not in this host any more"; return; }
  [ -z "$id" ] || [ "$id" = "$(id_of "$a")" ] || { echo "another card is in that slot now"; return; }
  # From the card itself. The file 'vendor' is what the kernel read at boot.
  if [ "$(od -An -tx1 -N2 "$d/config" | tr -d ' ')" = ffff ]; then
    echo "it does not answer. Restart the host; if that does not help, switch it off fully"; return
  fi
  if [ ! -e "$d/iommu_group" ]; then
    echo "this host has no IOMMU for it. Turn on VT-d (Intel) or AMD-Vi/IOMMU (AMD) in the BIOS"; return
  fi
  # Incus takes along the card's own functions (sound, USB-C). Anything else in
  # the group could be reached from the box. Bridges are no such device.
  for m in "$d"/iommu_group/devices/*; do
    case "${m##*/} $(cat "$m/class")" in "${a%.*}".*|*" 0x0604"*|*" 0x0600"*) continue ;; esac
    others="$others${others:+, }${m##*/}"
  done
  if [ -n "$others" ]; then echo "it shares its IOMMU group with $others (see: lspci -s ${others%%,*}). Another slot may help"; return; fi
  # Not the firmware's plain screen, which vfio-pci removes by itself.
  if [ -e "$d/graphics" ]; then
    case "$(driver_of "$a")" in
      nvidia) echo "the host's text console is on it. Put 'options nvidia-drm fbdev=0' in /etc/modprobe.d/box-gpu.conf, run 'update-initramfs -u' and restart the host" ;;
      *) echo "the host's text console is on it. Put 'blacklist nouveau' in /etc/modprobe.d/box-gpu.conf, run 'update-initramfs -u' and restart the host" ;;
    esac
  fi
}

# address|model|driver|1 when kept for boxes|1 when the host's screen is on it|what is in the way
list() {
  local a gone
  gone="$( [ ! -e "$record" ] || awk '{ print $1 }' "$record")"
  while read -r a; do
    [ -n "$a" ] || continue
    if [ ! -e "$pci/devices/$a" ]; then echo "$a|?||1||$(why_not "$a")"; continue; fi
    echo "$a|$(name_of "$a")|$(driver_of "$a")|$([ -z "$(kept_id "$a")" ] || echo 1)|$(grep -x 1 "$pci/devices/$a/boot_vga" 2>/dev/null || true)|$(why_not "$a")"
  done <<<"$({ cards; echo "$gone"; } | sort -u)"
}

# Every instance on this host with a device of type gpu or pci, by whatever hand:
# project|name|type|status|1 for a box|device type|address|1 when it is as 'box gpu give' adds it|device name
# The layout of 'incus query' is as in foreign_config of bin/box.
holders() {
  local json
  json="$(timeout --foreground -k 5 15 incus query "local:/1.0/instances?recursion=1&all-projects=true" </dev/null)" || return 1
  LC_ALL=C awk '
    {
      match($0, /^\t*/); d = RLENGTH; s = substr($0, d + 1); sub(/,$/, "", s)
      if (d == 1 && s == "{") { n = 0; box = ""; next }
      if (d == 1 && s == "}") {
        for (i = 1; i <= n; i++) {
          if (type[i] != "gpu" && type[i] != "pci") continue
          a = tolower(addr[i]); if (length(a) == 7) a = "0000:" a
          own = (box && at_type == "virtual-machine" && dev[i] == "gpu" && props[i] == " gputype=physical pci=" a " type=gpu") ? 1 : ""
          print project "|" name "|" at_type "|" status "|" box "|" type[i] "|" a "|" own "|" dev[i]
        }
        next
      }
      if (!match(s, /^"([^"\\]|\\.)*": /)) next
      k = substr(s, 2, RLENGTH - 4); v = substr(s, RLENGTH + 1); gsub(/^"|"$/, "", v); at[d] = k
      if (d == 2 && k == "project") project = v
      if (d == 2 && k == "name") name = v
      if (d == 2 && k == "type") at_type = v
      if (d == 2 && k == "status") status = v
      if (d == 3 && at[2] == "expanded_config" && (k == "user.box" || k == "user.claudebox") && v == "1") box = 1
      if (d == 3 && at[2] == "expanded_devices") { dev[++n] = k; type[n] = addr[n] = props[n] = "" }
      if (d == 4 && at[2] == "expanded_devices") {
        props[n] = props[n] " " k "=" v
        if (k == "type") type[n] = v
        if (k == "pci" || k == "address") addr[n] = v
      }
    }' <<<"$json"
}

open_by() {   # open_by <path pattern...>: the processes that have it open, "Xorg (1234), nvtop (99)"
  local p names=()
  for p; do names+=(-o -lname "$p"); done
  { find "$R"/proc/[0-9]*/fd "(" "${names[@]:1}" ")" -printf '%h\n' 2>/dev/null || true; } | sort -u \
    | while read -r p; do p="${p%/fd}"; echo "$(cat "$p/comm" 2>/dev/null || true) (${p##*/})"; done | paste -sd, | sed 's/,/, /g'
}

host_users() {   # who uses the host's driver, on any NVIDIA card: they share it
  local a n paths=('/dev/nvidia*')
  for a in $(cards); do
    for n in "$pci/devices/$a"/drm/card* "$pci/devices/$a"/drm/renderD*; do [ ! -e "$n" ] || paths+=("/dev/dri/${n##*/}"); done
  done
  open_by "${paths[@]}"
}

vfio_users() {   # vfio_users <address>: a box, as a rule
  local g; g="$(readlink "$pci/devices/$1/iommu_group")" || return 0
  open_by "/dev/vfio/${g##*/}"
}

to_host() {   # to_host <address> <module...>. vfio-pci waits for its user too: the callers made sure of none
  local a="$1" m; shift
  put "" "$pci/devices/$a/driver_override" || true
  [ "$(driver_of "$a")" != vfio-pci ] || put "$a" "$pci/drivers/vfio-pci/unbind" || true
  for m; do modprobe -q "$m" || true; done
  [ -e "$pci/devices/$a/driver" ] || put "$a" "$pci/drivers_probe" || true
}

# From the host's driver to vfio-pci, or everything back as it was.
removed=(); daemon=""; doing=""
put_back() {
  [ -n "$doing" ] || return 0
  to_host "$doing" "${removed[@]}"
  [ -z "$daemon" ] || systemctl start nvidia-persistenced || true
}
bind() {
  local a="$1" d="$pci/devices/$1" why driver users m said o others=""
  why="$(why_not "$a")"
  [ -z "$why" ] || die "$a cannot be given: $why"
  driver="$(driver_of "$a")"
  case "$driver" in
    vfio-pci) put vfio-pci "$d/driver_override"; return 0 ;;
    ""|nouveau|nvidia) ;;
    *) die "$a has the driver '$driver', which box does not know, so it was left alone" ;;
  esac
  # This service is the one user that box stops itself.
  if [ "$driver" = nvidia ] && systemctl -q is-active nvidia-persistenced; then daemon=1; fi
  if [ -n "$driver" ]; then
    users="$(host_users)"
    [ -z "$daemon" ] || users="$(sed -E 's/nvidia-persiste[a-z]* \([0-9]+\)(, )?//; s/, $//' <<<"$users")"
    [ -z "$users" ] || die "the host is using its NVIDIA driver, which all its NVIDIA cards share: $users. Stop them, then run this again. Nothing was changed"
  fi
  doing="$a"; trap put_back EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
  # First of all: from here on no driver but vfio-pci takes this card, whoever
  # loads one between the next steps. The driver that has it now is not touched.
  put vfio-pci "$d/driver_override"
  [ -z "$daemon" ] || systemctl stop nvidia-persistenced
  if [ -n "$driver" ]; then
    for m in $([ "$driver" = nouveau ] && echo nouveau || echo nvidia_uvm nvidia_drm nvidia_modeset nvidia_peermem nvidia); do
      [ -d "$R/sys/module/$m" ] || continue
      said="$(rmmod "$m" 2>&1)" || { users="$(host_users)"; die "the host does not let go of its driver: ${said:-rmmod $m failed}${users:+ (open by: $users)}. Everything is put back"; }
      removed=("$m" "${removed[@]}")
    done
    [ ! -e "$d/driver" ] || die "$a still has the driver $driver after rmmod. Everything is put back"
  fi
  modprobe vfio-pci || die "the driver vfio-pci could not be loaded, so the card stays with the host"
  put "$a" "$pci/drivers_probe"
  [ "$(driver_of "$a")" = vfio-pci ] || die "vfio-pci did not take $a, so it stays with the host"
  # The host's other cards get their driver again.
  for o in $(cards); do
    [ -e "$pci/devices/$o/driver" ] || grep -qx vfio-pci "$pci/devices/$o/driver_override" || others=1
  done
  if [ -n "$others" ] && [ "${#removed[@]}" -gt 0 ]; then
    for m in "${removed[@]}"; do modprobe -q "$m" || true; done
    [ -z "$daemon" ] || systemctl start nvidia-persistenced || true
  fi
}

# The service runs a copy, because the install tree can go or change its version.
put_service() {
  local here; here="$(dirname "$0")"
  install -D -m 755 "$0" "$copy"
  install -D -m 644 "$here/box-gpu.service" "$unit"
  systemctl daemon-reload
  systemctl enable --quiet box-gpu.service
}

write_record() {   # write_record <address> [<id>]: without an id its line goes
  local new; new="$({ [ ! -e "$record" ] || awk -v a="$1" '$1 != a' "$record"; [ -z "${2:-}" ] || echo "$1 $2"; } | sort)"
  install -d -m 755 "${record%/*}"
  if [ -n "$new" ]; then printf '%s\n' "$new" > "$record.new"; chmod 644 "$record.new"; mv "$record.new" "$record"
  else rm -f "$record"; fi
}

claim() {
  local users
  if [ "$(driver_of "$1")" = vfio-pci ]; then
    users="$(vfio_users "$1")"
    [ -z "$users" ] || die "$1 is in use by $users. Nothing was changed"
  fi
  bind "$1"
  put_service
  write_record "$1" "$(id_of "$1")"
}

release() {
  local a="$1" d="$pci/devices/$1" users
  if [ -e "$d" ]; then
    if [ "$(driver_of "$a")" = vfio-pci ]; then
      users="$(vfio_users "$a")"
      [ -z "$users" ] || die "$a is in use by $users, so the host cannot have it yet. Stop that, then run this again"
    fi
    to_host "$a"
    # What a boot would load for it, blacklists respected.
    modprobe -q -b "$(cat "$d/modalias")" || true
    [ ! -d "$R/sys/module/nvidia" ] || modprobe -q nvidia-drm || true
    [ "$(driver_of "$a")" != vfio-pci ] \
      || die "vfio-pci took $a again. Something else on this host asks for that: look for 'vfio' in /proc/cmdline, /etc/modprobe.d and /etc/driverctl.d"
    if [ "$(driver_of "$a")" = nvidia ] && systemctl -q is-enabled nvidia-persistenced 2>/dev/null; then systemctl start nvidia-persistenced || true; fi
  fi
  write_record "$a"
  if [ ! -e "$record" ] && [ -e "$unit" ]; then
    systemctl disable --quiet box-gpu.service
    rm -f "$unit" "$copy"
    systemctl daemon-reload
  fi
}

boot() {
  local line lines=() rc=0
  [ ! -e "$record" ] || mapfile -t lines < "$record"
  # All of them first: loading the driver for one card would bind it to the next.
  for line in "${lines[@]}"; do
    [ -n "$(why_not "${line%% *}")" ] || put vfio-pci "$pci/devices/${line%% *}/driver_override"
  done
  # Each in a process of its own, so that one that fails keeps no other back.
  for line in "${lines[@]}"; do bash "$0" bind "${line%% *}" </dev/null || rc=1; done
  return "$rc"
}

case "${1:-}" in
  list|holders|boot) "$1" ;;
  install) put_service ;;
  bind|claim|release)
    [[ "${2:-}" =~ ^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]$ ]] || die "gpu.sh $1: not the address of a card: '${2:-}'"
    "$1" "$2"
    doing="" ;;   # done: nothing to put back at the exit
  *) echo "usage: gpu.sh list|holders|claim <address>|release <address>|boot|install" >&2; exit 2 ;;
esac
