#!/usr/bin/env python3
"""Drop OpenShift Virtualization boot sources other than the guest image.

The importer keeps one whole-disk volume per enabled image. This guest uses
one image. Other DataImportCrons are disabled on the HyperConverged object
so they are not recreated, then their images are deleted.

apply exits 0 when only the kept image remains, 2 when another pass is
needed, and 1 on a command failure.
"""
import json
import os
import subprocess
import sys

ENABLE = "dataimportcrontemplate.kubevirt.io/enable"
CRON_SUFFIX = "-image-cron"


def _name(obj):
    return ((obj.get("metadata") or {}).get("name")) or ""


def _items(listing):
    if not listing:
        return []
    return listing.get("items") or []


def cron_source(cron):
    managed = ((cron.get("spec") or {}).get("managedDataSource")) or ""
    if managed:
        return managed
    name = _name(cron)
    if name.endswith(CRON_SUFFIX):
        return name[: -len(CRON_SUFFIX)]
    return ""


def keeps_image(name, keep):
    return name == keep or name.startswith(keep + "-")


def keeps_cron(name, source, keep):
    return source == keep or name == keep + CRON_SUFFIX


def plan(keep, hco, crons, datasources, data_volumes, pvcs, pvs=None):
    spec = (hco or {}).get("spec") or {}
    original = spec.get("dataImportCronTemplates")
    templates = json.loads(json.dumps(original or []))
    index = {}
    for i, item in enumerate(templates):
        name = _name(item)
        if name:
            index[name] = i

    def ensure_disabled(name):
        if not name or keeps_cron(name, "", keep) or name == keep + CRON_SUFFIX:
            return False
        if name.endswith(CRON_SUFFIX) and name[: -len(CRON_SUFFIX)] == keep:
            return False
        item = templates[index[name]] if name in index else None
        if item is None:
            templates.append({
                "metadata": {
                    "name": name,
                    "annotations": {ENABLE: "false"},
                }
            })
            index[name] = len(templates) - 1
            return True
        annotations = item.setdefault("metadata", {}).setdefault("annotations", {})
        if annotations.get(ENABLE) == "false":
            return False
        annotations[ENABLE] = "false"
        return True

    changed = False
    cron_names = []
    sources = set()
    for cron in _items(crons):
        name = _name(cron)
        source = cron_source(cron)
        if keeps_cron(name, source, keep):
            continue
        if name:
            cron_names.append(name)
            if ensure_disabled(name):
                changed = True
        if source and source != keep:
            sources.add(source)

    for item in list(templates):
        name = _name(item)
        if name.endswith(CRON_SUFFIX) and ensure_disabled(name):
            changed = True

    for ds in _items(datasources):
        name = _name(ds)
        if name and name != keep:
            sources.add(name)
    sources.discard(keep)

    protected = set()
    for ds in _items(datasources):
        if _name(ds) != keep:
            continue
        pvc = (((ds.get("spec") or {}).get("source") or {}).get("pvc") or {}).get("name") or ""
        if pvc:
            protected.add(pvc)

    def unwanted(name):
        if not name or name in protected or keeps_image(name, keep):
            return False
        return any(name == src or name.startswith(src + "-") for src in sources)

    pvc_names = set()
    dv_names = set()
    for ds in _items(datasources):
        if _name(ds) not in sources:
            continue
        pvc = (((ds.get("spec") or {}).get("source") or {}).get("pvc") or {}).get("name") or ""
        if unwanted(pvc):
            pvc_names.add(pvc)
            dv_names.add(pvc)
    for pvc in _items(pvcs):
        name = _name(pvc)
        if unwanted(name):
            pvc_names.add(name)
            dv_names.add(name)
    for dv in _items(data_volumes):
        name = _name(dv)
        if unwanted(name):
            dv_names.add(name)

    patch = None
    if changed or json.dumps(templates, sort_keys=True) != json.dumps(original or [], sort_keys=True):
        # add replaces an existing object member and creates a missing one.
        if json.dumps(templates, sort_keys=True) != json.dumps(original or [], sort_keys=True):
            patch = [{
                "op": "add",
                "path": "/spec/dataImportCronTemplates",
                "value": templates,
            }]

    pv_names = set()
    for pv in _items(pvs):
        claim = ((pv.get("spec") or {}).get("claimRef") or {}).get("name") or ""
        if unwanted(claim):
            pv_names.add(_name(pv))

    def scrub(names):
        return sorted(n for n in names if n and n not in protected and not keeps_image(n, keep))

    return {
        "patch": patch,
        "delete": {
            "dataimportcron.cdi.kubevirt.io": scrub(cron_names),
            "datasource.cdi.kubevirt.io": scrub(sources),
            "datavolume.cdi.kubevirt.io": scrub(dv_names),
            "persistentvolumeclaim": scrub(pvc_names),
            "persistentvolume": scrub(pv_names),
        },
    }


