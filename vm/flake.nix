# This VM's NixOS configuration.
#   sudo nixos-rebuild switch                apply local.nix and vapp.nix
#   sudo nix flake update --flake /etc/nixos then switch: update everything
{
  inputs.nixos-templates.url = "@url@";

  outputs =
    { nixos-templates, ... }:
    let
      vm = nixos-templates.lib.mkSystem {
        template = "@template@";
        platform = "@platform@";
        modules = [
          ./vapp.nix # written by vapp-seed from the VM's properties
          ./local.nix # yours
        ];
      };
      name = vm.config.networking.hostName;
    in
    {
      # nixos-rebuild looks the configuration up by host name.
      nixosConfigurations = {
        default = vm;
      }
      // (if name == "" then { } else { ${name} = vm; });
    };
}
