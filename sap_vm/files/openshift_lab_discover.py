#!/usr/bin/env python3
"""Choose a guest address on the lab CIDR and describe how to attach it.

The guest address has to live on the same L2 network as the worker. This
script finds the bridge that already holds a worker address in the CIDR.
It does not create a bridge and it does not move the worker address.

OVN clusters keep that address on br-ex. The play then adds an OVN
localnet mapping onto that bridge when one is not already present.
A Linux bridge uses the bridge CNI instead.

Stdout is one JSON object. Progress and errors go to stderr.
"""

import hashlib
import ipaddress
import json
import os
import re
import subprocess
import sys


class LabError(Exception):
    pass


def oc(args, stdin=None, check=True, timeout=180):
    cmd = [os.environ.get("OC", "oc"), *args]
    try:
        proc = subprocess.run(
            cmd,
            input=stdin,
            text=True,
            capture_output=True,
            timeout=timeout,
            check=False,
        )
    except subprocess.TimeoutExpired as exc:
        raise LabError("timed out: " + " ".join(cmd)) from exc
    if check and proc.returncode != 0:
        detail = (proc.stderr or proc.stdout or "").strip()
        raise LabError("oc " + " ".join(args) + " failed: " + detail)
    return proc


def iface_name(iface):
    return iface.get("name") or iface.get("ifname") or ""


def iface_kind(iface):
    kind = (iface.get("type") or "").lower().replace("_", "-")
    if kind in ("ovs-bridge", "linux-bridge"):
        return kind
    info = iface.get("linkinfo") or {}
    info_kind = (info.get("info_kind") or "").lower()
    if info_kind == "bridge":
        return "linux-bridge"
    if info_kind in ("openvswitch", "ovs-bridge"):
        return "ovs-bridge"
    if iface_name(iface) == "br-ex":
        return "ovs-bridge"
    return kind or "unknown"


def iface_addrs(iface):
    found = []
    ipv4 = iface.get("ipv4") or {}
    for addr in ipv4.get("address") or []:
        ip = addr.get("ip")
        prefix = addr.get("prefix-length")
        if ip and prefix is not None:
            found.append((ip, int(prefix)))
    for addr in iface.get("addr_info") or []:
        if addr.get("family") == "inet" and addr.get("local") and addr.get("prefixlen") is not None:
            found.append((addr["local"], int(addr["prefixlen"])))
    return found


def bridge_ports(iface):
    ports = []
    bridge = iface.get("bridge") or {}
    for port in bridge.get("port") or []:
        if isinstance(port, dict) and port.get("name"):
            ports.append(port["name"])
        elif isinstance(port, str):
            ports.append(port)
    return ports


def find_lab_iface(interfaces, net):
    """Return the bridge that carries an address in net, plus that address."""
    named = {iface_name(iface): iface for iface in interfaces}
    owners = []
    for iface in interfaces:
        for ip, prefix in iface_addrs(iface):
            try:
                if ipaddress.ip_address(ip) in net:
                    owners.append((iface, ip, prefix))
            except ValueError:
                continue
    if not owners:
        return None
    bridges = [owner for owner in owners if iface_kind(owner[0]) in ("ovs-bridge", "linux-bridge")]
    iface, ip, prefix = (bridges or owners)[0]
    kind = iface_kind(iface)
    if kind in ("ovs-bridge", "linux-bridge"):
        return {"iface": iface, "ip": ip, "prefix": prefix, "kind": kind}

    name = iface_name(iface)
    for other in interfaces:
        other_kind = iface_kind(other)
        if name in bridge_ports(other) and other_kind in ("ovs-bridge", "linux-bridge"):
            return {"iface": other, "ip": ip, "prefix": prefix, "kind": other_kind}
    master = iface.get("master")
    if master and master in named:
        master_kind = iface_kind(named[master])
        if master_kind in ("ovs-bridge", "linux-bridge"):
            return {"iface": named[master], "ip": ip, "prefix": prefix, "kind": master_kind}
    raise LabError(
        "%s has %s/%s and is not a bridge port. "
        "Refusing to move that address onto a new bridge."
        % (name, ip, prefix)
    )


