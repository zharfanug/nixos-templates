# nixos-templates

Hardened NixOS virtual machine templates for VMware (OVA) and QEMU /
Proxmox VE (qcow2), as a Nix flake.

Work in progress: there is no release yet.

## Planned scope

- NixOS 26.11, x86-64, UEFI: a base template and one with Docker Engine.
- Configured from VM properties at deploy time (VMware vApp properties,
  Proxmox Cloud-Init options): host name, domain, time zone, admin
  account, password, SSH keys. The same values are written to
  `/etc/nixos/vapp.nix`, so a later `nixos-rebuild` keeps them.
- The hardening is a NixOS module of this flake: updating the flake inputs
  in a deployed VM updates the packages and the hardening together.
- Updates are manual: a VM stays at the versions in its `flake.lock` until
  you update it.

The Debian counterpart is
[ova-templates](https://github.com/zharfanug/ova-templates).

## License

[GNU AGPL-3.0](LICENSE)
