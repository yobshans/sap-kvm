#!/usr/bin/env python3
"""Find the container image URL for the guest OS disk.

Cloning the DataSource copies the whole local disk that holds that image.
The root volume is a registry import instead. pull is always node: a pod
pull asks CDI for a filesystem scratch volume the size of the target, and
the PERC disk class cannot provision one. Node pull converts the image
onto the block device through the worker's container runtime.

Prints one JSON object: url, pull, secret, detail. Exits 1 when oc cannot
be run. An empty url is still exit 0; the play refuses to clone.
"""
import json
import os
import subprocess
import sys

ENDPOINT = "cdi.kubevirt.io/storage.import.endpoint"
SECRET = "cdi.kubevirt.io/storage.import.secretName"
SOURCE = "cdi.kubevirt.io/storage.import.source"
CRON_SUFFIX = "-image-cron"


def _name(obj):
    return ((obj or {}).get("metadata") or {}).get("name") or ""


def _items(listing):
    if not listing:
        return []
    return listing.get("items") or []


def _normalize_url(url):
    url = (url or "").strip()
    if not url or any(ch.isspace() for ch in url):
        return ""
    if "://" not in url:
        url = "docker://" + url
    return url


def _secret_name(value):
    if isinstance(value, dict):
        value = value.get("name") or ""
    if not isinstance(value, str):
        return ""
    return value.strip()


def from_registry(reg):
    if isinstance(reg, str):
        url = _normalize_url(reg)
        if not url:
            return None
        return {"url": url, "secret": ""}
    if not isinstance(reg, dict):
        return None
    url = _normalize_url(reg.get("url") or "")
    if not url:
        return None
    return {"url": url, "secret": _secret_name(reg.get("secretRef"))}


def from_object(obj):
    spec = (obj or {}).get("spec") or {}
    sources = [
        ((spec.get("template") or {}).get("spec") or {}).get("source") or {},
        spec.get("source") or {},
    ]
    for source in sources:
        found = from_registry((source or {}).get("registry"))
        if found:
            return found
    return None


def from_annotations(obj):
    ann = ((obj or {}).get("metadata") or {}).get("annotations") or {}
    source = ann.get(SOURCE) or ""
    if source and source != "registry":
        return None
    url = _normalize_url(ann.get(ENDPOINT) or "")
    if not url:
        return None
    if source != "registry" and not url.startswith(("docker://", "oci://")):
        return None
    return {"url": url, "secret": _secret_name(ann.get(SECRET))}


def _cron_source(cron):
    managed = ((cron.get("spec") or {}).get("managedDataSource")) or ""
    if managed:
        return managed
    name = _name(cron)
    if name.endswith(CRON_SUFFIX):
        return name[: -len(CRON_SUFFIX)]
    return ""


def _keeps_cron(name, source, keep):
    return source == keep or name == keep + CRON_SUFFIX


def _keeps_volume(name, keep):
    return name == keep or name.startswith(keep + "-")


def _finish(found):
    return {
        "url": found["url"],
        "pull": "node",
        "secret": found.get("secret") or "",
        "detail": "",
    }


def discover(keep, datasource, source_pvc, source_dv, crons, hco, data_volumes):
    pvc = ((((datasource or {}).get("spec") or {}).get("source") or {}).get("pvc") or {})
    pvc_name = pvc.get("name") or ""

    for found in (from_annotations(source_pvc), from_object(source_dv), from_annotations(source_dv)):
        if found:
            return _finish(found)

    for cron in _items(crons):
        if not _keeps_cron(_name(cron), _cron_source(cron), keep):
            continue
        found = from_object(cron) or from_annotations(cron)
        if found:
            return _finish(found)

    templates = ((hco or {}).get("spec") or {}).get("dataImportCronTemplates") or []
    for cron in templates:
        if not _keeps_cron(_name(cron), _cron_source(cron), keep):
            continue
        found = from_object(cron) or from_annotations(cron)
        if found:
            return _finish(found)

    for volume in _items(data_volumes):
        if not _keeps_volume(_name(volume), keep):
            continue
        found = from_object(volume) or from_annotations(volume)
        if found:
            return _finish(found)

    annotations = ((source_pvc or {}).get("metadata") or {}).get("annotations") or {}
    keys = sorted(key for key in annotations if key.startswith("cdi.kubevirt.io/"))
    cron_names = [name for name in (_name(cron) for cron in _items(crons)) if name]
    detail = "no registry url for %s (pvc %s, annotations %s, crons %s)" % (
        keep,
        pvc_name or "-",
        ",".join(keys) or "-",
        ",".join(cron_names) or "-",
    )
    return {"url": "", "pull": "node", "secret": "", "detail": detail}


