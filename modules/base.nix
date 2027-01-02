{ inputs, pkgs, ... }:
let
  durank = pkgs.writeScriptBin "durank" (builtins.readFile "${inputs.linux-helper}/durank.sh");
in
{
  # The admin account is created by vapp-seed; passwd and useradd work too.
  users.mutableUsers = true;
  users.groups.ssh = { };
  security.sudo.wheelNeedsPassword = true;

  nix.settings = {
    experimental-features = [
      "nix-command"
      "flakes"
    ];
    allowed-users = [ "@wheel" ];
  };

  environment.systemPackages = with pkgs; [
    acl
    btrfs-progs
    curl
    dnsutils
    durank
    e2fsprogs
    git
    htop
    jq
    lsof
    nano
    openssl
    python3
    rsync
    tcpdump
    thin-provisioning-tools
    unzip
    vim
    wget
    witr
    zstd
  ];
}