def normalize_routes(routes_obj):
    items = []
    if isinstance(routes_obj, dict):
        for key in ("running", "config"):
            items.extend(routes_obj.get(key) or [])
    elif isinstance(routes_obj, list):
        items = routes_obj
    routes = []
    for route in items:
        routes.append(
            {
                "destination": route.get("destination") or route.get("dst") or "",
                "gateway": route.get("next-hop-address") or route.get("gateway") or "",
                "dev": route.get("next-hop-interface") or route.get("dev") or "",
            }
        )
    return routes


def gateway_for(routes, bridge):
    for route in routes:
        if route["destination"] in ("0.0.0.0/0", "default") and route["dev"] == bridge and route["gateway"]:
            return route["gateway"]
    return ""


def normalize_mappings(ovn):
    mappings = []
    for mapping in (ovn or {}).get("bridge-mappings") or []:
        localnet = mapping.get("localnet")
        bridge = mapping.get("bridge")
        state = (mapping.get("state") or "present").lower()
        if localnet and bridge and state != "absent":
            mappings.append({"localnet": localnet, "bridge": bridge})
    return mappings


def addresses_in(interfaces, net):
    found = []
    for iface in interfaces:
        for ip, _prefix in iface_addrs(iface):
            try:
                if ipaddress.ip_address(ip) in net:
                    found.append(ip)
            except ValueError:
                continue
    return found


def candidate_hosts(net, start, end):
    hosts = []
    for ip in net.hosts():
        if start <= (int(ip) & 0xFF) <= end:
            hosts.append(ip)
    return hosts


def choose_address(net, start, end, used, saved, requested, ping):
    if requested:
        if requested not in net:
            raise LabError("%s is outside %s" % (requested, net))
        if str(requested) in used:
            raise LabError("%s is already in use on a node or is the gateway" % requested)
        if ping(str(requested)) and str(requested) != saved:
            raise LabError("%s answers ping; choose a different ocp_lab_ip" % requested)
        return str(requested)
    if saved and saved not in used:
        try:
            if ipaddress.ip_address(saved) in net:
                return saved
        except ValueError:
            pass
    for ip in candidate_hosts(net, start, end):
        text = str(ip)
        if text in used or ping(text):
            continue
        return text
    raise LabError(
        "No free address in %s with the last octet between %s and %s" % (net, start, end)
    )


def mac_for(name, saved):
    if saved and re.fullmatch(r"02:[0-9a-f]{2}(:[0-9a-f]{2}){4}", saved.lower()):
        return saved.lower()
    digest = hashlib.sha1(name.encode()).hexdigest()
    pairs = [digest[i : i + 2] for i in range(0, 10, 2)]
    return "02:" + ":".join(pairs)


def nncp_name(node):
    raw = re.sub(r"[^a-z0-9.-]", "-", ("sap-kvm-lab-" + node).lower()).strip("-.")
    return raw[:253] or "sap-kvm-lab"


def resolve_attachment(nodes):
    kinds = {node["kind"] for node in nodes}
    if len(kinds) != 1:
        raise LabError("workers do not agree on the lab bridge type: %s" % ", ".join(sorted(kinds)))
    kind = kinds.pop()
    if kind == "linux-bridge":
        bridges = {node["bridge"] for node in nodes}
        if len(bridges) != 1:
            raise LabError("Linux bridge names differ across workers: %s" % ", ".join(sorted(bridges)))
        return {"mode": "bridge", "physical_network": "", "apply_nncp": False, "bridge": bridges.pop()}
    names = []
    for node in nodes:
        names.append({m["localnet"] for m in node["mappings"] if m["bridge"] == node["bridge"]})
    common = set.intersection(*names) if names else set()
    if common:
        return {
            "mode": "localnet",
            "physical_network": sorted(common)[0],
            "apply_nncp": False,
            "bridge": nodes[0]["bridge"],
        }
    return {
        "mode": "localnet",
        "physical_network": "sap-kvm-lab",
        "apply_nncp": True,
        "bridge": nodes[0]["bridge"],
    }


def parse_route_src(text):
    parts = text.split()
    if "src" not in parts:
        raise LabError("ip route get did not report a source address: %s" % text.strip())
    return parts[parts.index("src") + 1]


