#!/bin/bash
# Choose a free local disk for the OpenShift guest root volume.
# The passthrough NVMe cannot also be that volume. Reads an oc debug
# scan on stdin (###LSBLK then lsblk -P, ###BYID then "id /dev/name"
# lines) and prints one JSON object: name, path, bytes.
set -euo pipefail

die() {
  printf '%s\n' "$*" >&2
  exit 1
}

field() {
  local key="$1" line="$2"
  [[ "$line" =~ ${key}=\"([^\"]*)\" ]] || return 1
  printf '%s' "${BASH_REMATCH[1]}"
}

# Kubernetes resource.Quantity. A bare integer is already bytes.
# 32212254720 and 30Gi are the same size.
qty_bytes() {
  local q="${1// /}" n suffix
  [[ "$q" =~ ^([0-9]+)([KMGTPE]i|[kMGTPE])?$ ]] || die "Cannot parse quantity ${1}"
  n=${BASH_REMATCH[1]}
  suffix=${BASH_REMATCH[2]}
  case "$suffix" in
    "") printf '%s\n' "$n" ;;
    Ki) printf '%s\n' $((n * 1024)) ;;
    Mi) printf '%s\n' $((n * 1024 * 1024)) ;;
    Gi) printf '%s\n' $((n * 1024 * 1024 * 1024)) ;;
    Ti) printf '%s\n' $((n * 1024 * 1024 * 1024 * 1024)) ;;
    k) printf '%s\n' $((n * 1000)) ;;
    M) printf '%s\n' $((n * 1000 * 1000)) ;;
    G) printf '%s\n' $((n * 1000 * 1000 * 1000)) ;;
    T) printf '%s\n' $((n * 1000 * 1000 * 1000 * 1000)) ;;
    *) die "Cannot parse quantity ${1}" ;;
  esac
}

device_busy() {
  local name="$1" child
  [[ -n "${mount[$name]:-}" || -n "${fstype[$name]:-}" ]] && return 0
  for child in "${order[@]}"; do
    [[ "${pkname[$child]:-}" == "$name" ]] || continue
    device_busy "$child" && return 0
  done
  return 1
}

# The host OS disk is mounted. The guest image is a filesystem too, but
# nothing on the worker mounts it, so that disk can be reused.
host_mounted() {
  local name="$1" child
  [[ -n "${mount[$name]:-}" ]] && return 0
  for child in "${order[@]}"; do
    [[ "${pkname[$child]:-}" == "$name" ]] || continue
    host_mounted "$child" && return 0
  done
  return 1
}

matches_prefer() {
  local name="$1" id target
  [[ -n "$prefer" ]] || return 1
  [[ "$prefer" == "/dev/$name" || "$prefer" == "$name" ]] && return 0
  while read -r id target; do
    [[ -n "$id" ]] || continue
    [[ "$target" == "/dev/$name" || "$target" == "$name" ]] || continue
    [[ "$prefer" == "/dev/disk/by-id/$id" || "$prefer" == "$id" ]] && return 0
  done <<<"$byid"
  return 1
}

