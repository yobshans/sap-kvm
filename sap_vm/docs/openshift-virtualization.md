# OpenShift Virtualization

`vm_platform=openshift` creates the SAP HANA guest as a KubeVirt
VirtualMachine. The play runs on the bastion (`localhost`), not on the
hypervisor. The KVM path is unchanged when `vm_platform` is omitted.

```bash
ansible-playbook -vv create_sap_vm.yml -i localhost, \
  -e vm_platform=openshift \
  -e vm_root_password='...' \
  -e ocp_isolate_emulator_thread=false \
  -e vm_vcpus=68 \
  -e vm_sockets=2 \
  -e vm_cores_per_socket=17 \
  -e vm_threads_per_core=2
```

Run that on the bastion, as a user who can read the kubeconfig. `oc` must
be on `PATH`. Those CPU extra-vars are the size that fits the
[worker pool](#worker-pool).

## What is fixed, and what you can override

OpenShift does not read the hypervisor and does not accept `auto`. If the
`vm_*` size variables stay at `auto`, these defaults are used. They match
the lab KVM guest (2 sockets, 19 cores, 2 threads, 274 GiB, 2 NUMA nodes).

| Variable | Default | Meaning |
|---|---|---|
| `ocp_vcpus` / `vm_vcpus` | `76` | Guest vCPUs. Must equal sockets × cores × threads |
| `ocp_sockets` / `vm_sockets` | `2` | CPU sockets |
| `ocp_cores_per_socket` / `vm_cores_per_socket` | `19` | Cores per socket |
| `ocp_threads_per_core` / `vm_threads_per_core` | `2` | Threads per core |
| `ocp_memory_mib` / `vm_memory_mib` | `280576` | 274 GiB. Multiple of 1024 |
| `ocp_numa_nodes` / `vm_numa_nodes` | `2` | Guest NUMA nodes |
| `ocp_numa_memory_mib` / `vm_numa_memory_mib` | `140288` | MiB per NUMA node. nodes × this must equal memory |
| `ocp_root_disk_size` | `300Gi` | Root PVC. A non-auto `vm_disk_size` overrides it (`300G` is accepted and stored as `300Gi`) |
| `ocp_data_backend` | `ceph` | `ceph` keeps the blank data PVC. `nvme` passes the worker PM1725b through instead |
| `ocp_nvme_node` | empty | Worker that gives up its NVMe. Empty picks a Ready worker with no running VM. A later run reuses the recorded root disk or the `sap-vm-nvme` node |
| `ocp_data_disk_size` | `300Gi` | Blank data PVC when `ocp_data_backend=ceph` |
| `ocp_storage_class` | `ocs-storagecluster-ceph-rbd` | Root PVC when `ocp_data_backend=ceph`, and the data PVC. With `nvme`, the root PVC uses `ocp_nvme_root_storage_class` on a free PERC disk |
| `ocp_nvme_root_storage_class` | `sap-vm-root` | Static local volume for the root disk when `ocp_data_backend=nvme` |
| `ocp_nvme_root_path` | empty | By-id path of the PERC disk that already has this guest. Empty uses the root PV, then the `<vm>-root-disk` ConfigMap, then the first free disk |
| `ocp_volume_mode` | `Block` | Raw block volume, so `cache=none` and `io=native` are valid |
| `ocp_os_datasource` | `rhel10` | OS image. Ceph clones this DataSource. The NVMe path imports the container image that produced it |
| `ocp_os_datasource_namespace` | `openshift-virtualization-os-images` | DataSource namespace |
| `ocp_kubeconfig` | `/root/cloud28-mno/kubeconfig` | Passed to `oc` as `KUBECONFIG` |
| `ocp_namespace` | `sap-vm` | Namespace created if missing |
| `ocp_ssh_local_port` | `2222` | Local port of `oc port-forward` |
| `ocp_node_selector` | `{}` | Empty schedules on any prepared worker. Set a dict to pin one node |
| `ocp_prepare_workers` | `true` | Label every Ready worker and apply the pool and PerformanceProfile before creating the guest |
| `ocp_worker_role` | `sap-vm-worker` | MachineConfigPool, PerformanceProfile, and node role |
| `ocp_worker_cpu_reserved` | `0-1,40-41` | Housekeeping CPUs in the PerformanceProfile |
| `ocp_worker_cpu_isolated` | `2-39,42-79` | CPUs isolated for guaranteed pods |
| `ocp_worker_update_timeout` | `7200` | Seconds to wait for workers joining the pool to reboot |
| `ocp_isolate_emulator_thread` | `true` | Extra dedicated CPU for the QEMU emulator |
| `ocp_lab_cidr` | `198.19.28.0/24` | Second NIC on this network. Empty disables it |
| `ocp_lab_ip` | empty | Use this address, or pick a free one and reuse it |
| `ocp_lab_ip_start` / `ocp_lab_ip_end` | `200` / `250` | Last-octet range scanned for a free address |
| `ocp_guest_inventory_path` | `inventory_guest.ini` | Inventory written for later plays |
| `ocp_nmstate_timeout` | `1200` | Seconds to wait for the NMState operator, then for the operand |
| `compose_url` | `RHEL-10.2-updates-20261001.1` | After boot, `repo_update.yml` runs `dnf update` against this compose |

A concrete `vm_vcpus`, `vm_sockets`, `vm_cores_per_socket`,
`vm_threads_per_core`, `vm_memory_mib`, `vm_numa_nodes`, or
`vm_numa_memory_mib` replaces the matching `ocp_*` default. The play fails
if the numbers do not multiply out, or if memory is not a whole number of
1 GiB hugepages.

## How the guest is built

- CPU model `host-passthrough`, features `rdtscp`, `invtsc`, and `x2apic`
  required, `dedicatedCpuPlacement`, NUMA `guestMappingPassthrough`.
  `maxSockets` stays equal to `vm_sockets`. The default hotplug ratio
  would raise the topology past 255 vCPUs, and libvirt then adds an
  Intel IOMMU that QEMU will not use for the PM1725b. Dedicated CPU plus
  1 GiB hugepages makes KubeVirt preallocate memory
  (`allocation mode='immediate'`).
- Memory balloon off. Each virtio disk is `cache=none`, `io=native`, with
  its own IO thread.
- With `ocp_data_backend=ceph` (the default) the root disk is a clone of
  the `rhel10` DataSource on `ocp_storage_class`, and the HANA disk is an
  empty PVC on that same class. `/hana/data` and `/hana/log` then share
  one virtio disk, and each write waits for the Ceph replicas.
- `ocp_data_backend=nvme` does not create that PVC. The guest gets the
  worker's NVMe controller (`144D:A822`, the Dell PM1725b) as a PCI
  device and sees `/dev/nvme0n1`, which is what
  `install_sap_hana.yml` partitions. After the guest boots, a leftover
  boot-image table on that disk (1M, 200M, 1G, and a small root) is
  removed. A disk that already has the HANA layout is left alone. The
  root disk is a virtio volume on
  a free PERC disk on that same worker (`ocp_nvme_root_storage_class`).
  The image is imported from the container that produced the `rhel10`
  DataSource, with `pullMethod: node`, so CDI writes the guest image
  onto that disk. It does not clone the DataSource volume: that volume
  is the whole NVMe, and a host-assisted copy writes its empty space as
  zeros. The next run reuses that PERC disk: the image is a filesystem,
  so the disk is no longer empty, and deleting the PVC also deletes the
  PV. The play records the by-id path before that delete. The PM1725b
  remains the PCI device. Before the guest is created,
  the play disables every boot-source import other than `rhel10` and
  deletes those images so their NVMe disks are released.
- Cloud-init is the same user-data as the KVM guest (root password, guest
  repos from `guest_image_compose_url`, latency cmdline). The password is
  stored in a Secret in `ocp_namespace`.
- The pod network uses masquerade. Outbound traffic, including `dnf update`,
  stays on that NIC. A second NIC takes an address on `ocp_lab_cidr`.
- After SSH works, the existing post-boot and `dnf update` tasks run, so
  the guest moves from the DataSource image to `compose_url`.

## Lab address

The play installs the Kubernetes NMState operator from the cluster catalog
when the `NMState` operand is not already Available, then gives the guest a
second NIC on `ocp_lab_cidr`. The operand's handler runs on worker nodes.
OpenShift Virtualization and Multus must already be installed. Set
`ocp_nmstate_catalog` and `ocp_nmstate_channel` when the operator is not in
the default catalog.

The play SSHes to the guest through a port-forward while it is configuring
the second NIC. Later playbooks use the lab address.

The bastion looks up workers that already have an address in `ocp_lab_cidr`.
Every prepared worker is labeled `node-role.kubernetes.io/sap-vm-worker`, and
the guest can schedule on any of them that shares the lab bridge. The
worker's address stays on its bridge. The play does not move it.

On an Open vSwitch bridge such as `br-ex`, the play adds an OVN localnet
bridge mapping when that bridge does not already have one, then a
NetworkAttachmentDefinition in the VM namespace. On a Linux bridge it uses
the bridge CNI instead. The guest configures the address with NetworkManager
and does not take the default route, so package updates stay on the pod
network.

The first run that adds the NIC restarts the guest once. Disks are kept.
Pass the same CPU extra-vars you used to schedule the guest.

A free address in `.200`–`.250` is stored in ConfigMap `<vm name>-lab-ip`
and reused on the next run. `-e ocp_lab_ip=198.19.28.50` pins one. After
TCP/22 answers on the lab address, the play writes this host's `/etc/hosts`
with `vm_hostname`.`vm_domain` (default
`sap-kvm-vm.lab.eng.tlv2.redhat.com`) and `inventory_guest.ini`
(gitignored, no password). The inventory host is that name, not the raw
address. `-e vm_domain=rdu2.scalelab.redhat.com` selects another suffix.

`sap-benchmark` should list that name under `[sap_vm]` and use the direct
`[sap_vm:vars]` block from `inventory.ini.example`. The OpenShift guest is
reached from this bastion. A `ProxyCommand` through the KVM hypervisor
forwards via `ssh -W`, and an IPv4 target there is parsed as port 65535.

```bash
ansible-playbook -i inventory_guest.ini follow-on.yml \
  -e ansible_password='...' \
  -e ansible_ssh_pass='...'
```

`hosts:` is `sap_guests`. `-e ocp_lab_cidr=` leaves the guest on the pod
network only.

## HANA on the local NVMe

`ocp_data_backend=ceph` is the right disk for a guest that can tolerate
replicated writes. PBO commit latency does not. The KVM guest passes the
PM1725b through with `vm_nvme=true`. The OpenShift equivalent:

```bash
ansible-playbook -vv create_sap_vm.yml -i localhost, \
  -e vm_platform=openshift \
  -e vm_root_password='...' \
  -e ocp_isolate_emulator_thread=false \
  -e vm_vcpus=68 \
  -e vm_sockets=2 \
  -e vm_cores_per_socket=17 \
  -e vm_threads_per_core=2 \
  -e ocp_data_backend=nvme \
  -e destroy_existing_vm=true
```

Leave `ocp_nvme_node` unset. The first run picks the first Ready worker
that has no running virtual machine and no Ceph OSD. A later run stays
on the worker that already has the root disk or the `sap-vm-nvme` role.
Set `ocp_nvme_node` only to force a hostname.

Before that run, remove the Ceph OSD that uses the PM1725b on the worker
the play selects. The play stops if a `rook-ceph-osd` pod is still
scheduled there. It does not delete OSDs, and it does not touch the
disks on the other workers.

What the play changes on that one worker:

- MachineConfigPool and PerformanceProfile `sap-vm-nvme`, with
  `intel_iommu=on` and `iommu=pt`. The shared `sap-vm-worker` profile
  is unchanged, so the other workers do not reboot for this.
- A vfio-pci MachineConfig for `144D:A822`. The node reboots into that
  pool. The PM1725b is bound to vfio and is no longer a host block device.
- HyperConverged `permittedHostDevices` allows that vendor:device pair.
  The allow-list is cluster-wide. The device is advertised only on the
  node where vfio owns it.
- The VirtualMachine requests `devices.kubevirt.io/pm1725b` and is pinned
  to `ocp_nvme_node`.

Putting `/hana/log` on a second Ceph PVC gives it a separate IO thread,
which the root and data disks already have. The commit still crosses the
network to three replicas, so that does not get near the NVMe latency.

## Worker pool

Before the VirtualMachine is created, the play prepares every Ready worker
that is not a master or control-plane node:

- MachineConfigPool `sap-vm-worker`
- label `node-role.kubernetes.io/sap-vm-worker=`
- removes a leftover bare `sap-vm-worker` label
- PerformanceProfile `sap-vm-worker`

The profile reserves CPUs `0-1,40-41`, isolates `2-39,42-79`, and allocates
140 1Gi hugepages on NUMA node 0 and 140 on NUMA node 1. Topology policy is
`best-effort`. Every selected worker must have 80 CPUs and enough memory
for those pages plus `ocp_worker_memory_margin_gib` (16 GiB). A worker that
does not match stops the play before any node is labeled.

Workers joining the pool reboot, and the play waits until each is Ready
with `kubevirt.io/cpumanager=true` and the hugepages allocated. The Node
Tuning Operator and the Machine Config Operator must already be installed.

The guest's node selector is `node-role.kubernetes.io/sap-vm-worker`. With
the lab network enabled it also requires the worker hostname to be one that
has the lab bridge, so the scheduler picks any prepared worker on that
bridge. Set `ocp_node_selector` to pin one node. `-e ocp_prepare_workers=false`
skips pool setup. A single lab worker is then pinned, and several lab
workers leave the guest unpinned.

This profile isolates 76 CPUs. Pods already running on the worker,
including DaemonSets, take some of that set. A guest of 68 vCPUs
(2 sockets, 17 cores, 2 threads) with `ocp_isolate_emulator_thread=false`
fits. A guest that asks for every isolated CPU stops the play before
the pool is applied. The play installs NMState when it is missing. Egress from
the guest to `compose_url` is still required so `dnf update` can run.

## Recreate

```bash
ansible-playbook -vv create_sap_vm.yml -i localhost, \
  -e vm_platform=openshift \
  -e vm_root_password='...' \
  -e ocp_isolate_emulator_thread=false \
  -e vm_vcpus=68 \
  -e vm_sockets=2 \
  -e vm_cores_per_socket=17 \
  -e vm_threads_per_core=2 \
  -e destroy_existing_vm=true
```

That deletes the VirtualMachine, both DataVolumes, the cloud-init Secret,
and the SSH Service, then creates them again. The worker pool,
PerformanceProfile, node labels, NMState operator, lab
NetworkAttachmentDefinition, and address ConfigMap stay in place.

The port-forward stays up after a successful run. The address for later
plays is the lab address in `inventory_guest.ini`. The next run stops the
previous port-forward for this VM. The pid is `/tmp/<vm_name>-ssh-pf.pid`.