def bastion_route(src, net, gateway):
    if ipaddress.ip_address(src) in net:
        return ""
    if not gateway:
        raise LabError(
            "This host reaches the lab from %s, which is outside %s, "
            "and the worker has no gateway on the lab bridge." % (src, net)
        )
    return "%s/32 %s" % (src, gateway)


def ping(ip):
    proc = subprocess.run(
        ["ping", "-c", "1", "-W", "1", "-n", ip],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        check=False,
    )
    return proc.returncode == 0


def extract_json_array(text):
    start = text.find("[")
    end = text.rfind("]")
    if start < 0 or end < start:
        raise LabError("node debug did not return JSON: %s" % text[:400])
    return json.loads(text[start : end + 1])


def merge_iproute(addr_list, link_list):
    links = {item.get("ifname"): item for item in link_list}
    merged = []
    for addr in addr_list:
        link = links.get(addr.get("ifname")) or {}
        item = dict(link)
        item.update(addr)
        if "linkinfo" in link:
            item["linkinfo"] = link["linkinfo"]
        if "master" in link:
            item["master"] = link["master"]
        merged.append(item)
    return merged


def debug_node(node):
    script = "ip -j addr; printf '\\n---LINK---\\n'; ip -d -j link; printf '\\n---ROUTE---\\n'; ip -j route"
    sys.stderr.write("Reading addresses on %s with oc debug\n" % node)
    proc = oc(
        ["debug", "node/%s" % node, "--quiet", "--", "chroot", "/host", "bash", "-c", script],
        check=False,
        timeout=300,
    )
    if proc.returncode != 0:
        raise LabError("oc debug node/%s failed: %s" % (node, (proc.stderr or proc.stdout or "").strip()))
    parts = proc.stdout.split("---LINK---")
    if len(parts) != 2 or "---ROUTE---" not in parts[1]:
        raise LabError("oc debug node/%s returned unexpected output" % node)
    link_text, route_text = parts[1].split("---ROUTE---", 1)
    interfaces = merge_iproute(extract_json_array(parts[0]), extract_json_array(link_text))
    routes = normalize_routes(extract_json_array(route_text))
    return interfaces, routes, []


def load_nns():
    proc = oc(["get", "nodenetworkstates.nmstate.io", "-o", "json"], check=False, timeout=60)
    if proc.returncode != 0:
        return None
    payload = json.loads(proc.stdout)
    by_name = {}
    for item in payload.get("items") or []:
        current = (item.get("status") or {}).get("currentState") or {}
        by_name[item["metadata"]["name"]] = {
            "interfaces": current.get("interfaces") or [],
            "routes": normalize_routes(current.get("routes") or {}),
            "mappings": normalize_mappings(current.get("ovn") or {}),
        }
    return by_name


def node_records(net):
    payload = json.loads(oc(["get", "nodes", "-o", "json"], timeout=60).stdout)
    records = []
    considered = []
    for item in payload.get("items") or []:
        labels = (item.get("metadata") or {}).get("labels") or {}
        name = item["metadata"]["name"]
        if "node-role.kubernetes.io/master" in labels or "node-role.kubernetes.io/control-plane" in labels:
            continue
        ips = []
        for addr in (item.get("status") or {}).get("addresses") or []:
            if addr.get("type") == "InternalIP" and addr.get("address") and ":" not in addr["address"]:
                ips.append(addr["address"])
        considered.append("%s %s" % (name, ",".join(ips) or "no-ipv4"))
        if not any(ipaddress.ip_address(ip) in net for ip in ips):
            continue
        records.append(
            {
                "name": name,
                "hostname": labels.get("kubernetes.io/hostname") or name,
                "internal_ips": ips,
                "sap_vm_worker": "node-role.kubernetes.io/sap-vm-worker" in labels,
            }
        )
    labeled = [record for record in records if record["sap_vm_worker"]]
    if labeled:
        records = labeled
    if not records:
        raise LabError(
            "No worker has an address in %s. Nodes seen: %s" % (net, "; ".join(considered) or "none")
        )
    return records


