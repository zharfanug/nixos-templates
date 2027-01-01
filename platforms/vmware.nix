# VMware vCenter / ESXi: settings from the vApp properties.
{ config, ... }:
{
  virtualisation.vmware.guest.enable = true;
  templates.vappSeed = {
    source = "ovf-env";
    virtualization = "vmware";
    packages = [ config.virtualisation.vmware.guest.package ];
  };
}
