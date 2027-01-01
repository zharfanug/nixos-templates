# Passwords: quality, history, lockout after failed logins, umask 027.
{ lib, pkgs, ... }:
let
  faillock = "${pkgs.linux-pam}/lib/security/pam_faillock.so";
  lockout = {
    deny = 5;
    unlock_time = 900;
  };
in
{
  # Added to the PAM stack of every service that asks for the account's
  # password.
  options.security.pam.services = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule (
        { config, ... }:
        {
          config.rules = lib.mkIf config.useDefaultRules {
            auth = {
              faillock-preauth = {
                enable = config.unixAuth;
                order = config.rules.auth.unix.order - 10;
                control = "requisite";
                modulePath = faillock;
                settings = lockout // {
                  preauth = true;
                };
              };
              # Reached only when pam_unix refused the password.
              faillock-authfail = {
                enable = config.unixAuth;
                order = config.rules.auth.unix.order + 10;
                control = "[default=die]";
                modulePath = faillock;
                settings = lockout // {
                  authfail = true;
                };
              };
            };
            # Resets the count after a successful login.
            account.faillock = {
              enable = config.unixAuth;
              order = config.rules.account.unix.order - 10;
              control = "required";
              modulePath = faillock;
            };
            password = {
              pwquality = {
                order = config.rules.password.unix.order - 20;
                control = "requisite";
                modulePath = "${lib.getLib pkgs.libpwquality}/lib/security/pam_pwquality.so";
                settings = {
                  retry = 3;
                  minlen = 14;
                  minclass = 4;
                  maxrepeat = 3;
                  maxsequence = 3;
                  dictcheck = 1;
                  enforce_for_root = true;
                };
              };
              pwhistory = {
                order = config.rules.password.unix.order - 10;
                control = "requisite";
                modulePath = "${pkgs.linux-pam}/lib/security/pam_pwhistory.so";
                settings = {
                  # The default is a path in the read-only store.
                  file = "/etc/security/opasswd";
                  remember = 24;
                  enforce_for_root = true;
                  use_authtok = true;
                };
              };
              unix.settings.use_authtok = true;
            };
          };
        }
      )
    );
  };

  config = {
    security.pam.enableUMask = true;
    security.loginDefs.settings.UMASK = "027";
    security.pam.services = {
      # Only members of wheel (CIS: a dedicated empty group).
      su.requireWheel = true;
      # Replaced by the lockout above.
      su.logFailures = lib.mkForce false;
      login.allowNullPassword = lib.mkForce false;
    };
    # Password history (opasswd).
    systemd.tmpfiles.rules = [ "d /etc/security 0755 root root -" ];
  };
}
