# K3s Bootstrap

This directory contains the K3s server config and the first Cilium values.
Ansible cannot rebuild this host. `ansible/site.yml` calls roles `base`
and `k3s`, and those roles are not in the repository. Install K3s by hand, then
install Cilium, then follow `docs/bootstrap.md`.

## Configuration

- `config.yaml` — K3s server configuration
- `resolv.conf` — upstream DNS for CoreDNS; install as
  `/etc/rancher/k3s/resolv.conf` (see the `resolv-conf` comment in `config.yaml`)
- `cilium-values.yaml` — Cilium Helm configuration

## Current platform

- K3s `v1.36.3+k3s1`
- Cilium `1.20.2`
- Initial node: `minisforum-server`

## Networking

- Node LAN and a separate storage/NFS network; addresses are in the
  gitignored `local/` folder
- Pod CIDR: `10.42.0.0/16`
- Service CIDR: `10.43.0.0/16`

The dedicated NAS interface is not used for Kubernetes node networking.

## Automation

Applications are not bootstrapped by this layer. Once the base cluster is available, Argo CD manages infrastructure and workloads from Git. See `docs/bootstrap.md` for the install order.