def inspect_nodes(records, net):
    nns = load_nns()
    inspected = []
    for record in records:
        if nns is not None and record["name"] in nns:
            info = nns[record["name"]]
            interfaces = info["interfaces"]
            routes = info["routes"]
            mappings = info["mappings"]
        else:
            interfaces, routes, mappings = debug_node(record["name"])
        found = find_lab_iface(interfaces, net)
        if found is None:
            raise LabError(
                "%s lists an address in %s but that address is not on a host interface" % (record["name"], net)
            )
        bridge = iface_name(found["iface"])
        inspected.append(
            {
                "name": record["name"],
                "hostname": record["hostname"],
                "nncp_name": nncp_name(record["name"]),
                "bridge": bridge,
                "kind": found["kind"],
                "node_ip": found["ip"],
                "prefix": found["prefix"],
                "gateway": gateway_for(routes, bridge),
                "mappings": mappings,
                "used_ips": addresses_in(interfaces, net) + [
                    ip for ip in record["internal_ips"] if ipaddress.ip_address(ip) in net
                ],
            }
        )
    return inspected


def nmstate_installed():
    proc = oc(["get", "crd", "nodenetworkconfigurationpolicies.nmstate.io"], check=False, timeout=60)
    return proc.returncode == 0


def choose_mode(attachment, nmstate_ok):
    """Without NMState, an OVS bridge cannot grow a localnet mapping.

    Publish the address on the bridge and forward SSH with a Service
    externalIP. The worker's own address stays where it is.
    """
    if attachment["mode"] == "localnet" and attachment["apply_nncp"] and not nmstate_ok:
        sys.stderr.write(
            "NMState is not installed. Publishing the lab address on %s.\n" % attachment["bridge"]
        )
        return {
            "mode": "externalip",
            "physical_network": "",
            "apply_nncp": False,
            "bridge": attachment["bridge"],
        }
    return attachment


def running_image(node):
    proc = oc(
        ["get", "pods", "-A", "--field-selector", "spec.nodeName=%s" % node, "-o", "json"],
        timeout=90,
    )
    payload = json.loads(proc.stdout)
    ranked = []
    for pod in payload.get("items") or []:
        phase = ((pod.get("status") or {}).get("phase") or "")
        if phase not in ("Running", "Succeeded"):
            continue
        for container in (pod.get("spec") or {}).get("containers") or []:
            image = container.get("image") or ""
            low = image.lower()
            if not image or "pause" in low:
                continue
            score = 0
            if "ovn-kubernetes" in low or "/multus" in low or "multus-whereabouts" in low:
                score = 3
            elif "ubi" in low or "ose-cli" in low:
                score = 2
            elif "registry.redhat.io" in low:
                score = 1
            ranked.append((score, image))
    if not ranked:
        raise LabError("no container image on %s can hold the lab address" % node)
    ranked.sort(key=lambda item: item[0], reverse=True)
    return ranked[0][1]


def allow_external_cidr(cidr):
    net = ipaddress.ip_network(cidr, strict=False)
    proc = oc(["get", "networks.operator.openshift.io", "cluster", "-o", "json"], timeout=60)
    policy = (((json.loads(proc.stdout).get("spec") or {}).get("externalIP") or {}).get("policy") or {})
    allowed = list(policy.get("allowedCIDRs") or [])
    for item in allowed:
        try:
            if net.subnet_of(ipaddress.ip_network(item, strict=False)):
                return False
        except ValueError:
            continue
    for item in policy.get("rejectedCIDRs") or []:
        try:
            rejected = ipaddress.ip_network(item, strict=False)
        except ValueError:
            continue
        if net.subnet_of(rejected) or rejected.subnet_of(net) or net.overlaps(rejected):
            raise LabError("externalIP policy rejects %s" % cidr)
    allowed.append(str(net))
    patch = {"spec": {"externalIP": {"policy": {"allowedCIDRs": allowed}}}}
    oc(
        ["patch", "networks.operator.openshift.io", "cluster", "--type=merge", "-p", json.dumps(patch)],
        timeout=60,
    )
    return True


def read_configmap(namespace, name):
    proc = oc(["get", "configmap", name, "-n", namespace, "-o", "json"], check=False, timeout=60)
    if proc.returncode != 0:
        return {}
    return (json.loads(proc.stdout).get("data") or {})


