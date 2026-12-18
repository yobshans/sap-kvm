#!/usr/bin/env python3
"""Choose the worker that gives up its NVMe.

An explicit node is kept. Otherwise a later run stays on the worker that
already has this guest: the root ConfigMap, the root PV, or the single
node in the NVMe pool. The first run takes the first Ready worker that
has no running virtual machine and no Ceph OSD.

Prints one JSON object: node, reason. Exits 1 when no worker qualifies.
"""
import json
import os
import subprocess
import sys

ROLE_PREFIX = "node-role.kubernetes.io/"


def _name(obj):
    return ((obj or {}).get("metadata") or {}).get("name") or ""


def _items(listing):
    if not listing:
        return []
    return listing.get("items") or []


def parse_nodes(listing):
    nodes = []
    for item in _items(listing):
        labels = ((item.get("metadata") or {}).get("labels")) or {}
        ready = False
        for cond in ((item.get("status") or {}).get("conditions")) or []:
            if cond.get("type") == "Ready" and cond.get("status") == "True":
                ready = True
        nodes.append(
            {
                "name": _name(item),
                "hostname": labels.get("kubernetes.io/hostname") or _name(item),
                "labels": labels,
                "ready": ready,
            }
        )
    return nodes


def parse_vmis(listing):
    found = []
    for item in _items(listing):
        status = item.get("status") or {}
        found.append(
            {
                "name": _name(item),
                "node": status.get("nodeName") or "",
                "phase": status.get("phase") or "",
            }
        )
    return found


def parse_pods(listing):
    found = []
    for item in _items(listing):
        found.append(
            {
                "name": _name(item),
                "node": ((item.get("spec") or {}).get("nodeName")) or "",
                "phase": ((item.get("status") or {}).get("phase")) or "",
            }
        )
    return found


def pv_hostname(pv):
    if not pv:
        return ""
    terms = (
        (((pv.get("spec") or {}).get("nodeAffinity") or {}).get("required") or {}).get(
            "nodeSelectorTerms"
        )
    ) or []
    for term in terms:
        for expr in term.get("matchExpressions") or []:
            if expr.get("key") != "kubernetes.io/hostname":
                continue
            values = expr.get("values") or []
            if values:
                return values[0]
    return ""


def configmap_node(configmap):
    if not configmap:
        return ""
    return (((configmap.get("data") or {}).get("node")) or "").strip().strip('"')


def _same(node, wanted):
    return bool(wanted) and wanted in (node["name"], node["hostname"])


def _control_plane(node):
    labels = node["labels"]
    return (ROLE_PREFIX + "master") in labels or (ROLE_PREFIX + "control-plane") in labels


def running_vm_nodes(vmis, pods):
    busy = set()
    for vmi in vmis:
        if vmi.get("phase") == "Running" and vmi.get("node"):
            busy.add(vmi["node"])
    for pod in pods:
        if pod.get("phase") == "Running" and pod.get("node"):
            busy.add(pod["node"])
    return busy


def choose(nodes, vmis, pods, osds, remembered="", role="sap-vm-nvme", pin=""):
    """Return {node, reason}. remembered and pin are hostnames."""
    by_name = {node["name"]: node for node in nodes if node.get("name")}
    busy = running_vm_nodes(vmis, pods)
    osd_nodes = {item.get("node") for item in osds if item.get("node")}

    def known(wanted):
        for node in nodes:
            if _same(node, wanted):
                return node
        return None

    if remembered:
        node = known(remembered)
        if node is None:
            raise SystemExit("Remembered NVMe worker %s is not a node." % remembered)
        if pin and not _same(node, pin):
            raise SystemExit(
                "This guest already uses %s, and ocp_node_selector pins %s."
                % (node["name"], pin)
            )
        return {"node": node["name"], "reason": "this guest already uses this worker"}

    role_label = ROLE_PREFIX + role
    pooled = [node for node in nodes if role_label in node["labels"]]
    if len(pooled) == 1 and (not pin or _same(pooled[0], pin)):
        return {"node": pooled[0]["name"], "reason": "already in the %s pool" % role}

    ready = []
    for node in nodes:
        if not node.get("ready") or _control_plane(node):
            continue
        if (ROLE_PREFIX + "worker") not in node["labels"]:
            continue
        if pin and not _same(node, pin):
            continue
        ready.append(node)
    ready.sort(key=lambda node: node["name"])

    skipped = []
    chosen = None
    for node in ready:
        if node["name"] in busy or node["hostname"] in busy:
            skipped.append("%s has a running VM" % node["name"])
            continue
        if node["name"] in osd_nodes or node["hostname"] in osd_nodes:
            skipped.append("%s still runs a Ceph OSD" % node["name"])
            continue
        chosen = node
        break
    if chosen is None:
        detail = "; ".join(skipped) if skipped else "no Ready worker"
        raise SystemExit(
            "No Ready worker without a running VM. %s. "
            "Set ocp_nvme_node to the worker that should give up its NVMe." % detail
        )
    return {"node": chosen["name"], "reason": "no VM is running on this worker"}


