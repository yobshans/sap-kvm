# Requirements

- SSH (or local) access to the KVM hypervisor, with sudo (`become: true`).
- Ansible collections from `collections/requirements.yml`:
  `ansible-galaxy collection install -r collections/requirements.yml`
  (`community.libvirt` ≥ 2.3.0, `community.general` ≥ 8.0.0).
- `vm_root_password` is **required** and is not stored in git.
- Guest image at `guest_image_path`, or `-e download_guest_image=true`.
- Inventory file `inventory_vm.ini` with a single host in `[hypervisor]`.
- `sshpass` on the Ansible controller (and on `hypervisor` when jumping to the
  guest). Use `/usr/libexec/platform-python` on RHEL 9.6 and 10.2.
- OpenShift Virtualization (`vm_platform=openshift`) runs on the bastion:
  `oc` on `PATH` and a kubeconfig (default `/root/cloud28-mno/kubeconfig`).
  OpenShift Virtualization, the Machine Config Operator, and the Node
  Tuning Operator must already be installed. The play labels every Ready
  worker, applies MachineConfigPool and PerformanceProfile `sap-vm-worker`,
  and waits while workers joining that pool reboot. When the lab network
  is left at its default, the play installs the Kubernetes NMState operator
  from the cluster catalog if the operand is not already Available, then
  attaches the guest to a worker bridge that already has an address in
  `ocp_lab_cidr`. See [OpenShift Virtualization](openshift-virtualization.md).

KVM tasks use Ansible modules (`community.libvirt.virt` / `virt_pool` /
`virt_volume`, `dnf`, `slurp`, `copy`, `setup`). The OpenShift path applies
the VirtualMachine with `oc`.