def write_configmap(namespace, name, data):
    lines = [
        "apiVersion: v1",
        "kind: ConfigMap",
        "metadata:",
        "  name: %s" % name,
        "  namespace: %s" % namespace,
        "data:",
    ]
    for key, value in data.items():
        lines.append("  %s: %s" % (key, json.dumps(str(value))))
    oc(["apply", "-f", "-"], stdin="\n".join(lines) + "\n", timeout=60)


def same(values, label):
    unique = {value for value in values if value not in ("", None)}
    if len(unique) > 1:
        raise LabError("workers do not agree on %s: %s" % (label, ", ".join(sorted(map(str, unique)))))
    return unique.pop() if unique else ""


def main():
    cidr = os.environ.get("OCP_LAB_CIDR", "").strip()
    if not cidr:
        raise LabError("OCP_LAB_CIDR is empty")
    net = ipaddress.ip_network(cidr, strict=False)
    try:
        start = int(os.environ.get("OCP_LAB_IP_START", "200"))
        end = int(os.environ.get("OCP_LAB_IP_END", "250"))
    except ValueError as exc:
        raise LabError("ocp_lab_ip_start and ocp_lab_ip_end must be integers") from exc
    if not 1 <= start <= end <= 254:
        raise LabError("ocp_lab_ip_start and ocp_lab_ip_end must be within 1..254")
    requested_raw = os.environ.get("OCP_LAB_IP", "").strip()
    try:
        requested = ipaddress.ip_address(requested_raw) if requested_raw else None
    except ValueError as exc:
        raise LabError("ocp_lab_ip must be an address without a prefix, not %s" % requested_raw) from exc
    namespace = os.environ["OCP_NAMESPACE"]
    vm_name = os.environ["OCP_VM_NAME"]

    nodes = inspect_nodes(node_records(net), net)
    prefixes = {node["prefix"] for node in nodes}
    if len(prefixes) != 1:
        raise LabError("workers do not agree on the lab prefix: %s" % ", ".join(map(str, sorted(prefixes))))
    prefix = prefixes.pop()
    gateway = same([node["gateway"] for node in nodes], "the lab gateway")
    attachment = choose_mode(resolve_attachment(nodes), nmstate_installed())

    used = set()
    for node in nodes:
        used.update(node["used_ips"])
    if gateway:
        used.add(gateway)
    route_target = nodes[0]["node_ip"]
    route = subprocess.run(
        ["ip", "-4", "route", "get", route_target],
        text=True,
        capture_output=True,
        check=False,
    )
    if route.returncode != 0:
        raise LabError("this host has no route to %s: %s" % (route_target, (route.stderr or "").strip()))
    bastion_src = parse_route_src(route.stdout)
    if ipaddress.ip_address(bastion_src) in net:
        used.add(bastion_src)

    config_name = vm_name + "-lab-ip"
    saved = read_configmap(namespace, config_name)
    chosen = choose_address(net, start, end, used, saved.get("ip", ""), requested, ping)
    mac = mac_for(vm_name, saved.get("mac", ""))
    route_text = bastion_route(bastion_src, net, gateway)
    data = {
        "ip": chosen,
        "prefix": prefix,
        "mac": mac,
        "gateway": gateway,
        "mode": attachment["mode"],
    }
    holder_image = ""
    if attachment["mode"] == "externalip":
        allow_external_cidr(str(net))
        holder_image = running_image(nodes[0]["name"])
    changed = any(saved.get(key) != str(value) for key, value in data.items())
    write_configmap(namespace, config_name, data)

    public_nodes = []
    for node in nodes:
        public_nodes.append(
            {
                "name": node["name"],
                "hostname": node["hostname"],
                "nncp_name": node["nncp_name"],
                "bridge": node["bridge"],
                "mappings": node["mappings"],
            }
        )
    json.dump(
        {
            "ip": chosen,
            "prefix": prefix,
            "mac": mac,
            "gateway": gateway,
            "mode": attachment["mode"],
            "physical_network": attachment["physical_network"],
            "apply_nncp": attachment["apply_nncp"],
            "bridge": attachment["bridge"],
            "bastion_src": bastion_src,
            "bastion_route": route_text,
            "configmap": config_name,
            "changed": changed,
            "holder_image": holder_image,
            "nodes": public_nodes,
        },
        sys.stdout,
    )
    sys.stdout.write("\n")


