# SSH on port 10022, keys only, hybrid post-quantum algorithms only.
{ lib, ... }:
let
  keyType = [ "ssh-mldsa44-ed25519" ];
in
{
  services.openssh = {
    enable = true;
    ports = [ 10022 ];
    hostKeys = [
      {
        type = "mldsa44-ed25519";
        path = "/etc/ssh/ssh_host_mldsa44_ed25519_key";
      }
    ];
    # vm_ssh_key is in /etc/ssh/authorized_keys.d; keys added by hand here.
    authorizedKeysInHomedir = true;
    settings = {
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      PermitRootLogin = "no";
      AllowGroups = [
        "wheel"
        "ssh"
      ];
      MaxAuthTries = 4;
      LoginGraceTime = 60;
      MaxStartups = "10:30:60";
      ClientAliveInterval = 300;
      ClientAliveCountMax = 3;
      DisableForwarding = true;
      KexAlgorithms = [ "mlkem768x25519-sha256" ];
      HostKeyAlgorithms = lib.concatStringsSep "," keyType;
      PubkeyAcceptedAlgorithms = lib.concatStringsSep "," keyType;
      CASignatureAlgorithms = lib.concatStringsSep "," keyType;
      HostbasedAcceptedAlgorithms = lib.concatStringsSep "," keyType;
      Ciphers = [
        "chacha20-poly1305@openssh.com"
        "aes256-gcm@openssh.com"
      ];
      Macs = [
        "hmac-sha2-512-etm@openssh.com"
        "hmac-sha2-256-etm@openssh.com"
      ];
    };
  };
}