def summary(keep, result):
    bits = []
    if result.get("patch"):
        names = []
        for item in result["patch"][0]["value"]:
            name = _name(item)
            annotations = ((item.get("metadata") or {}).get("annotations") or {})
            if annotations.get(ENABLE) == "false":
                names.append(name)
        if names:
            bits.append("imports " + ", ".join(names))
    for kind, names in result["delete"].items():
        if names:
            bits.append(kind.split(".", 1)[0] + " " + ", ".join(names))
    if not bits:
        return "boot sources already limited to %s" % keep
    return "removed " + "; ".join(bits)


def _oc(args, check):
    cmd = [os.environ.get("OCP_OC", "oc"), *args]
    proc = subprocess.run(cmd, input=None, capture_output=True)
    if check and proc.returncode != 0:
        sys.stderr.write(proc.stderr.decode() or proc.stdout.decode())
        raise SystemExit(1)
    return proc


def _get(kind, namespace):
    proc = _oc(["get", kind, "-n", namespace, "-o", "json"], check=True)
    return json.loads(proc.stdout.decode() or "{}")


def apply_once():
    keep = os.environ["OCP_OS_DATASOURCE"]
    image_ns = os.environ["OCP_OS_NAMESPACE"]
    hco_ns = os.environ["OCP_HCO_NAMESPACE"]
    hco_name = os.environ["OCP_HCO_NAME"]

    def current():
        return plan(
            keep,
            json.loads(_oc(
                ["get", "hyperconverged.hco.kubevirt.io", hco_name, "-n", hco_ns, "-o", "json"],
                check=True,
            ).stdout.decode()),
            _get("dataimportcron.cdi.kubevirt.io", image_ns),
            _get("datasource.cdi.kubevirt.io", image_ns),
            _get("datavolume.cdi.kubevirt.io", image_ns),
            _get("persistentvolumeclaim", image_ns),
            json.loads(_oc(["get", "persistentvolume", "-o", "json"], check=True).stdout.decode()),
        )

    result = current()
    acted = False
    if result["patch"]:
        proc = _oc([
            "patch", "hyperconverged.hco.kubevirt.io", hco_name, "-n", hco_ns,
            "--type=json", "--patch", json.dumps(result["patch"]),
        ], check=False)
        if proc.returncode != 0:
            sys.stderr.write(proc.stderr.decode() or proc.stdout.decode())
            raise SystemExit(1)
        acted = True
    for kind, names in result["delete"].items():
        if not names:
            continue
        cmd = ["delete", "--ignore-not-found", "--wait=true", "--timeout=60s", kind, *names]
        if kind != "persistentvolume":
            cmd[1:1] = ["-n", image_ns]
        proc = _oc(cmd, check=False)
        if proc.returncode != 0:
            sys.stderr.write(proc.stderr.decode() or proc.stdout.decode())
        acted = True
    again = current()
    text = summary(keep, result if acted else again)
    print(text)
    pending = again["patch"] or any(again["delete"].values())
    if pending:
        return 2
    return 0


