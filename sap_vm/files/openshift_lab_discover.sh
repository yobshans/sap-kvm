#!/bin/bash
# Pick a free address on the workers' lab subnet and describe how to attach
# the guest. Uses oc and bash only. Prints one JSON object on stdout.
set -euo pipefail

die() {
  printf '%s\n' "$*" >&2
  exit 1
}

ip2int() {
  local ip="$1"
  [[ "$ip" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)\.([0-9]+)$ ]] || return 1
  local a=${BASH_REMATCH[1]} b=${BASH_REMATCH[2]} c=${BASH_REMATCH[3]} d=${BASH_REMATCH[4]}
  (( a <= 255 && b <= 255 && c <= 255 && d <= 255 )) || return 1
  echo $(( (a << 24) + (b << 16) + (c << 8) + d ))
}

in_cidr() {
  local ip="$1" cidr="$2"
  [[ "$cidr" =~ ^([0-9.]+)/([0-9]+)$ ]] || return 1
  local base=${BASH_REMATCH[1]} prefix=${BASH_REMATCH[2]}
  (( prefix >= 0 && prefix <= 32 )) || return 1
  local ipi basei
  ipi=$(ip2int "$ip") || return 1
  basei=$(ip2int "$base") || return 1
  if (( prefix == 0 )); then
    return 0
  fi
  local mask=$(( (0xFFFFFFFF << (32 - prefix)) & 0xFFFFFFFF ))
  (( (ipi & mask) == (basei & mask) ))
}

is_reserved() {
  local ip="$1" cidr="$2"
  [[ "$cidr" =~ ^([0-9.]+)/([0-9]+)$ ]] || return 1
  local prefix=${BASH_REMATCH[2]}
  local ipi basei
  ipi=$(ip2int "$ip") || return 1
  basei=$(ip2int "${BASH_REMATCH[1]}") || return 1
  local mask=$(( (0xFFFFFFFF << (32 - prefix)) & 0xFFFFFFFF ))
  local net=$(( basei & mask ))
  local bcast=$(( net | (mask ^ 0xFFFFFFFF) ))
  (( ipi == net || ipi == bcast ))
}

mac_for() {
  local digest
  digest=$(printf '%s' "$1" | sha1sum | awk '{print $1}')
  printf '02:%s:%s:%s:%s:%s\n' \
    "${digest:0:2}" "${digest:2:2}" "${digest:4:2}" "${digest:6:2}" "${digest:8:2}"
}

nncp_name() {
  local raw="sap-kvm-lab-${1,,}"
  raw=$(printf '%s' "$raw" | sed 's/[^a-z0-9-]/-/g;s/-\{2,\}/-/g;s/^-//;s/-$//')
  [[ -n "$raw" ]] || die "Cannot build a policy name for $1"
  printf '%s' "${raw:0:253}"
}

json_string() {
  local s=$1
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\n'/}
  printf '"%s"' "$s"
}

