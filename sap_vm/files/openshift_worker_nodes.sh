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
  set +e
  profile_result True False
  [[ "$?" == 0 ]] || die "available profile"
  profile_result False True
  [[ "$?" == 2 ]] || die "degraded profile"
  profile_result "" ""
  [[ "$?" == 1 ]] || die "pending profile"
  set -e
  printf 'ok\n'
}

# 0: MachineConfig can be created. 2: the profile failed. 1: still reconciling.
profile_result() {
  local avail="$1" deg="$2"
  if [[ "$deg" == "True" ]]; then
    return 2
  fi
  if [[ "$avail" == "True" ]]; then
    return 0
  fi
  return 1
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
  "$oc" get mcp "$OCP_WORKER_ROLE" -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.message}{"\n"}{end}'
  printf '\n'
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

wait_profile() {
  : "${OCP_WORKER_ROLE:?Set OCP_WORKER_ROLE}"
  local oc avail deg msg i rc last
  oc=$(oc_bin)
  # A just-fixed MachineConfig leaves Degraded=True until the render
  # controller publishes the new config. Keep polling; fail only if it
  # is still degraded when the wait ends.
  last=1
  for i in $(seq 1 40); do
    avail=$("$oc" get performanceprofile "$OCP_WORKER_ROLE" -o jsonpath='{.status.conditions[?(@.type=="Available")].status}')
    deg=$("$oc" get performanceprofile "$OCP_WORKER_ROLE" -o jsonpath='{.status.conditions[?(@.type=="Degraded")].status}')
    msg=$("$oc" get performanceprofile "$OCP_WORKER_ROLE" -o jsonpath='{.status.conditions[?(@.type=="Degraded")].message}')
    printf 'performanceprofile %s available=%s degraded=%s %s\n' \
      "$OCP_WORKER_ROLE" "${avail:-missing}" "${deg:-missing}" "$msg"
    set +e
    profile_result "$avail" "$deg"
    rc=$?
    set -e
    last=$rc
    if (( rc == 0 )); then
      return 0
    fi
    sleep 15
  done
  return "$last"
}

diagnose_pool() {
  : "${OCP_WORKER_ROLE:?Set OCP_WORKER_ROLE}"
  : "${OCP_NODES:?Set OCP_NODES}"
  local oc node roles
  oc=$(oc_bin)
  "$oc" describe mcp "$OCP_WORKER_ROLE" || true
  for node in $OCP_NODES; do
    roles=$("$oc" get node "$node" -o go-template='{{range $k, $v := .metadata.labels}}{{$k}}={{$v}}{{"\n"}}{{end}}' | grep '^node-role\.' || true)
    printf '%s roles:\n%s\n' "$node" "$roles"
  done
}

case "${1:-}" in
  --self-check) self_check ;;
  check-shape) check_shape ;;
  check-ready) check_ready ;;
  wait-profile) wait_profile ;;
  diagnose-pool) diagnose_pool ;;
  *) die "usage: openshift_worker_nodes.sh --self-check|check-shape|check-ready|wait-profile|diagnose-pool" ;;
esac