def _oc(args):
    cmd = [os.environ.get("OCP_OC", "oc"), *args]
    try:
        return subprocess.run(cmd, capture_output=True)
    except OSError as err:
        sys.stderr.write("%s\n" % err)
        raise SystemExit(1)


def _optional(args, notes):
    proc = _oc(args)
    if proc.returncode != 0:
        err = (proc.stderr.decode() or proc.stdout.decode()).strip().splitlines()
        notes.append("%s: %s" % (args[1], err[0] if err else "failed"))
        return None
    try:
        return json.loads(proc.stdout.decode() or "{}")
    except json.JSONDecodeError:
        notes.append("%s: response was not json" % args[1])
        return None


def apply():
    keep = os.environ["OCP_OS_DATASOURCE"]
    image_ns = os.environ["OCP_OS_NAMESPACE"]
    hco_ns = os.environ["OCP_HCO_NAMESPACE"]
    hco_name = os.environ["OCP_HCO_NAME"]
    notes = []
    datasource = _optional(
        ["get", "datasource.cdi.kubevirt.io", keep, "-n", image_ns, "-o", "json"],
        notes,
    )
    pvc = ((((datasource or {}).get("spec") or {}).get("source") or {}).get("pvc") or {})
    pvc_name = pvc.get("name") or ""
    pvc_ns = pvc.get("namespace") or image_ns
    source_pvc = None
    source_dv = None
    if pvc_name:
        source_pvc = _optional(["get", "pvc", pvc_name, "-n", pvc_ns, "-o", "json"], notes)
        source_dv = _optional(
            ["get", "datavolume.cdi.kubevirt.io", pvc_name, "-n", pvc_ns, "-o", "json"],
            notes,
        )
    crons = _optional(
        ["get", "dataimportcron.cdi.kubevirt.io", "-n", image_ns, "-o", "json"],
        notes,
    ) or {}
    hco = _optional(
        ["get", "hyperconverged.hco.kubevirt.io", hco_name, "-n", hco_ns, "-o", "json"],
        notes,
    ) or {}
    volumes = _optional(
        ["get", "datavolume.cdi.kubevirt.io", "-n", image_ns, "-o", "json"],
        notes,
    ) or {}
    found = discover(keep, datasource, source_pvc, source_dv, crons, hco, volumes)
    if not found["url"] and notes:
        found["detail"] = "%s. %s" % (found["detail"], "; ".join(notes[:4]))
    print(json.dumps(found))


