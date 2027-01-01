# systemd-networkd, IPv4 only, DHCP on every NIC unless the VM's
# properties give a static address (vapp-seed).
{
  networking = {
    useNetworkd = true;
    useDHCP = false;
    enableIPv6 = false;
    # Set from the VM's properties by vapp-seed.
    firewall.enable = true;
  };
  systemd.network = {
    networks."90-dhcp" = {
      matchConfig.Type = "ether";
      networkConfig = {
        DHCP = "ipv4";
        LinkLocalAddressing = "no";
        IPv6AcceptRA = false;
      };
    };
    wait-online.anyInterface = true;
  };
}
