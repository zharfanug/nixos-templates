{
  description = "Hardened NixOS virtual machine templates (VMware OVA, QEMU / Proxmox VE qcow2)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    # OVA packaging and OVF descriptors only (scripts/make-ova.py, platforms/vmware/ovf).
    ova-templates = {
      url = "github:zharfanug/ova-templates/v1.7.0";
      flake = false;
    };
  };

  outputs =
    { self, nixpkgs, ova-templates }:
    let
      inherit (nixpkgs) lib;
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};

      templates = lib.mapAttrs' (
        file: _: lib.nameValuePair (lib.removeSuffix ".nix" file) (import ./templates/${file})
      ) (builtins.readDir ./templates);

      # The system of a template; also what /etc/nixos/flake.nix in a VM calls.
      mkSystem =
        {
          template,
          platform,
          modules ? [ ],
        }:
        lib.nixosSystem {
          modules = [
            ./modules
            ./platforms/${platform}.nix
            {
              nixpkgs.hostPlatform = system;
              system.stateVersion = templates.${template}.version;
              # Keeps this flake's source in the VM, so rebuilds work offline.
              nix.registry.nixos-templates.flake = self;
            }
          ]
          ++ map (role: ./roles/${role}.nix) templates.${template}.roles
          ++ modules;
        };

      mkImages =
        template: platform:
        import ./image {
          inherit lib pkgs self ova-templates template platform;
          settings = templates.${template};
          system = mkSystem {
            inherit template platform;
            modules = [
              ./vm/vapp.nix
              ./vm/local.nix
            ];
          };
        };
    in
    {
      lib = { inherit mkSystem; };

      packages.${system} = lib.mergeAttrsList (
        lib.concatMap (
          template:
          map (
            platform:
            let
              images = mkImages template platform;
            in
            {
              "${template}-${platform}" = images.package;
              "${template}-${platform}-disks" = images.disks;
            }
          ) templates.${template}.platforms
        ) (lib.attrNames templates)
      );

      formatter.${system} = pkgs.nixfmt;
    };
}
