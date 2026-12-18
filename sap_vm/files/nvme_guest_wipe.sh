#!/bin/bash
# Decide whether a guest NVMe still has the leftover boot-image table
# (about 1M, 200M, 1G, and a small root). A blank disk and a HANA layout
# stay as they are. Reads lsblk -b -P on stdin. Prints wipe or keep.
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

near() {
  local got="$1" want="$2" delta diff
  delta=$((want / 50))
  ((delta < 1048576)) && delta=1048576
  if ((got > want)); then
    diff=$((got - want))
  else
    diff=$((want - got))
  fi
  ((diff <= delta))
}

decide() {
  local disk="$1" line name size dtype parent mount
  local -a parts=()
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ "$line" == *'NAME='* ]] || continue
    name=$(field NAME "$line") || continue
    size=$(field SIZE "$line" || true)
    dtype=$(field TYPE "$line" || true)
    parent=$(field PKNAME "$line" || true)
    mount=$(field MOUNTPOINT "$line" || field MOUNTPOINTS "$line" || true)
    [[ "$dtype" == "part" && "$parent" == "$disk" ]] || continue
    [[ "$size" =~ ^[0-9]+$ ]] || die "Partition ${name} has no byte size."
    if [[ -n "$mount" ]]; then
      printf 'keep\n'
      printf '%s is mounted at %s\n' "$name" "$mount" >&2
      return 0
    fi
    parts+=("$size")
  done

  if ((${#parts[@]} == 0)); then
    printf 'keep\n'
    printf '%s has no partitions\n' "$disk" >&2
    return 0
  fi
  if ((${#parts[@]} == 4)) &&
    near "${parts[0]}" 1048576 &&
    near "${parts[1]}" 209715200 &&
    near "${parts[2]}" 1073741824 &&
    ((parts[3] < 34359738368)); then
    printf 'wipe\n'
    printf '%s still has the boot-image table\n' "$disk" >&2
    return 0
  fi
  printf 'keep\n'
  printf '%s partition table is not the leftover boot image\n' "$disk" >&2
}

self_check() {
  local boot blank hana os mounted out
  boot=$(cat <<'EOF'
NAME="nvme0n1" SIZE="3200631791616" TYPE="disk" PKNAME="" MOUNTPOINT=""
NAME="nvme0n1p1" SIZE="1048576" TYPE="part" PKNAME="nvme0n1" MOUNTPOINT=""
NAME="nvme0n1p2" SIZE="209715200" TYPE="part" PKNAME="nvme0n1" MOUNTPOINT=""
NAME="nvme0n1p3" SIZE="1073741824" TYPE="part" PKNAME="nvme0n1" MOUNTPOINT=""
NAME="nvme0n1p4" SIZE="9448928051" TYPE="part" PKNAME="nvme0n1" MOUNTPOINT=""
EOF
)
  out=$(printf '%s\n' "$boot" | decide nvme0n1)
  [[ "$out" == "wipe" ]] || die "boot image should be wiped: $out"

  blank=$(cat <<'EOF'
NAME="nvme0n1" SIZE="3200631791616" TYPE="disk" PKNAME="" MOUNTPOINT=""
EOF
)
  out=$(printf '%s\n' "$blank" | decide nvme0n1)
  [[ "$out" == "keep" ]] || die "blank disk should be kept: $out"

  hana=$(cat <<'EOF'
NAME="nvme0n1" SIZE="3200631791616" TYPE="disk" PKNAME="" MOUNTPOINT=""
NAME="nvme0n1p1" SIZE="2240000000000" TYPE="part" PKNAME="nvme0n1" MOUNTPOINT="/hana/data"
NAME="nvme0n1p2" SIZE="960000000000" TYPE="part" PKNAME="nvme0n1" MOUNTPOINT="/hana/log"
EOF
)
  out=$(printf '%s\n' "$hana" | decide nvme0n1)
  [[ "$out" == "keep" ]] || die "HANA layout should be kept: $out"

  local hana_unmounted
  hana_unmounted=$(cat <<'EOF'
NAME="nvme0n1p1" SIZE="2240000000000" TYPE="part" PKNAME="nvme0n1" MOUNTPOINT=""
NAME="nvme0n1p2" SIZE="960000000000" TYPE="part" PKNAME="nvme0n1" MOUNTPOINT=""
EOF
)
  out=$(printf '%s\n' "$hana_unmounted" | decide nvme0n1)
  [[ "$out" == "keep" ]] || die "unmounted HANA layout should be kept: $out"

  os=$(cat <<'EOF'
NAME="vda" SIZE="1800000000000" TYPE="disk" PKNAME="" MOUNTPOINT=""
NAME="vda1" SIZE="1048576" TYPE="part" PKNAME="vda" MOUNTPOINT=""
NAME="vda2" SIZE="209715200" TYPE="part" PKNAME="vda" MOUNTPOINT="/boot/efi"
NAME="vda3" SIZE="1800000000000" TYPE="part" PKNAME="vda" MOUNTPOINT="/"
EOF
)
  out=$(printf '%s\n' "$os" | decide vda)
  [[ "$out" == "keep" ]] || die "guest OS disk should be kept: $out"

  mounted=$(cat <<'EOF'
NAME="nvme0n1p1" SIZE="1048576" TYPE="part" PKNAME="nvme0n1" MOUNTPOINT=""
NAME="nvme0n1p2" SIZE="209715200" TYPE="part" PKNAME="nvme0n1" MOUNTPOINT="/boot"
NAME="nvme0n1p3" SIZE="1073741824" TYPE="part" PKNAME="nvme0n1" MOUNTPOINT=""
NAME="nvme0n1p4" SIZE="9448928051" TYPE="part" PKNAME="nvme0n1" MOUNTPOINT=""
EOF
)
  out=$(printf '%s\n' "$mounted" | decide nvme0n1)
  [[ "$out" == "keep" ]] || die "a mounted boot image should be kept: $out"

  printf '%s\n' ok
}

case "${1:-}" in
  decide) decide "${2:-nvme0n1}" ;;
  --self-check) self_check ;;
  *) die "usage: nvme_guest_wipe.sh decide <disk-name> | --self-check" ;;
esac