def self_check():
    keep = "rhel10"
    hco = {"spec": {"dataImportCronTemplates": [
        {"metadata": {"name": "custom-cron", "annotations": {"a": "b"}}, "spec": {"schedule": "0 * * * *"}},
        {"metadata": {"name": "rhel9-image-cron", "annotations": {"keep": "yes"}}, "spec": {"schedule": "1 1 * * *"}},
        {"metadata": {"name": "rhel10-image-cron"}, "spec": {"managedDataSource": "rhel10", "schedule": "0 */12 * * *"}},
    ]}}
    crons = {"items": [
        {"metadata": {"name": "rhel10-image-cron"}, "spec": {"managedDataSource": "rhel10"}},
        {"metadata": {"name": "rhel9-image-cron"}, "spec": {"managedDataSource": "rhel9"}},
        {"metadata": {"name": "centos-stream10-image-cron"}, "spec": {"managedDataSource": "centos-stream10"}},
    ]}
    datasources = {"items": [
        {"metadata": {"name": "rhel10"}, "spec": {"source": {"pvc": {"name": "golden-rhel"}}}},
        {"metadata": {"name": "rhel9"}, "spec": {"source": {"pvc": {"name": "rhel9-def"}}}},
    ]}
    pvcs = {"items": [
        {"metadata": {"name": "golden-rhel"}},
        {"metadata": {"name": "rhel10-abc"}},
        {"metadata": {"name": "rhel9-def"}},
        {"metadata": {"name": "centos-stream10-fff"}},
    ]}
    dvs = {"items": [
        {"metadata": {"name": "rhel10-abc"}},
        {"metadata": {"name": "rhel9-def"}},
    ]}
    pvs = {"items": [
        {"metadata": {"name": "local-pv-rhel10"}, "spec": {"claimRef": {"name": "golden-rhel"}}},
        {"metadata": {"name": "local-pv-rhel9"}, "spec": {"claimRef": {"name": "rhel9-def"}}},
    ]}
    result = plan(keep, hco, crons, datasources, dvs, pvcs, pvs)
    by_name = {_name(item): item for item in result["patch"][0]["value"]}
    if by_name["custom-cron"]["spec"]["schedule"] != "0 * * * *":
        raise SystemExit("custom cron was changed")
    if by_name["rhel10-image-cron"].get("metadata", {}).get("annotations", {}).get(ENABLE) == "false":
        raise SystemExit("rhel10 import was disabled")
    rhel9 = by_name["rhel9-image-cron"]
    if rhel9["spec"]["schedule"] != "1 1 * * *":
        raise SystemExit("rhel9 schedule was dropped")
    if rhel9["metadata"]["annotations"].get("keep") != "yes":
        raise SystemExit("rhel9 annotation was dropped")
    if rhel9["metadata"]["annotations"].get(ENABLE) != "false":
        raise SystemExit("rhel9 import was not disabled")
    if by_name["centos-stream10-image-cron"]["metadata"]["annotations"].get(ENABLE) != "false":
        raise SystemExit("centos import was not disabled")
    delete = result["delete"]
    for kind, names in delete.items():
        for name in names:
            if keeps_image(name, keep) or name == "golden-rhel":
                raise SystemExit("kept image listed for deletion: %s %s" % (kind, name))
    if "rhel9-image-cron" not in delete["dataimportcron.cdi.kubevirt.io"]:
        raise SystemExit("rhel9 cron missing from delete list")
    if "rhel10-image-cron" in delete["dataimportcron.cdi.kubevirt.io"]:
        raise SystemExit("rhel10 cron was listed for deletion")
    if delete["datasource.cdi.kubevirt.io"] != ["centos-stream10", "rhel9"]:
        raise SystemExit("datasource delete list: %s" % delete["datasource.cdi.kubevirt.io"])
    if "golden-rhel" in delete["persistentvolumeclaim"] or "rhel10-abc" in delete["persistentvolumeclaim"]:
        raise SystemExit("rhel10 volumes were listed for deletion")
    if "rhel9-def" not in delete["persistentvolumeclaim"] or "centos-stream10-fff" not in delete["persistentvolumeclaim"]:
        raise SystemExit("unused volumes were kept")
    if delete["persistentvolume"] != ["local-pv-rhel9"]:
        raise SystemExit("pv delete list: %s" % delete["persistentvolume"])

    clean = plan(keep, {"spec": {"dataImportCronTemplates": result["patch"][0]["value"]}}, {"items": []}, {"items": [
        {"metadata": {"name": "rhel10"}, "spec": {"source": {"pvc": {"name": "rhel10-abc"}}}},
    ]}, {"items": []}, {"items": [{"metadata": {"name": "rhel10-abc"}}]}, {"items": [
        {"metadata": {"name": "local-pv-rhel10"}, "spec": {"claimRef": {"name": "rhel10-abc"}}},
    ]})
    if clean["patch"] or any(clean["delete"].values()):
        raise SystemExit("already-limited cluster was not a no-op: %s" % clean)
    if not summary(keep, clean).startswith("boot sources already limited"):
        raise SystemExit("clean summary was %s" % summary(keep, clean))
    print("ok")


def main():
    if len(sys.argv) == 2 and sys.argv[1] == "--self-check":
        self_check()
        return
    if len(sys.argv) == 2 and sys.argv[1] == "apply":
        raise SystemExit(apply_once())
    sys.stderr.write("usage: openshift_boot_sources.py apply | --self-check\n")
    raise SystemExit(1)


if __name__ == "__main__":
    main()