best_id() {
  local want="$1" prefix id target
  local -a hits=()
  for prefix in wwn- scsi- ata- ''; do
    hits=()
    while read -r id target; do
      [[ -n "$id" ]] || continue
      [[ "$id" == *-part* ]] && continue
      [[ -z "$prefix" || "$id" == "$prefix"* ]] || continue
      [[ "$target" == "/dev/$want" || "$target" == "$want" ]] || continue
      hits+=("$id")
    done <<<"$byid"
    if (( ${#hits[@]} > 0 )); then
      printf '/dev/disk/by-id/%s\n' "$(printf '%s\n' "${hits[@]}" | sort | head -n 1)"
      return 0
    fi
  done
  return 1
}

select_root() {
  local min_bytes="$1"
  local section="none" line name path chosen="" reason
  local prefer="${OCP_ROOT_PREFER:-}"
  prefer="${prefer//[[:space:]]/}"
  local -a order=() fresh=()
  local -A size=() dtype=() tran=() mount=() fstype=() pkname=() skip=()
  byid=""

  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    case "$line" in
      '###LSBLK') section=lsblk; continue ;;
      '###BYID') section=byid; continue ;;
    esac
    case "$section" in
      lsblk)
        [[ "$line" == *'NAME='* ]] || continue
        name=$(field NAME "$line") || continue
        order+=("$name")
        size[$name]=$(field SIZE "$line" || true)
        dtype[$name]=$(field TYPE "$line" || true)
        tran[$name]=$(field TRAN "$line" || true)
        mount[$name]=$(field MOUNTPOINT "$line" || true)
        fstype[$name]=$(field FSTYPE "$line" || true)
        pkname[$name]=$(field PKNAME "$line" || true)
        ;;
      byid)
        byid+="$line"$'\n'
        ;;
    esac
  done

  [[ "$section" != "none" ]] || die "Disk scan did not include ###LSBLK. The node debug command did not run."

  for name in "${order[@]}"; do
    [[ "${dtype[$name]:-}" == "disk" ]] || continue
    reason=""
    if [[ "$name" == nvme* || "$name" == sr* || "${tran[$name]:-}" == "usb" ]]; then
      reason="passthrough, optical, or usb"
    elif [[ ! "${size[$name]:-0}" =~ ^[0-9]+$ ]]; then
      reason="size not numeric"
    elif (( size[$name] < min_bytes )); then
      reason="smaller than ${min_bytes}"
    elif host_mounted "$name"; then
      reason="mounted on the host"
    elif device_busy "$name"; then
      reason="has a filesystem"
    fi
    if [[ -z "$reason" ]]; then
      fresh+=("$name")
    else
      skip[$name]=$reason
    fi
  done

  # The disk named by the root PV already holds the guest image.
  if [[ -n "$prefer" ]]; then
    for name in "${fresh[@]}"; do
      matches_prefer "$name" || continue
      chosen=$name
      break
    done
    if [[ -z "$chosen" ]]; then
      for name in "${!skip[@]}"; do
        [[ "${skip[$name]}" == "has a filesystem" ]] || continue
        matches_prefer "$name" || continue
        chosen=$name
        break
      done
    fi
  fi
  if [[ -z "$chosen" && ${#fresh[@]} -gt 0 ]]; then
    chosen=$(printf '%s\n' "${fresh[@]}" | sort | head -n 1)
  fi
  # One large disk, and the image is already on it. There is no empty one.
  if [[ -z "$chosen" ]]; then
    local -a reusable=()
    for name in "${!skip[@]}"; do
      [[ "${skip[$name]}" == "has a filesystem" ]] || continue
      reusable+=("$name")
    done
    if (( ${#reusable[@]} == 1 )); then
      chosen=${reusable[0]}
    fi
  fi
  if [[ -z "$chosen" ]]; then
    {
      printf 'No free disk of at least %s bytes. The OS disk and the passthrough NVMe are not candidates.\n' "$min_bytes"
      for name in $(printf '%s\n' "${!skip[@]}" | sort); do
        path=$(best_id "$name" || true)
        printf '  %s %s %s %s\n' "$name" "${size[$name]}" "${path:-no-by-id}" "${skip[$name]}"
      done
      printf 'Set ocp_nvme_root_path to the by-id path of the disk that already has this guest.\n'
    } >&2
    exit 1
  fi
  path=$(best_id "$chosen") || die "No /dev/disk/by-id link for ${chosen}."
  printf '{"name":"%s","path":"%s","bytes":%s}\n' "$chosen" "$path" "${size[$chosen]}"
}

self_check() {
  local min=1000000000000 big=1800000000000 small=480000000000 out
  local scan
  scan=$(cat <<EOF
Starting pod/debug ...
###LSBLK
NAME="sda" SIZE="${big}" TYPE="disk" TRAN="" MOUNTPOINT="" FSTYPE="" PKNAME=""
NAME="sdb" SIZE="${big}" TYPE="disk" TRAN="" MOUNTPOINT="" FSTYPE="" PKNAME=""
NAME="sdc" SIZE="${small}" TYPE="disk" TRAN="" MOUNTPOINT="" FSTYPE="" PKNAME=""
NAME="sdc1" SIZE="1048576" TYPE="part" TRAN="" MOUNTPOINT="" FSTYPE="" PKNAME="sdc"
NAME="sdc3" SIZE="470000000000" TYPE="part" TRAN="" MOUNTPOINT="/" FSTYPE="xfs" PKNAME="sdc"
NAME="sr0" SIZE="848000000" TYPE="rom" TRAN="usb" MOUNTPOINT="" FSTYPE="" PKNAME=""
NAME="nvme0n1" SIZE="3200000000000" TYPE="disk" TRAN="nvme" MOUNTPOINT="" FSTYPE="" PKNAME=""
###BYID
scsi-sdb /dev/sdb
wwn-sdb /dev/sdb
wwn-sda /dev/sda
scsi-sda /dev/sda
wwn-sdc-part3 /dev/sdc3
wwn-sdc /dev/sdc
EOF
)
  out=$(printf '%s\n' "$scan" | OCP_ROOT_PREFER= select_root "$min")
  [[ "$out" == '{"name":"sda","path":"/dev/disk/by-id/wwn-sda","bytes":'"${big}"'}' ]] || die "free disks should pick sda by wwn: $out"

  out=$(printf '%s\n' "$scan" | OCP_ROOT_PREFER=/dev/disk/by-id/wwn-sdb select_root "$min")
  [[ "$out" == '{"name":"sdb","path":"/dev/disk/by-id/wwn-sdb","bytes":'"${big}"'}' ]] || die "prefer should keep sdb: $out"

  local used
  used=$(cat <<EOF
###LSBLK
NAME="sda" SIZE="${big}" TYPE="disk" TRAN="" MOUNTPOINT="" FSTYPE="" PKNAME=""
NAME="sda1" SIZE="${big}" TYPE="part" TRAN="" MOUNTPOINT="" FSTYPE="LVM2_member" PKNAME="sda"
NAME="sdb" SIZE="${big}" TYPE="disk" TRAN="" MOUNTPOINT="" FSTYPE="" PKNAME=""
###BYID
wwn-sda /dev/sda
wwn-sdb /dev/sdb
EOF
)
  out=$(printf '%s\n' "$used" | OCP_ROOT_PREFER= select_root "$min")
  [[ "$out" == '{"name":"sdb","path":"/dev/disk/by-id/wwn-sdb","bytes":'"${big}"'}' ]] || die "a disk with a filesystem must be skipped: $out"

  local none=0
  printf '%s\n' "$scan" | OCP_ROOT_PREFER= select_root 9000000000000 >/dev/null 2>&1 || none=$?
  [[ "$none" -ne 0 ]] || die "an oversized minimum must fail"

  [[ "$(qty_bytes 32212254720)" == "32212254720" ]] || die "bare bytes were scaled"
  [[ "$(qty_bytes 30Gi)" == "32212254720" ]] || die "30Gi was not 32212254720 bytes"
  [[ "$(qty_bytes 300Gi)" == "$((300 * 1024 * 1024 * 1024))" ]] || die "300Gi was wrong"
  [[ "$(qty_bytes 1Ti)" == "$((1024 * 1024 * 1024 * 1024))" ]] || die "1Ti was wrong"

  local imaged one
  imaged=$(cat <<EOF
###LSBLK
NAME="sda" SIZE="${big}" TYPE="disk" TRAN="" MOUNTPOINT="" FSTYPE="" PKNAME=""
NAME="sda2" SIZE="${big}" TYPE="part" TRAN="" MOUNTPOINT="" FSTYPE="xfs" PKNAME="sda"
NAME="sdb" SIZE="${big}" TYPE="disk" TRAN="" MOUNTPOINT="" FSTYPE="" PKNAME=""
NAME="sdb1" SIZE="${big}" TYPE="part" TRAN="" MOUNTPOINT="" FSTYPE="xfs" PKNAME="sdb"
NAME="sdc" SIZE="${small}" TYPE="disk" TRAN="" MOUNTPOINT="" FSTYPE="" PKNAME=""
NAME="sdc3" SIZE="470000000000" TYPE="part" TRAN="" MOUNTPOINT="/" FSTYPE="xfs" PKNAME="sdc"
###BYID
wwn-sda /dev/sda
wwn-sdb /dev/sdb
wwn-sdc /dev/sdc
EOF
)
  none=0
  printf '%s\n' "$imaged" | OCP_ROOT_PREFER= select_root "$min" >/dev/null 2>&1 || none=$?
  [[ "$none" -ne 0 ]] || die "two imaged disks must not be guessed"

  out=$(printf '%s\n' "$imaged" | OCP_ROOT_PREFER=/dev/disk/by-id/wwn-sda select_root "$min")
  [[ "$out" == '{"name":"sda","path":"/dev/disk/by-id/wwn-sda","bytes":'"${big}"'}' ]] || die "prefer should reuse the imaged disk: $out"

  none=0
  printf '%s\n' "$imaged" | OCP_ROOT_PREFER=/dev/disk/by-id/wwn-sdc select_root "$min" >/dev/null 2>&1 || none=$?
  [[ "$none" -ne 0 ]] || die "the mounted OS disk must not be reused"

  one=$(cat <<EOF
###LSBLK
NAME="sda" SIZE="${big}" TYPE="disk" TRAN="" MOUNTPOINT="" FSTYPE="" PKNAME=""
NAME="sda2" SIZE="${big}" TYPE="part" TRAN="" MOUNTPOINT="" FSTYPE="xfs" PKNAME="sda"
NAME="sdc" SIZE="${small}" TYPE="disk" TRAN="" MOUNTPOINT="" FSTYPE="" PKNAME=""
NAME="sdc3" SIZE="470000000000" TYPE="part" TRAN="" MOUNTPOINT="/" FSTYPE="xfs" PKNAME="sdc"
###BYID
wwn-sda /dev/sda
wwn-sdc /dev/sdc
EOF
)
  out=$(printf '%s\n' "$one" | OCP_ROOT_PREFER= select_root "$min")
  [[ "$out" == '{"name":"sda","path":"/dev/disk/by-id/wwn-sda","bytes":'"${big}"'}' ]] || die "the only imaged disk should be reused: $out"

  printf '%s\n' ok
}

case "${1:-}" in
  select) select_root "${2:-1000000000000}" ;;
  qty-bytes) qty_bytes "${2:-}" ;;
  --self-check) self_check ;;
  *) die "usage: openshift_root_disk.sh select <min-bytes> | qty-bytes <quantity> | --self-check" ;;
esac