# stdin lines: name|type|ip/prefix,ip/prefix|port,port
# stdout: "<localnet|bridge> <bridge> <prefix>"
classify_lab() {
  local cidr="$1" node="${2:-node}"
  refuse() { printf '%s\n' "$*" >&2; return 1; }
  local -a names=() types=() addrss=() portss=()
  local name type addrs ports
  while IFS='|' read -r name type addrs ports || [[ -n "${name:-}" ]]; do
    [[ -z "${name:-}" ]] && continue
    [[ "$type" == "<no value>" ]] && type=""
    if [[ -z "$type" ]]; then
      refuse "Interface ${name} on ${node} has no type" || return 1
    fi
    names+=("$name")
    types+=("$type")
    addrss+=("${addrs:-}")
    portss+=("${ports:-}")
  done

  local -a owners=() ownerprefs=()
  local i part ip prefix
  for i in "${!names[@]}"; do
    IFS=',' read -ra parts <<<"${addrss[$i]}"
    for part in "${parts[@]}"; do
      [[ -z "$part" ]] && continue
      ip=${part%/*}
      prefix=${part#*/}
      [[ "$prefix" =~ ^[0-9]+$ ]] || continue
      in_cidr "$ip" "$cidr" || continue
      owners+=("$i")
      ownerprefs+=("$prefix")
      break
    done
  done
  if (( ${#owners[@]} == 0 )); then
    refuse "No interface on ${node} has an address in ${cidr}" || return 1
  fi

  local bridge_idx=-1 nic_idx=-1 prefix_out=""
  local idx t
  for i in "${!owners[@]}"; do
    idx=${owners[$i]}
    t=${types[$idx]}
    if [[ "$t" == "ovs-bridge" || "$t" == "linux-bridge" ]]; then
      if [[ "$bridge_idx" -ge 0 && "${names[$bridge_idx]}" != "${names[$idx]}" ]]; then
        refuse "More than one bridge on ${node} has an address in ${cidr}: ${names[$bridge_idx]} and ${names[$idx]}" || return 1
      fi
      bridge_idx=$idx
      prefix_out=${ownerprefs[$i]}
    elif [[ "$nic_idx" -lt 0 ]]; then
      nic_idx=$idx
      [[ -n "$prefix_out" ]] || prefix_out=${ownerprefs[$i]}
    fi
  done

  local mode bridge nic found
  if [[ "$bridge_idx" -ge 0 ]]; then
    bridge=${names[$bridge_idx]}
    if [[ "${types[$bridge_idx]}" == "ovs-bridge" ]]; then
      mode=localnet
    else
      mode=bridge
    fi
  elif [[ "$nic_idx" -ge 0 ]]; then
    nic=${names[$nic_idx]}
    found=-1
    for i in "${!names[@]}"; do
      [[ "${types[$i]}" == "ovs-bridge" || "${types[$i]}" == "linux-bridge" ]] || continue
      case ",${portss[$i]}," in
        *,"${nic}",*)
          if [[ "$found" -ge 0 && "${names[$found]}" != "${names[$i]}" ]]; then
            refuse "NIC ${nic} on ${node} is a port of more than one bridge" || return 1
          fi
          found=$i
          ;;
      esac
    done
    if [[ "$found" -lt 0 ]]; then
      refuse "Address in ${cidr} is on ${nic} on ${node}, which is not a bridge port. Refusing to move the node address." || return 1
    fi
    bridge=${names[$found]}
    if [[ "${types[$found]}" == "ovs-bridge" ]]; then
      mode=localnet
    else
      mode=bridge
    fi
    prefix_out=${ownerprefs[0]}
  else
    refuse "Address in ${cidr} on ${node} is not on a bridge" || return 1
  fi
  if [[ ! "$prefix_out" =~ ^[0-9]+$ ]]; then
    refuse "No prefix for ${bridge} on ${node}" || return 1
  fi
  printf '%s %s %s\n' "$mode" "$bridge" "$prefix_out"
}

self_check() {
  in_cidr 198.19.28.10 198.19.28.0/24 || die "10 should be inside the lab network"
  in_cidr 198.19.28.200 198.19.28.0/24 || die "200 should be inside the lab network"
  if in_cidr 198.19.29.1 198.19.28.0/24; then
    die "198.19.29.1 should be outside 198.19.28.0/24"
  fi
  in_cidr 198.19.28.10 198.19.0.0/16 || die "/16 should contain the lab address"
  if in_cidr 198.20.0.1 198.19.0.0/16; then
    die "198.20.0.1 should be outside 198.19.0.0/16"
  fi
  is_reserved 198.19.28.0 198.19.28.0/24 || die "network address should be reserved"
  is_reserved 198.19.28.255 198.19.28.0/24 || die "broadcast should be reserved"
  if is_reserved 198.19.28.50 198.19.28.0/24; then
    die "198.19.28.50 should be usable"
  fi

  local mac
  mac=$(mac_for sap-kvm-vm)
  [[ "$mac" =~ ^02:[0-9a-f]{2}(:[0-9a-f]{2}){4}$ ]] || die "bad mac ${mac}"
  [[ "$mac" == "$(mac_for sap-kvm-vm)" ]] || die "mac is not stable"
  [[ "$(nncp_name f19-h13-000-r640)" == "sap-kvm-lab-f19-h13-000-r640" ]] || die "bad policy name"

  OCP_NVME_NODE=""
  keep_lab_worker 1 1 node-a node-a || die "a sap-vm-worker should be kept"
  keep_lab_worker 1 0 node-b node-b && die "an unlabeled worker should be dropped"
  keep_lab_worker 0 0 node-b node-b || die "every lab worker is kept when none are labeled"
  OCP_NVME_NODE=f19-h13-000-r640
  keep_lab_worker 1 0 f19-h13-000-r640 f19-h13-000-r640 || die "the NVMe worker should be kept"
  keep_lab_worker 1 0 other other && die "only the named NVMe worker is added"
  OCP_NVME_NODE=""

  local out err
  out=$(classify_lab 198.19.28.0/24 worker-a <<<$'br-ex|ovs-bridge|198.19.28.10/24|ens3f0\nens3f0|ethernet||\novn-k8s-mp0|ethernet|10.128.0.1/23|\n')
  [[ "$out" == "localnet br-ex 24" ]] || die "direct bridge classified as: ${out}"

  out=$(classify_lab 198.19.28.0/24 worker-a <<<$'ens3f0|ethernet|198.19.28.10/24|\nbr-ex|ovs-bridge||ens3f0\n')
  [[ "$out" == "localnet br-ex 24" ]] || die "bridge port classified as: ${out}"

  out=$(classify_lab 198.19.28.0/24 worker-a <<<$'br0|linux-bridge|198.19.28.10/24|eth0\n')
  [[ "$out" == "bridge br0 24" ]] || die "linux bridge classified as: ${out}"

  if err=$(classify_lab 198.19.28.0/24 worker-a <<<$'ens3f0|ethernet|198.19.28.10/24|\n' 2>&1 >/dev/null); then
    die "a bare NIC should be refused"
  fi
  [[ "$err" == *"not a bridge port"* ]] || die "bare NIC error was: ${err}"

  if err=$(classify_lab 198.19.28.0/24 worker-a <<<$'br-ex|ovs-bridge|198.19.28.10/24|eth0\nbr1|ovs-bridge|198.19.28.11/24|eth1\n' 2>&1 >/dev/null); then
    die "two lab bridges should be refused"
  fi

  CHOSEN=198.19.28.200
  PREFIX=24
  MAC=$mac
  GATEWAY=198.19.28.1
  MODE=localnet
  PHYSICAL=sap-kvm-lab
  APPLY=true
  BRIDGE=br-ex
  BASTION_SRC=198.19.28.5
  BASTION_ROUTE=""
  CM=sap-kvm-vm-lab-ip
  NODES_JSON='[{"name":"worker-a","hostname":"worker-a","nncp_name":"sap-kvm-lab-worker-a","bridge":"br-ex","mappings":[]}]'
  local sample
  sample=$(emit_json)
  [[ "$sample" == *'"ip": "198.19.28.200"'* ]] || die "json missing the address"
  [[ "$sample" == *'"prefix": 24'* ]] || die "json prefix should be a number"
  [[ "$sample" == *'"apply_nncp": true'* ]] || die "json apply_nncp should be a boolean"
  [[ "$sample" == *'"mode": "localnet"'* ]] || die "json missing the attachment"
  printf 'ok\n'
}

emit_json() {
  cat <<EOF
{
  "ip": $(json_string "$CHOSEN"),
  "prefix": ${PREFIX},
  "mac": $(json_string "$MAC"),
  "gateway": $(json_string "$GATEWAY"),
  "mode": $(json_string "$MODE"),
  "physical_network": $(json_string "$PHYSICAL"),
  "apply_nncp": ${APPLY},
  "bridge": $(json_string "$BRIDGE"),
  "bastion_src": $(json_string "$BASTION_SRC"),
  "bastion_route": $(json_string "$BASTION_ROUTE"),
  "configmap": $(json_string "$CM"),
  "changed": ${CHANGED:-false},
  "nodes": ${NODES_JSON}
}
EOF
}

oc_template() {
  local kind="$1" name="$2" tmpl="$3" err_file out
  err_file=$(mktemp)
  if ! out=$("$OC" get "$kind" "$name" -o go-template="$tmpl" 2>"$err_file"); then
    cat "$err_file" >&2
    rm -f "$err_file"
    return 1
  fi
  rm -f "$err_file"
  printf '%s' "$out"
}

# sap_any is 1 when any lab worker already has sap-vm-worker.
# Those runs schedule only on that role, except the NVMe worker: worker
# prep leaves ocp_nvme_node unlabeled, and the passthrough tasks then
# move it to sap-vm-nvme. It still has the lab address, and the guest is
# pinned there.
keep_lab_worker() {
  local sap_any="$1" sap="$2" name="$3" hostname="$4"
  if (( sap_any == 0 || sap == 1 )); then
    return 0
  fi
  [[ -n "${OCP_NVME_NODE:-}" && ( "$name" == "$OCP_NVME_NODE" || "$hostname" == "$OCP_NVME_NODE" ) ]]
}

gateway_of() {
  local bridge="$1" routes="$2" dest hop dev
  local found=""
  while IFS='|' read -r dest hop dev || [[ -n "${dest:-}" ]]; do
    [[ -z "${dest:-}" || "$dest" == "<no value>" ]] && continue
    [[ "$dest" == "0.0.0.0/0" || "$dest" == "default" ]] || continue
    [[ "$dev" == "$bridge" ]] || continue
    [[ -n "$hop" && "$hop" != "<no value>" ]] || continue
    found="$hop"
    break
  done <<<"$routes"
  printf '%s' "$found"
}

main() {
  : "${OCP_LAB_CIDR:?Set OCP_LAB_CIDR}"
  : "${OCP_NAMESPACE:?Set OCP_NAMESPACE}"
  : "${OCP_VM_NAME:?Set OCP_VM_NAME}"
  OCP_LAB_IP="${OCP_LAB_IP:-}"
  OCP_LAB_IP_START="${OCP_LAB_IP_START:-200}"
  OCP_LAB_IP_END="${OCP_LAB_IP_END:-250}"
  OC="${OC:-oc}"
  command -v "$OC" >/dev/null || die "${OC} is not on PATH"
  command -v sha1sum >/dev/null || die "sha1sum is not on PATH"
  command -v ping >/dev/null || die "ping is not on PATH"
  [[ "$OCP_LAB_CIDR" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$ ]] || die "Bad lab network ${OCP_LAB_CIDR}"
  [[ "$OCP_LAB_IP_START" =~ ^[0-9]+$ && "$OCP_LAB_IP_END" =~ ^[0-9]+$ ]] || die "Lab address range is not numeric"
  (( OCP_LAB_IP_START >= 1 && OCP_LAB_IP_END <= 254 && OCP_LAB_IP_START <= OCP_LAB_IP_END )) || die "Lab address range must be inside 1-254"
  [[ "$OCP_VM_NAME" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] || die "VM name ${OCP_VM_NAME} is not a DNS label"

  local NODES_TMPL IFACE_TMPL ROUTE_TMPL MAP_TMPL
  NODES_TMPL='{{range .items}}{{.metadata.name}}{{"|"}}{{range $k, $v := .metadata.labels}}{{$k}}={{$v}};{{end}}{{"|"}}{{range .status.addresses}}{{.type}}={{.address}},{{end}}{{"\n"}}{{end}}'
  IFACE_TMPL='{{range .status.currentState.interfaces}}{{.name}}{{"|"}}{{.type}}{{"|"}}{{with .ipv4}}{{range .address}}{{.ip}}/{{index . "prefix-length"}},{{end}}{{end}}{{"|"}}{{with .bridge}}{{range .port}}{{.name}},{{end}}{{end}}{{"\n"}}{{end}}'
  ROUTE_TMPL='{{with .status.currentState.routes}}{{if .running}}{{range .running}}{{.destination}}{{"|"}}{{index . "next-hop-address"}}{{"|"}}{{index . "next-hop-interface"}}{{"\n"}}{{end}}{{else}}{{range .config}}{{.destination}}{{"|"}}{{index . "next-hop-address"}}{{"|"}}{{index . "next-hop-interface"}}{{"\n"}}{{end}}{{end}}{{end}}'
  MAP_TMPL='{{with .status.currentState.ovn}}{{range index . "bridge-mappings"}}{{.localnet}}{{"|"}}{{.bridge}}{{"|"}}{{.state}}{{"\n"}}{{end}}{{end}}'

  local nodes_out
  if ! nodes_out=$("$OC" get nodes -o go-template="$NODES_TMPL"); then
    die "oc get nodes failed"
  fi

  local -A used=() seen=()
  local -a lab_nodes=() parts=()
  local name labels addrs part addr hostname sap master on_lab lab_ip
  while IFS='|' read -r name labels addrs || [[ -n "${name:-}" ]]; do
    [[ -z "${name:-}" ]] && continue
    hostname=$(sed -n 's/.*kubernetes.io\/hostname=\([^;]*\).*/\1/p' <<<"$labels")
    [[ -n "$hostname" ]] || hostname="$name"
    sap=0
    [[ "$labels" == *"node-role.kubernetes.io/sap-vm-worker="* ]] && sap=1
    master=0
    [[ "$labels" == *"node-role.kubernetes.io/master="* || "$labels" == *"node-role.kubernetes.io/control-plane="* ]] && master=1
    on_lab=0
    lab_ip=""
    IFS=',' read -ra parts <<<"${addrs:-}"
    for part in "${parts[@]}"; do
      [[ "$part" == InternalIP=* ]] || continue
      addr=${part#InternalIP=}
      [[ "$addr" == *:* ]] && continue
      in_cidr "$addr" "$OCP_LAB_CIDR" || continue
      used["$addr"]=1
      on_lab=1
      lab_ip=$addr
    done
    if (( master == 0 && on_lab == 1 )) && [[ -z "${seen[$name]:-}" ]]; then
      seen["$name"]=1
      lab_nodes+=("${name}|${hostname}|${sap}|${lab_ip}")
    fi
  done <<<"$nodes_out"

  (( ${#lab_nodes[@]} > 0 )) || die "No worker has an address in ${OCP_LAB_CIDR}. Control-plane nodes are skipped."

  local sap_any=0 entry
  for entry in "${lab_nodes[@]}"; do
    IFS='|' read -r name hostname sap ip <<<"$entry"
    if [[ "$sap" == "1" ]]; then
      sap_any=1
    fi
  done
  local -a selected=()
  for entry in "${lab_nodes[@]}"; do
    IFS='|' read -r name hostname sap ip <<<"$entry"
    keep_lab_worker "$sap_any" "$sap" "$name" "$hostname" || continue
    selected+=("$entry")
  done
  (( ${#selected[@]} > 0 )) || die "No worker labeled node-role.kubernetes.io/sap-vm-worker has an address in ${OCP_LAB_CIDR}"

  local -a node_jsons=() node_needs=()
  local common_mode="" common_bridge="" common_prefix="" common_gw=""
  local gw_set=0
  local -A localnet_seen=()
  local -a union=()
  local first_ip=""

  for entry in "${selected[@]}"; do
    IFS='|' read -r name hostname sap ip <<<"$entry"
    [[ -n "$first_ip" ]] || first_ip="$ip"
    printf 'Reading addresses on %s\n' "$name" >&2
    local ifaces="" routes maps attempt
    for attempt in $(seq 1 18); do
      if ! ifaces=$(oc_template nodenetworkstates.nmstate.io "$name" "$IFACE_TMPL"); then
        printf 'Waiting for NodeNetworkState %s\n' "$name" >&2
        sleep 10
        ifaces=""
        continue
      fi
      if [[ -z "$ifaces" ]]; then
        printf 'NodeNetworkState %s has no interfaces yet\n' "$name" >&2
        sleep 10
        continue
      fi
      break
    done
    [[ -n "$ifaces" ]] || die "NodeNetworkState ${name} did not report interfaces. The NMState handler is not ready on that node."
    local classified mode bridge prefix
    if ! classified=$(classify_lab "$OCP_LAB_CIDR" "$name" <<<"$ifaces"); then
      exit 1
    fi
    read -r mode bridge prefix <<<"$classified"
    if [[ -z "$common_mode" ]]; then
      common_mode=$mode
      common_bridge=$bridge
      common_prefix=$prefix
    elif [[ "$common_mode" != "$mode" || "$common_bridge" != "$bridge" || "$common_prefix" != "$prefix" ]]; then
      die "Workers disagree on the lab bridge (${name} has ${mode} ${bridge}/${prefix}, others have ${common_mode} ${common_bridge}/${common_prefix})"
    fi

    if ! routes=$(oc_template nodenetworkstates.nmstate.io "$name" "$ROUTE_TMPL"); then
      die "Cannot read routes on ${name}"
    fi
    local gw
    gw=$(gateway_of "$bridge" "$routes")
    if (( ! gw_set )); then
      common_gw=$gw
      gw_set=1
    elif [[ "$common_gw" != "$gw" ]]; then
      die "Workers disagree on the gateway for ${bridge}"
    fi

    if ! maps=$(oc_template nodenetworkstates.nmstate.io "$name" "$MAP_TMPL"); then
      die "Cannot read bridge mappings on ${name}"
    fi
    local map_json="[" map_first=1 localnet mbridge state piece
    local needs=0
    if [[ "$mode" == "localnet" ]]; then
      needs=1
    fi
    while IFS='|' read -r localnet mbridge state || [[ -n "${localnet:-}" ]]; do
      [[ -z "${localnet:-}" || "$localnet" == "<no value>" ]] && continue
      [[ "$state" == "absent" ]] && continue
      [[ "$localnet" =~ ^[A-Za-z0-9._-]+$ ]] || die "Bridge mapping ${localnet} on ${name} has unsupported characters"
      [[ "$mbridge" =~ ^[A-Za-z0-9._-]+$ ]] || die "Bridge ${mbridge} on ${name} has unsupported characters"
      piece="{\"localnet\":$(json_string "$localnet"),\"bridge\":$(json_string "$mbridge")}"
      if (( map_first )); then
        map_json+="$piece"
        map_first=0
      else
        map_json+=",$piece"
      fi
      if [[ "$mbridge" == "$bridge" ]]; then
        needs=0
        if [[ -z "${localnet_seen[$localnet]:-}" ]]; then
          localnet_seen["$localnet"]=1
          union+=("$localnet")
        fi
      fi
    done <<<"$maps"
    map_json+="]"
    if (( ${#union[@]} > 1 )); then
      die "Workers use more than one localnet name for ${bridge}: ${union[*]}"
    fi
    node_jsons+=("{\"name\":$(json_string "$name"),\"hostname\":$(json_string "$hostname"),\"nncp_name\":$(json_string "$(nncp_name "$hostname")"),\"bridge\":$(json_string "$bridge"),\"mappings\":${map_json}}")
    node_needs+=("$needs")
  done

  local any_needs=0 flag
  for flag in "${node_needs[@]}"; do
    if [[ "$flag" == "1" ]]; then
      any_needs=1
    fi
  done
  if [[ "$common_mode" == "bridge" ]]; then
    PHYSICAL=""
    APPLY=false
  elif (( ${#union[@]} == 1 )); then
    PHYSICAL=${union[0]}
    if (( any_needs )); then
      APPLY=true
    else
      APPLY=false
    fi
  else
    PHYSICAL="sap-kvm-lab"
    APPLY=true
  fi

  [[ -n "$common_gw" ]] && used["$common_gw"]=1

  local route_line
  if ! route_line=$(ip -4 route get "$first_ip" 2>/dev/null); then
    die "This host has no route to ${first_ip}"
  fi
  BASTION_SRC=$(sed -n 's/.* src \([0-9.]*\).*/\1/p' <<<"$route_line")
  [[ -n "$BASTION_SRC" ]] || die "ip route get ${first_ip} did not report a source address"
  if in_cidr "$BASTION_SRC" "$OCP_LAB_CIDR"; then
    used["$BASTION_SRC"]=1
    BASTION_ROUTE=""
  else
    [[ -n "$common_gw" ]] || die "This host (${BASTION_SRC}) is outside ${OCP_LAB_CIDR} and ${common_bridge} has no default gateway"
    BASTION_ROUTE="${BASTION_SRC}/32 ${common_gw}"
  fi

  CM="${OCP_VM_NAME}-lab-ip"
  local saved_line saved_ip="" saved_mac=""
  if saved_line=$("$OC" get configmap "$CM" -n "$OCP_NAMESPACE" -o jsonpath='{.data.ip}{"\t"}{.data.mac}' 2>/dev/null); then
    saved_ip=${saved_line%%$'\t'*}
    if [[ "$saved_line" == *$'\t'* ]]; then
      saved_mac=${saved_line#*$'\t'}
    fi
  fi

  CHOSEN=""
  local head cand cand_i
  if [[ -n "$OCP_LAB_IP" ]]; then
    in_cidr "$OCP_LAB_IP" "$OCP_LAB_CIDR" || die "ocp_lab_ip ${OCP_LAB_IP} is not in ${OCP_LAB_CIDR}"
    is_reserved "$OCP_LAB_IP" "$OCP_LAB_CIDR" && die "ocp_lab_ip ${OCP_LAB_IP} is the network or broadcast address"
    [[ -z "${used[$OCP_LAB_IP]:-}" ]] || die "${OCP_LAB_IP} is already used by a node, the gateway, or this host"
    if [[ "$OCP_LAB_IP" != "$saved_ip" ]] && ping -c 1 -W 1 -n "$OCP_LAB_IP" >/dev/null 2>&1; then
      die "${OCP_LAB_IP} answers ping"
    fi
    CHOSEN=$OCP_LAB_IP
  elif [[ -n "$saved_ip" ]] && in_cidr "$saved_ip" "$OCP_LAB_CIDR" && ! is_reserved "$saved_ip" "$OCP_LAB_CIDR" && [[ -z "${used[$saved_ip]:-}" ]]; then
    CHOSEN=$saved_ip
  else
    head=${OCP_LAB_CIDR%/*}
    head=${head%.*}
    for cand_i in $(seq "$OCP_LAB_IP_START" "$OCP_LAB_IP_END"); do
      cand="${head}.${cand_i}"
      in_cidr "$cand" "$OCP_LAB_CIDR" || continue
      is_reserved "$cand" "$OCP_LAB_CIDR" && continue
      [[ -n "${used[$cand]:-}" ]] && continue
      if ping -c 1 -W 1 -n "$cand" >/dev/null 2>&1; then
        printf '%s answers ping\n' "$cand" >&2
        continue
      fi
      CHOSEN=$cand
      break
    done
    [[ -n "$CHOSEN" ]] || die "No free address in ${head}.{${OCP_LAB_IP_START}-${OCP_LAB_IP_END}} on ${OCP_LAB_CIDR}"
  fi

  if [[ "$saved_mac" =~ ^02:[0-9a-f]{2}(:[0-9a-f]{2}){4}$ ]]; then
    MAC=$saved_mac
  else
    MAC=$(mac_for "$OCP_VM_NAME")
  fi

  CHANGED=false
  if [[ "$saved_ip" != "$CHOSEN" || "$saved_mac" != "$MAC" ]]; then
    CHANGED=true
  fi

  "$OC" apply -f - >&2 <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: ${CM}
  namespace: ${OCP_NAMESPACE}
data:
  ip: "${CHOSEN}"
  prefix: "${common_prefix}"
  mac: "${MAC}"
  gateway: "${common_gw}"
  mode: "${common_mode}"
  bridge: "${common_bridge}"
EOF

  PREFIX=$common_prefix
  GATEWAY=$common_gw
  MODE=$common_mode
  BRIDGE=$common_bridge
  NODES_JSON="["
  local i
  for i in "${!node_jsons[@]}"; do
    if (( i > 0 )); then
      NODES_JSON+=","
    fi
    NODES_JSON+="${node_jsons[$i]}"
  done
  NODES_JSON+="]"

  printf 'Lab address %s/%s on %s (%s) via %s\n' \
    "$CHOSEN" "$PREFIX" "$BRIDGE" "$MODE" "${selected[0]%%|*}" >&2
  emit_json
}

if [[ "${1:-}" == "--self-check" ]]; then
  self_check
  exit 0
fi
main
