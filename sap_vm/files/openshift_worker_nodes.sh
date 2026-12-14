#!/bin/bash
# Check that every selected worker can take the sap-vm PerformanceProfile,
# and later that the profile is active (static CPU manager and 1Gi hugepages).

set -euo pipefail

die() {
  printf '%s\n' "$*" >&2
  exit 1
}

count_cpus() {
  local spec=$1 n=0 part a b
  local -a parts=()
  spec=${spec// /}
  IFS=',' read -ra parts <<<"$spec"
  for part in "${parts[@]}"; do
    [[ -n "$part" ]] || continue
    if [[ "$part" == *-* ]]; then
      a=${part%%-*}
      b=${part##*-}
      [[ "$a" =~ ^[0-9]+$ && "$b" =~ ^[0-9]+$ ]] || die "Bad CPU list ${spec}"
      (( b >= a )) || die "Bad CPU range ${part}"
      n=$(( n + b - a + 1 ))
    else
      [[ "$part" =~ ^[0-9]+$ ]] || die "Bad CPU list ${spec}"
      n=$(( n + 1 ))
    fi
  done
  printf '%s' "$n"
}

to_kib() {
  local q=$1 num
  case "$q" in
    *Ki)
      num=${q%Ki}
      printf '%s' "$num"
      ;;
    *Mi)
      num=${q%Mi}
      printf '%s' "$(( num * 1024 ))"
      ;;
    *Gi)
      num=${q%Gi}
      printf '%s' "$(( num * 1024 * 1024 ))"
      ;;
    *Ti)
      num=${q%Ti}
      printf '%s' "$(( num * 1024 * 1024 * 1024 ))"
      ;;
    *)
      [[ "$q" =~ ^[0-9]+$ ]] || die "Bad quantity ${q}"
      printf '%s' "$q"
      ;;
  esac
}

to_gib() {
  local q=$1
  case "$q" in
    "")
      printf '0'
      ;;
    *Gi)
      printf '%s' "${q%Gi}"
      ;;
    *G)
      printf '%s' "${q%G}"
      ;;
    *Mi)
      printf '%s' "$(( ${q%Mi} / 1024 ))"
      ;;
    *Ki)
      printf '%s' "$(( ${q%Ki} / 1024 / 1024 ))"
      ;;
    *)
      [[ "$q" =~ ^[0-9]+$ ]] || die "Bad hugepage quantity ${q}"
      printf '%s' "$q"
      ;;
  esac
}

self_check() {
  [[ "$(count_cpus "0-1,40-41")" == "4" ]] || die "reserved count"
  [[ "$(count_cpus "2-39,42-79")" == "76" ]] || die "isolated count"
  [[ "$(count_cpus "2-39, 42-79")" == "76" ]] || die "spaces"
  [[ "$(to_kib 394807928Ki)" == "394807928" ]] || die "kib"
  [[ "$(to_kib 376Gi)" == "$(( 376 * 1024 * 1024 ))" ]] || die "gib"
  [[ "$(to_gib 280Gi)" == "280" ]] || die "hugegib"
  [[ "$(to_gib 293601280Ki)" == "280" ]] || die "hugekib"
  [[ "$(to_gib "")" == "0" ]] || die "empty huge"
  printf 'ok\n'
}

oc_bin() {
  local oc=${OCP_OC:-oc}
  command -v "$oc" >/dev/null || die "${oc} is not on PATH"
  printf '%s' "$oc"
}

check_shape() {
  : "${OCP_NODES:?Set OCP_NODES}"
  : "${OCP_RESERVED:?Set OCP_RESERVED}"
  : "${OCP_ISOLATED:?Set OCP_ISOLATED}"
  : "${OCP_HUGEPAGES_GIB:?Set OCP_HUGEPAGES_GIB}"
  : "${OCP_MEMORY_MARGIN_GIB:?Set OCP_MEMORY_MARGIN_GIB}"
  : "${OCP_GUEST_CPUS:?Set OCP_GUEST_CPUS}"
  local oc expected isolated have_cpu have_mem mem_kib need_kib fail=0 line cpu mem
  oc=$(oc_bin)
  isolated=$(count_cpus "$OCP_ISOLATED")
  expected=$(( $(count_cpus "$OCP_RESERVED") + isolated ))
  (( expected > 0 )) || die "CPU lists are empty"
  if (( OCP_GUEST_CPUS >= isolated )); then
    die "Guest requests ${OCP_GUEST_CPUS} dedicated CPUs and this profile isolates ${isolated}. Leave isolated CPUs for the pods already running on the worker."
  fi
  need_kib=$(( (OCP_HUGEPAGES_GIB + OCP_MEMORY_MARGIN_GIB) * 1024 * 1024 ))
  printf 'profile cpus=%s hugepages=%sGi margin=%sGi guest_cpus=%s\n' \
    "$expected" "$OCP_HUGEPAGES_GIB" "$OCP_MEMORY_MARGIN_GIB" "$OCP_GUEST_CPUS"
  for node in $OCP_NODES; do
    line=$("$oc" get node "$node" -o jsonpath='{.status.capacity.cpu}{"|"}{.status.capacity.memory}')
    IFS='|' read -r cpu mem <<<"$line"
    mem_kib=$(to_kib "$mem")
    printf '%s cpu=%s memory=%s\n' "$node" "$cpu" "$mem"
    if [[ "$cpu" != "$expected" ]]; then
      printf '%s has %s CPUs; this profile reserves and isolates %s\n' "$node" "$cpu" "$expected" >&2
      fail=1
    fi
    if (( mem_kib < need_kib )); then
      printf '%s has %s; %s 1Gi pages plus %s GiB for the node need more memory\n' \
        "$node" "$mem" "$OCP_HUGEPAGES_GIB" "$OCP_MEMORY_MARGIN_GIB" >&2
      fail=1
    fi
  done
  exit "$fail"
}

check_ready() {
  : "${OCP_NODES:?Set OCP_NODES}"
  : "${OCP_HUGEPAGES_GIB:?Set OCP_HUGEPAGES_GIB}"
  : "${OCP_GUEST_GIB:?Set OCP_GUEST_GIB}"
  : "${OCP_WORKER_ROLE:?Set OCP_WORKER_ROLE}"
  local oc need fail=0 line ready cpu hp hp_gib
  oc=$(oc_bin)
  need=$OCP_HUGEPAGES_GIB
  if (( OCP_GUEST_GIB > need )); then
    need=$OCP_GUEST_GIB
  fi
  "$oc" get mcp "$OCP_WORKER_ROLE" --no-headers
  for node in $OCP_NODES; do
    line=$("$oc" get node "$node" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}{"|"}{.metadata.labels.kubevirt\.io/cpumanager}{"|"}{.status.allocatable.hugepages-1Gi}')
    IFS='|' read -r ready cpu hp <<<"$line"
    hp_gib=$(to_gib "${hp:-}")
    printf '%s ready=%s cpumanager=%s hugepages-1Gi=%s\n' \
      "$node" "${ready:-Missing}" "${cpu:-missing}" "${hp:-0}"
    if [[ "${ready:-}" != "True" || "${cpu:-}" != "true" ]] || (( hp_gib < need )); then
      fail=1
    fi
  done
  exit "$fail"
}

case "${1:-}" in
  --self-check) self_check ;;
  check-shape) check_shape ;;
  check-ready) check_ready ;;
  *) die "usage: openshift_worker_nodes.sh --self-check|check-shape|check-ready" ;;
esac