def self_check():
    net = ipaddress.ip_network("198.19.28.0/24")
    br_ex = {
        "name": "br-ex",
        "type": "ovs-bridge",
        "ipv4": {"address": [{"ip": "198.19.28.10", "prefix-length": 24}]},
        "bridge": {"port": [{"name": "ens1f0"}]},
    }
    found = find_lab_iface([br_ex, {"name": "ens1f0", "type": "ethernet"}], net)
    assert found["kind"] == "ovs-bridge" and iface_name(found["iface"]) == "br-ex"
    assert found["prefix"] == 24

    port = {
        "name": "ens1f0",
        "type": "ethernet",
        "ipv4": {"address": [{"ip": "198.19.28.10", "prefix-length": 24}]},
    }
    found = find_lab_iface([port, br_ex], net)
    assert iface_name(found["iface"]) == "br-ex"

    bare = {
        "name": "ens1f0",
        "type": "ethernet",
        "ipv4": {"address": [{"ip": "198.19.28.10", "prefix-length": 23}]},
    }
    try:
        find_lab_iface([bare], net)
    except LabError:
        pass
    else:
        raise AssertionError("bare ethernet should be refused")

    iproute = merge_iproute(
        [{"ifname": "br-ex", "addr_info": [{"family": "inet", "local": "198.19.28.10", "prefixlen": 24}]}],
        [{"ifname": "br-ex", "linkinfo": {"info_kind": "openvswitch"}, "master": ""}],
    )
    found = find_lab_iface(iproute, net)
    assert found["kind"] == "ovs-bridge"

    used = {"198.19.28.10", "198.19.28.1"}
    calls = []

    def fake_ping(ip):
        calls.append(ip)
        return ip == "198.19.28.200"

    chosen = choose_address(net, 200, 202, used, "", None, fake_ping)
    assert chosen == "198.19.28.201", chosen
    reused = choose_address(net, 200, 202, used, "198.19.28.200", None, fake_ping)
    assert reused == "198.19.28.200"
    forced = choose_address(net, 200, 202, used, "", ipaddress.ip_address("198.19.28.50"), lambda _ip: False)
    assert forced == "198.19.28.50"

    nodes = [
        {
            "bridge": "br-ex",
            "kind": "ovs-bridge",
            "mappings": [{"localnet": "physnet", "bridge": "br-ex"}],
        }
    ]
    attachment = resolve_attachment(nodes)
    assert attachment["apply_nncp"] is False and attachment["physical_network"] == "physnet"
    nodes[0]["mappings"] = []
    attachment = resolve_attachment(nodes)
    assert attachment["apply_nncp"] is True and attachment["physical_network"] == "sap-kvm-lab"
    external = choose_mode(attachment, False)
    assert external["mode"] == "externalip" and external["apply_nncp"] is False
    kept = choose_mode(attachment, True)
    assert kept["mode"] == "localnet" and kept["apply_nncp"] is True

    assert parse_route_src("198.19.28.10 dev br0 src 198.19.28.8 uid 0") == "198.19.28.8"
    assert bastion_route("198.19.28.8", net, "198.19.28.1") == ""
    assert bastion_route("10.0.0.5", net, "198.19.28.1") == "10.0.0.5/32 198.19.28.1"
    assert mac_for("sap-kvm-vm", "") == mac_for("sap-kvm-vm", "")
    assert mac_for("sap-kvm-vm", "02:aa:bb:cc:dd:ee") == "02:aa:bb:cc:dd:ee"
    assert gateway_for(
        [{"destination": "0.0.0.0/0", "gateway": "198.19.28.1", "dev": "br-ex"}],
        "br-ex",
    ) == "198.19.28.1"
    print("ok")


if __name__ == "__main__":
    if "--self-check" in sys.argv:
        self_check()
    else:
        try:
            main()
        except LabError as exc:
            sys.stderr.write(str(exc) + "\n")
            sys.exit(1)