def _oc_json(oc, args, required=False):
    proc = subprocess.run(
        [oc, *args],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        if required:
            detail = proc.stderr.strip() or proc.stdout.strip() or "oc failed"
            raise SystemExit(detail)
        return None
    text = proc.stdout.strip()
    if not text:
        return None
    return json.loads(text)


def remember_from_cluster(oc, namespace, vm_name):
    configmap = _oc_json(
        oc, ["get", "configmap", vm_name + "-root-disk", "-n", namespace, "-o", "json"]
    )
    node = configmap_node(configmap)
    if node:
        return node
    pv = _oc_json(oc, ["get", "pv", vm_name + "-root-disk", "-o", "json"])
    return pv_hostname(pv)


def main():
    oc = os.environ.get("OCP_OC") or "oc"
    namespace = os.environ.get("OCP_NAMESPACE") or "sap-vm"
    vm_name = os.environ.get("OCP_VM_NAME") or "sap-kvm-vm"
    role = os.environ.get("OCP_NVME_ROLE") or "sap-vm-nvme"
    ceph_namespace = os.environ.get("OCP_CEPH_NAMESPACE") or "openshift-storage"
    pin = (os.environ.get("OCP_NODE_PIN") or "").strip()
    remembered = remember_from_cluster(oc, namespace, vm_name)
    nodes = parse_nodes(_oc_json(oc, ["get", "nodes", "-o", "json"], required=True))
    vmis = parse_vmis(_oc_json(oc, ["get", "vmi", "-A", "-o", "json"], required=True) or {"items": []})
    pods = parse_pods(
        _oc_json(
            oc,
            ["get", "pods", "-A", "-l", "kubevirt.io=virt-launcher", "-o", "json"],
            required=True,
        )
        or {"items": []}
    )
    osds = parse_pods(
        _oc_json(
            oc,
            [
                "get",
                "pods",
                "-n",
                ceph_namespace,
                "-l",
                "app=rook-ceph-osd",
                "-o",
                "json",
            ],
        )
        or {"items": []}
    )
    if not nodes:
        raise SystemExit("oc get nodes returned nothing.")
    print(json.dumps(choose(nodes, vmis, pods, osds, remembered, role, pin)))


def self_check():
    def node(name, ready=True, worker=True, extra=None):
        labels = {}
        if worker:
            labels["node-role.kubernetes.io/worker"] = ""
        labels["kubernetes.io/hostname"] = name
        if extra:
            labels.update(extra)
        return {"name": name, "hostname": name, "labels": labels, "ready": ready}

    nodes = [node("f19-h15-000-r640"), node("f19-h13-000-r640"), node("f19-h14-000-r640")]
    vmis = []
    pods = []
    osds = []
    got = choose(nodes, vmis, pods, osds)
    assert got["node"] == "f19-h13-000-r640", got

    vmis = [{"name": "other", "node": "f19-h13-000-r640", "phase": "Running"}]
    got = choose(nodes, vmis, pods, osds)
    assert got["node"] == "f19-h14-000-r640", got

    vmis = [{"name": "other", "node": "f19-h13-000-r640", "phase": "Failed"}]
    pods = [{"name": "virt-launcher-other", "node": "f19-h14-000-r640", "phase": "Running"}]
    got = choose(nodes, vmis, pods, osds)
    assert got["node"] == "f19-h13-000-r640", got

    got = choose(nodes, [{"name": "sap", "node": "f19-h13-000-r640", "phase": "Running"}], [], [], remembered="f19-h13-000-r640")
    assert got["node"] == "f19-h13-000-r640", got
    assert "already uses" in got["reason"], got

    labeled = [
        node("f19-h14-000-r640"),
        node("f19-h13-000-r640", extra={"node-role.kubernetes.io/sap-vm-nvme": ""}),
    ]
    got = choose(labeled, [{"name": "sap", "node": "f19-h13-000-r640", "phase": "Running"}], [], [])
    assert got["node"] == "f19-h13-000-r640", got

    osds = [{"name": "osd-0", "node": "f19-h13-000-r640", "phase": "Running"}]
    got = choose(nodes, [], [], osds)
    assert got["node"] == "f19-h14-000-r640", got

    got = choose(
        nodes,
        [{"name": "a", "node": "f19-h13-000-r640", "phase": "Running"}],
        [],
        [],
        pin="f19-h15-000-r640",
    )
    assert got["node"] == "f19-h15-000-r640", got

    masters = [
        node("master", extra={"node-role.kubernetes.io/master": ""}),
        node("f19-h15-000-r640"),
    ]
    got = choose(masters, [], [], [])
    assert got["node"] == "f19-h15-000-r640", got

    busy = [
        {"name": "a", "node": "f19-h13-000-r640", "phase": "Running"},
        {"name": "b", "node": "f19-h14-000-r640", "phase": "Running"},
        {"name": "c", "node": "f19-h15-000-r640", "phase": "Running"},
    ]
    try:
        choose(nodes, busy, [], [])
    except SystemExit as err:
        assert "No Ready worker" in str(err), err
    else:
        raise SystemExit("every worker running a VM must fail")

    pv = {
        "spec": {
            "nodeAffinity": {
                "required": {
                    "nodeSelectorTerms": [
                        {
                            "matchExpressions": [
                                {
                                    "key": "kubernetes.io/hostname",
                                    "operator": "In",
                                    "values": ["f19-h15-000-r640"],
                                }
                            ]
                        }
                    ]
                }
            }
        }
    }
    assert pv_hostname(pv) == "f19-h15-000-r640"
    assert configmap_node({"data": {"node": "f19-h13-000-r640"}}) == "f19-h13-000-r640"
    assert configmap_node(None) == ""
    print("ok")


if __name__ == "__main__":
    if "--self-check" in sys.argv:
        self_check()
    else:
        main()