def self_check():
    keep = "rhel10"
    image = "docker://registry.example/rhel10/guest@sha256:abc"
    other = "docker://registry.example/rhel9/guest:latest"
    datasource = {"spec": {"source": {"pvc": {"name": "rhel10-2803fb3d562f", "namespace": "os-images"}}}}
    pvc = {"metadata": {"name": "rhel10-2803fb3d562f", "annotations": {
        ENDPOINT: image,
        SOURCE: "registry",
        SECRET: "os-pull",
    }}}
    dv = {"metadata": {"name": "rhel10-2803fb3d562f"}, "spec": {"source": {"registry": {
        "url": "docker://registry.example/ignored:latest",
        "pullMethod": "pod",
    }}}}
    crons = {"items": [
        {"metadata": {"name": "rhel9-image-cron"}, "spec": {
            "managedDataSource": "rhel9",
            "template": {"spec": {"source": {"registry": {"url": other, "pullMethod": "node"}}}},
        }},
        {"metadata": {"name": "rhel10-image-cron"}, "spec": {
            "managedDataSource": "rhel10",
            "template": {"spec": {"source": {"registry": {
                "url": "docker://registry.example/from-cron:latest",
                "pullMethod": "pod",
                "secretRef": "cron-pull",
            }}}},
        }},
    ]}
    hco = {"spec": {"dataImportCronTemplates": [
        {"metadata": {"name": "rhel10-image-cron"}, "spec": {
            "managedDataSource": "rhel10",
            "template": {"spec": {"source": {"registry": {"url": "docker://registry.example/from-hco:latest"}}}},
        }},
    ]}}
    volumes = {"items": [
        {"metadata": {"name": "rhel9-fff"}, "spec": {"source": {"registry": {"url": other}}}},
        {"metadata": {"name": "rhel10-abc"}, "spec": {"source": {"registry": "docker://registry.example/from-dv:latest"}}},
    ]}

    found = discover(keep, datasource, pvc, dv, crons, hco, volumes)
    if found["url"] != image or found["pull"] != "node" or found["secret"] != "os-pull":
        raise SystemExit("pvc annotation should win: %s" % found)

    found = discover(keep, datasource, {"metadata": {"annotations": {SOURCE: "http", ENDPOINT: "http://example/disk"}}}, dv, crons, hco, volumes)
    if found["url"] != "docker://registry.example/ignored:latest" or found["pull"] != "node":
        raise SystemExit("http annotation must be skipped and pod pull forced to node: %s" % found)

    found = discover(keep, datasource, {}, {}, crons, hco, {"items": []})
    if found["url"] != "docker://registry.example/from-cron:latest" or found["secret"] != "cron-pull" or found["pull"] != "node":
        raise SystemExit("cron url should be used: %s" % found)

    found = discover(keep, datasource, {}, {}, {"items": []}, hco, {"items": []})
    if found["url"] != "docker://registry.example/from-hco:latest":
        raise SystemExit("hco template should be used: %s" % found)

    found = discover(keep, None, {}, {}, {"items": []}, {}, volumes)
    if found["url"] != "docker://registry.example/from-dv:latest" or found["pull"] != "node":
        raise SystemExit("matching datavolume should be used: %s" % found)

    bare = discover(keep, datasource, {"metadata": {"annotations": {ENDPOINT: "registry.example/rhel10:10"}}}, {}, {"items": []}, {}, {"items": []})
    if bare["url"] != "docker://registry.example/rhel10:10":
        raise SystemExit("a bare registry path should gain a scheme: %s" % bare)

    missing = discover(
        keep,
        datasource,
        {"metadata": {"annotations": {"cdi.kubevirt.io/storage.pod.phase": "Succeeded"}}},
        {},
        {"items": [{"metadata": {"name": "rhel9-image-cron"}, "spec": {"managedDataSource": "rhel9"}}]},
        {},
        {"items": [{"metadata": {"name": "rhel9-fff"}, "spec": {"source": {"registry": {"url": other}}}}]},
    )
    if missing["url"] or "rhel10-2803fb3d562f" not in missing["detail"] or "rhel9-image-cron" not in missing["detail"]:
        raise SystemExit("a miss should name what was checked: %s" % missing)
    if other in missing["detail"]:
        raise SystemExit("detail leaked an image url")
    print("ok")


def main():
    if len(sys.argv) == 2 and sys.argv[1] == "--self-check":
        self_check()
        return
    if len(sys.argv) == 1:
        apply()
        return
    sys.stderr.write("usage: openshift_root_image.py [--self-check]\n")
    raise SystemExit(1)


if __name__ == "__main__":
    main()
