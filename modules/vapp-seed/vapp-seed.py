"""Apply the VM's settings and declare them in /etc/nixos/vapp.nix.

Runs every boot from vapp-seed.service, after NixOS activated the system
and before any login service. Where the settings come from depends on the
platform (/etc/vapp-seed/source, set at build):

  ovf-env  VMware: vCenter delivers the vApp properties as an OVF
           environment XML document in guestinfo.ovfEnv.
  cidata   QEMU / KVM (Proxmox VE): the VM's cloud-init drive (label
           cidata, NoCloud).

  vm_uuid      UUIDv7 (cidata: the SMBIOS UUID). A new value on a deployed
               VM resets the machine identity and reboots once.
  vm_hostname  short host name, required
  vm_domain    DNS domain, FQDN = vm_hostname.vm_domain
  vm_timezone  time zone, e.g. Asia/Jakarta
  vm_username  admin account
  vm_password  admin password (default: last 12 characters of vm_uuid)
  vm_ssh_key   admin public key(s), comma-separated

Two results, always the same values:
  live      host name, time zone, account, password, keys and network are
            set directly; no rebuild, so it works offline.
  declared  /etc/nixos/vapp.nix holds them as NixOS options, so the next
            nixos-rebuild gives the values that are already live. The
            password hash is never in it (the Nix store is world-readable):
            it is in a root-only file that the option points to.

NixOS activates the current generation at every boot, before this script.
That generation may be older than vapp.nix, so everything is applied again
on every boot. Two cases need care:
  - A renamed account: a generation that declares the old name creates it
    again. It is deleted here, and its hash file is gone, so it never has a
    password.
  - Booting a generation that does not declare the account (the original
    image) after one that did: NixOS removes the account, not its home. It
    is created again with the same UID.

Host name, domain, time zone and SSH keys of the properties follow them on
every boot (keys: /etc/ssh/authorized_keys.d/<user>; keys added by hand
belong in ~/.ssh/authorized_keys and are never touched). A password changed
with passwd stays until vm_password changes.

On invalid or missing input it logs every problem and exits 1 without
touching anything. A change that can't be applied is logged, retried at the
next boot, and makes the run exit 1.
"""

import base64
import binascii
import ctypes
import hmac
import ipaddress
import json
import os
import pwd
import re
import socket
import subprocess
import sys
import time
import xml.etree.ElementTree as ET

LIBCRYPT = "@libcrypt@"

STATE_DIR = "/var/lib/vapp-seed"
STATE_FILE = STATE_DIR + "/state.json"
VAPP_NIX = "/etc/nixos/vapp.nix"
DEFAULTS_FILE = "/etc/vapp-seed/defaults.json"
SOURCE_FILE = "/etc/vapp-seed/source"
GROUPS_FILE = "/etc/vapp-seed/admin-groups"
KEYS_DIR = "/etc/ssh/authorized_keys.d"
NETWORK_DIR = "/run/systemd/network"
# Audit watches on the admin's files, loaded after this script, before the
# rules are locked (rules take no wildcards).
AUDIT_RULES = "/run/vapp-seed/admin.rules"
SHELL_STARTUP_FILES = (".bashrc", ".profile", ".bash_profile", ".bash_login", ".bash_logout")
# The flag makes aide-baseline.timer accept the changes made here; an
# identity reset deletes the baseline, and the timer makes a new one.
AIDE_DB = "/var/lib/aide/aide.db"
AIDE_ACCEPT_FLAG = STATE_DIR + "/aide-accept-pending"
NET_CLASS_DIR = "/sys/class/net"
SHELL = "/run/current-system/sw/bin/bash"

ZONEINFO = "/etc/zoneinfo"
LOCALTIME = "/etc/localtime"

# Per-machine identity, reset when vm_uuid changes (see reset_identity).
MACHINE_ID = "/etc/machine-id"
IDENTITY_FILES = [
    "/var/lib/dbus/machine-id",
    "/var/lib/systemd/random-seed",
    "/var/lib/systemd/credential.secret",
]
SSH_HOST_KEY_DIR = "/etc/ssh"

OVF_ENV_NS = "http://schemas.dmtf.org/ovf/environment/1"

# cloud-init drive (QEMU / KVM).
CIDATA_LABEL = "cidata"
CIDATA_MOUNT = "/run/vapp-seed/cidata"
SMBIOS_UUID = "/sys/class/dmi/id/product_uuid"
# Names in log messages, per source.
SOURCE_NAMES = {"ovf-env": "vApp properties", "cidata": "cloud-init drive settings"}
FIELDS = ("vm_uuid", "vm_hostname", "vm_domain", "vm_timezone",
          "vm_username", "vm_password", "vm_ssh_key")
BUILTIN_DEFAULTS = {"vm_domain": "example.com", "vm_username": "admin",
                    "vm_timezone": "UTC"}

UUID_ANY = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
# A crypt(3) hash as Proxmox puts it in user-data ($5$ SHA-256 today).
CRYPT_HASH = re.compile(r"\$(?:1|5|6|y|2[aby])\$[./0-9A-Za-z$=,]{8,}")
UUID7 = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}")
LABEL = r"[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?"
HOSTNAME = re.compile(LABEL)
DOMAIN = re.compile(r"{0}(?:\.{0})*".format(LABEL))
USERNAME = re.compile(r"[a-z_][a-z0-9_-]{0,31}")
TIMEZONE = re.compile(r"[A-Za-z0-9_+-]+(?:/[A-Za-z0-9_+-]+)*")
# sshd accepts only hybrid post-quantum keys.
KEY_TYPES = {"ssh-mldsa44-ed25519"}
# Recognised in authorized_keys (key_id) and named in the error message.
CLASSIC_KEY_TYPES = {
    "ssh-ed25519", "ssh-rsa", "ssh-dss",
    "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521",
    "sk-ssh-ed25519@openssh.com", "sk-ecdsa-sha2-nistp256@openssh.com",
}
KEY_HINT = ("only ssh-mldsa44-ed25519 keys can log in (post-quantum; create one with "
            "OpenSSH 10.6 or newer: ssh-keygen -t mldsa44-ed25519)")


def log(msg):
    print("vapp-seed: " + msg, flush=True)


def load_defaults():
    defaults = dict(BUILTIN_DEFAULTS)
    try:
        with open(DEFAULTS_FILE) as f:
            defaults.update({k: v for k, v in json.load(f).items() if v})
    except (FileNotFoundError, ValueError) as e:
        log("WARNING: %s unreadable (%s); using built-in defaults" % (DEFAULTS_FILE, e))
    return defaults


def read_ovf_env(attempts=10, delay=1):
    """Return guestinfo.ovfEnv. vmware-rpctool talks to the hypervisor
    directly, so this works before vmtoolsd is running."""
    for _ in range(attempts):
        result = subprocess.run(["vmware-rpctool", "info-get guestinfo.ovfEnv"],
                                capture_output=True, text=True)
        if result.returncode == 0 and result.stdout.strip():
            return result.stdout
        time.sleep(delay)
    return None


def parse_properties(xml_text):
    root = ET.fromstring(xml_text)
    props = {}
    for prop in root.iter("{%s}Property" % OVF_ENV_NS):
        key = prop.get("{%s}key" % OVF_ENV_NS)
        if key:
            value = prop.get("{%s}value" % OVF_ENV_NS) or ""
            # Passwords may legitimately start or end with spaces.
            props[key] = value if key == "vm_password" else value.strip()
    return props


def platform_source():
    """ovf-env (VMware) or cidata (QEMU / KVM), from the build."""
    try:
        with open(SOURCE_FILE) as f:
            source = f.read().strip()
    except FileNotFoundError:
        return "ovf-env"
    return source if source in SOURCE_NAMES else "ovf-env"


def find_cidata(timeout=20):
    """Device of the cloud-init drive (label cidata), or None. udev may
    still be probing devices this early in the boot: wait a little."""
    subprocess.run(["udevadm", "settle", "--timeout=10"], capture_output=True)
    end = time.monotonic() + timeout
    while True:
        for label in (CIDATA_LABEL, CIDATA_LABEL.upper()):
            res = subprocess.run(["blkid", "-c", "/dev/null", "-t", "LABEL=" + label,
                                  "-o", "device"], capture_output=True, text=True)
            devs = res.stdout.split()
            if devs:
                return sorted(devs)[0]
        if time.monotonic() >= end:
            return None
        time.sleep(1)


def read_cidata_files(dev):
    """{name: text} of the NoCloud files on the drive (read-only mount)."""
    os.makedirs(CIDATA_MOUNT, mode=0o700, exist_ok=True)
    subprocess.run(["mount", "-o", "ro,nosuid,nodev,noexec", dev, CIDATA_MOUNT],
                   check=True, capture_output=True, text=True)
    try:
        files = {}
        for name in ("meta-data", "user-data", "vendor-data", "network-config"):
            try:
                with open(os.path.join(CIDATA_MOUNT, name), encoding="utf-8") as f:
                    files[name] = f.read()
            except FileNotFoundError:
                pass
        return files
    finally:
        subprocess.run(["umount", CIDATA_MOUNT], capture_output=True)


def yaml_dict(text, name):
    """A YAML mapping (user-data, vendor-data, ...) or {} with a log line."""
    import yaml 
    if not text or not text.strip():
        return {}
    try:
        data = yaml.safe_load(text)
    except yaml.YAMLError as e:
        log("WARNING: %s is not valid YAML (%s); ignored" % (name, str(e).splitlines()[0]))
        return {}
    if not isinstance(data, dict):
        log("WARNING: %s is not a mapping; ignored" % name)
        return {}
    return data


def nic_names_by_mac():
    names = {}
    try:
        entries = sorted(os.listdir(NET_CLASS_DIR))
    except FileNotFoundError:
        return names
    for name in entries:
        if name == "lo" or not os.path.exists(os.path.join(NET_CLASS_DIR, name, "device")):
            continue
        try:
            with open(os.path.join(NET_CLASS_DIR, name, "address")) as f:
                names[f.read().strip().lower()] = name
        except OSError:
            pass
    return names


def ipv4(value):
    """True for an IPv4 address (optionally with /prefix)."""
    try:
        return ipaddress.ip_interface(str(value)).version == 4
    except ValueError:
        return False


def convert_network(nc):
    """Proxmox network-config (version 1) -> (config for the seed, DNS or
    None). Each NIC is matched by MAC to its name here
    (Proxmox names them eth0, eth1, ...); IPv6 is dropped (disabled in the
    image); a NIC without a usable IPv4 entry gets DHCPv4. None when nothing
    usable is left (the caller falls back to DHCP on the first NIC)."""
    if not isinstance(nc, dict) or nc.get("version") != 1 or not isinstance(nc.get("config"), list):
        if nc:
            log("WARNING: network-config is not version 1; using DHCP")
        return None, None
    by_mac = nic_names_by_mac()
    physical, dns, static = [], {"nameservers": [], "search": []}, False
    for entry in nc["config"]:
        if not isinstance(entry, dict):
            continue
        kind = entry.get("type")
        if kind == "physical":
            mac = str(entry.get("mac_address") or "").lower()
            name = by_mac.get(mac)
            if not name:
                log("WARNING: network-config: no NIC with MAC %s here; skipped" % (mac or "?"))
                continue
            subnets = []
            for sub in entry.get("subnets") or []:
                stype = sub.get("type") if isinstance(sub, dict) else None
                if stype in ("dhcp", "dhcp4"):
                    subnets.append({"type": "dhcp4"})
                elif stype == "static" and ipv4(sub.get("address")):
                    keep = {k: str(sub[k]) for k in ("address", "netmask", "gateway") if sub.get(k)}
                    if "gateway" in keep and not ipv4(keep["gateway"]):
                        del keep["gateway"]
                    subnets.append(dict(keep, type="static"))
                    static = True
                    for a in sub.get("dns_nameservers") or []:
                        if ipv4(a):
                            dns["nameservers"].append(str(a))
                else:
                    log("network-config: %s entry %s left out (IPv6 is off)" % (name, stype))
            physical.append({"type": "physical", "name": name,
                             "subnets": subnets or [{"type": "dhcp4"}]})
        elif kind == "nameserver":
            dns["nameservers"] += [str(a) for a in entry.get("address") or [] if ipv4(a)]
            dns["search"] += [str(d) for d in entry.get("search") or []
                              if DOMAIN.fullmatch(str(d))]
    if not physical:
        return None, None
    config = list(physical)
    if dns["nameservers"] or dns["search"]:
        config.append({"type": "nameserver", "address": dns["nameservers"],
                       "search": dns["search"]})
    return {"network": {"version": 1, "config": config}}, (dns if static else None)


def read_cidata():
    """Settings from the cloud-init drive as vApp-like properties plus
    extras (network, dns), or (None, None) when there is no usable drive."""
    dev = find_cidata()
    if not dev:
        log("ERROR: no cloud-init drive (label %s) found; keeping previous settings"
            % CIDATA_LABEL)
        return None, None
    try:
        files = read_cidata_files(dev)
    except (subprocess.CalledProcessError, OSError) as e:
        log("ERROR: reading the cloud-init drive %s failed (%s); keeping previous settings"
            % (dev, (getattr(e, "stderr", "") or str(e)).strip()))
        return None, None
    meta = yaml_dict(files.get("meta-data"), "meta-data")
    user = yaml_dict(files.get("user-data"), "user-data")
    vendor = yaml_dict(files.get("vendor-data"), "vendor-data")
    import yaml
    try:
        nc = yaml.safe_load(files.get("network-config") or "") or None
    except yaml.YAMLError:
        log("WARNING: network-config is not valid YAML; using DHCP")
        nc = None
    network, dns = convert_network(nc)

    props = {}
    try:
        with open(SMBIOS_UUID) as f:
            props["vm_uuid"] = f.read().strip().lower()
    except OSError as e:
        log("WARNING: %s unreadable: %s" % (SMBIOS_UUID, e))

    hostname = str(user.get("hostname") or meta.get("local-hostname") or "").strip()
    domain = ""
    fqdn = str(user.get("fqdn") or "").strip()
    if "." in hostname:
        hostname, domain = hostname.split(".", 1)
    elif fqdn.startswith(hostname + ".") and hostname:
        domain = fqdn[len(hostname) + 1:]
    if not domain and network:
        search = [e.get("search") for e in network["network"]["config"]
                  if e.get("type") == "nameserver"]
        if search and search[0]:
            domain = search[0][0]
    props["vm_hostname"], props["vm_domain"] = hostname, domain

    account = user.get("user")
    if isinstance(account, dict):
        account = account.get("name")
    entry = {}
    for u in user.get("users") or []:
        if isinstance(u, dict) and u.get("name"):
            entry = u
            account = account or u["name"]
            break
    props["vm_username"] = str(account or "").strip()
    password = user.get("password") or entry.get("hashed_passwd") or entry.get("passwd") or ""
    password = str(password)
    if CRYPT_HASH.fullmatch(password):
        props["vm_password_hash"] = password
    elif password:
        # Proxmox always hashes cipassword; a plain one came from elsewhere.
        props["vm_password"] = password
    # Keys: Proxmox's SSH key field (user-data) and the vendor snippet.
    # Proxmox VE checks the field with its own older ssh-keygen, which
    # refuses post-quantum keys, so those come in the snippet.
    keys = []
    for src in (user.get("ssh_authorized_keys") or entry.get("ssh_authorized_keys"),
                vendor.get("ssh_authorized_keys")):
        keys += [src] if isinstance(src, str) else list(src or [])
    props["vm_ssh_key"] = ",".join(str(k).strip() for k in keys if str(k).strip())
    tz = vendor.get("timezone") or user.get("timezone") or ""
    props["vm_timezone"] = str(tz).strip()
    return props, {"network": network, "dns": dns}


def is_public_key(key):
    parts = key.split()
    if len(parts) < 2 or parts[0] not in KEY_TYPES:
        return False
    try:
        return len(base64.b64decode(parts[1], validate=True)) > 0
    except (binascii.Error, ValueError):
        return False


def valid_timezone(tz):
    if not TIMEZONE.fullmatch(tz) or ".." in tz:
        return False
    return os.path.isfile(os.path.join(ZONEINFO, tz))


def validate(props, defaults, source="ovf-env"):
    """Return (values, errors). values["password_hash"]: the password as
    a crypt hash when the source gives one (cloud-init drive), else ""."""
    v = {key: props.get(key, "") or defaults.get(key, "") for key in FIELDS}
    v["vm_uuid"] = v["vm_uuid"].lower()
    v["password_hash"] = props.get("vm_password_hash", "")
    errors = []

    if source == "cidata":
        if not UUID_ANY.fullmatch(v["vm_uuid"]):
            errors.append("SMBIOS UUID %r is not a UUID" % v["vm_uuid"])
        if v["password_hash"] and not CRYPT_HASH.fullmatch(v["password_hash"]):
            errors.append("password is not a crypt hash (as Proxmox writes it)")
    elif not UUID7.fullmatch(v["vm_uuid"]):
        errors.append("vm_uuid %r is not a UUIDv7" % v["vm_uuid"])
    if v["password_hash"]:
        v["vm_password"] = ""
    elif not v["vm_password"] and UUID_ANY.fullmatch(v["vm_uuid"]):
        v["vm_password"] = v["vm_uuid"][-12:]
    if len(v["vm_password"]) > 255:
        errors.append("vm_password must be at most 255 characters")
    if any(ord(c) < 32 or ord(c) == 127 for c in v["vm_password"]):
        errors.append("vm_password must not contain control characters")
    if not (len(v["vm_hostname"]) <= 64 and HOSTNAME.fullmatch(v["vm_hostname"])):
        errors.append("vm_hostname %r must be 1-64 letters, digits or '-', "
                      "no dots, not starting or ending with '-'" % v["vm_hostname"])
    if not (len(v["vm_domain"]) <= 64 and DOMAIN.fullmatch(v["vm_domain"])):
        errors.append("vm_domain %r is not a valid DNS domain of 1-64 characters"
                      % v["vm_domain"])
    if not valid_timezone(v["vm_timezone"]):
        errors.append("vm_timezone %r is not a known time zone (e.g. UTC, Asia/Jakarta)"
                      % v["vm_timezone"])
    if not USERNAME.fullmatch(v["vm_username"]):
        errors.append("vm_username %r must be 1-32 lowercase letters, digits, '_' or '-', "
                      "starting with a letter or '_'" % v["vm_username"])
    elif v["vm_username"] == "root":
        errors.append("vm_username must not be root")

    raw_keys = v["vm_ssh_key"]
    keys = [k.strip() for k in raw_keys.split(",") if k.strip()]
    # vApp: one property of up to 8000 characters (one post-quantum key is
    # about 1,850); the cloud-init drive carries a list (Proxmox: several keys).
    max_len = 16000 if source == "cidata" else 8000
    if not 80 <= len(raw_keys) <= max_len:
        errors.append("vm_ssh_key must be 80-%d characters (got %d)" % (max_len, len(raw_keys)))
    elif not keys:
        errors.append("vm_ssh_key has no keys")
    for i, key in enumerate(keys, 1):
        kind = key.split()[0] if key.split() else ""
        if kind in CLASSIC_KEY_TYPES:
            errors.append("vm_ssh_key #%d is an %s key: %s" % (i, kind, KEY_HINT))
        elif not is_public_key(key):
            errors.append("vm_ssh_key #%d is not a valid public key (%s): %.40s..."
                          % (i, KEY_HINT, key))
    v["vm_ssh_key"] = keys

    return v, errors


_LIBCRYPT = None


def _libcrypt():
    """libxcrypt; Python has no crypt module any more."""
    global _LIBCRYPT
    if _LIBCRYPT is None:
        lib = ctypes.CDLL(LIBCRYPT, use_errno=True)
        lib.crypt.argtypes = [ctypes.c_char_p, ctypes.c_char_p]
        lib.crypt.restype = ctypes.c_char_p
        lib.crypt_gensalt.argtypes = [ctypes.c_char_p, ctypes.c_ulong,
                                      ctypes.c_char_p, ctypes.c_int]
        lib.crypt_gensalt.restype = ctypes.c_char_p
        _LIBCRYPT = lib
    return _LIBCRYPT


def hash_password(password, setting=None):
    """yescrypt hash ($y$) with a new random
    salt; with setting (an existing hash, $y$ or $6$): the hash of password
    with that hash's method and salt, for comparing."""
    lib = _libcrypt()
    if setting is None:
        # Default cost; random salt from the kernel (rbytes NULL).
        salt = lib.crypt_gensalt(b"$y$", 0, None, 0)
        if not salt:
            raise OSError(ctypes.get_errno(), "crypt_gensalt failed")
    else:
        salt = setting.encode()
    out = lib.crypt(password.encode(), salt)
    if not out or out.startswith(b"*"):
        raise ValueError("crypt failed")
    return out.decode()


def password_matches(password, pw_hash):
    """password gives pw_hash (yescrypt or SHA-512)."""
    if not pw_hash or not pw_hash.startswith(("$y$", "$6$")):
        return False
    try:
        return hmac.compare_digest(hash_password(password, pw_hash), pw_hash)
    except (OSError, ValueError):
        return False


def user_exists(name):
    try:
        pwd.getpwnam(name)
        return True
    except KeyError:
        return False


def load_state():
    try:
        with open(STATE_FILE) as f:
            return json.load(f)
    except (FileNotFoundError, ValueError):
        return {}


def write_if_changed(path, content, mode=0o600):
    try:
        with open(path) as f:
            if f.read() == content:
                return False
    except FileNotFoundError:
        pass
    os.makedirs(os.path.dirname(path), mode=0o755, exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        os.fchmod(f.fileno(), mode)
        f.write(content)
    os.replace(tmp, path)
    return True


def nix_str(value):
    """A Nix string literal; nothing in value is interpreted by Nix."""
    s = str(value).replace("\\", "\\\\").replace('"', '\\"').replace("${", "\\${")
    s = s.replace("\n", "\\n").replace("\r", "\\r").replace("\t", "\\t")
    return '"' + s + '"'


def nix_list(values):
    return "[ " + "".join(nix_str(v) + " " for v in values) + "]"


def network_units(network, dns):
    """networkd settings per NIC: [(name, [address/prefix], gateway)] plus
    name servers and search domains, from convert_network()."""
    nics = []
    for entry in (network or {"network": {"config": []}})["network"]["config"]:
        if entry["type"] != "physical":
            continue
        addresses, gateway = [], None
        for sub in entry["subnets"]:
            if sub["type"] != "static":
                continue
            addr = sub["address"]
            if "/" not in addr:
                addr += "/" + sub.get("netmask", "32")
            addresses.append(ipaddress.ip_interface(addr).with_prefixlen)
            gateway = gateway or sub.get("gateway")
        nics.append((entry["name"], addresses, gateway))
    dns = dns or {"nameservers": [], "search": []}
    return nics, dns["nameservers"], dns["search"]


def apply_network(nics, servers, search):
    """Runtime units for networkd. The names sort before the ones declared
    in vapp.nix, so they win over an older generation."""
    wanted = {}
    for name, addresses, gateway in nics:
        lines = ["# Written by vapp-seed.", "[Match]", "Name=" + name, "", "[Network]"]
        if addresses:
            lines += ["DHCP=no"] + ["Address=" + a for a in addresses]
            lines += ["Gateway=" + gateway] if gateway else []
            lines += ["DNS=" + s for s in servers]
            lines += ["Domains=" + " ".join(search)] if search else []
        else:
            lines.append("DHCP=ipv4")
        lines += ["LinkLocalAddressing=no", "IPv6AcceptRA=no"]
        wanted["04-vapp-%s.network" % name] = "\n".join(lines) + "\n"
    os.makedirs(NETWORK_DIR, mode=0o755, exist_ok=True)
    for name, content in wanted.items():
        write_if_changed(os.path.join(NETWORK_DIR, name), content, mode=0o644)


def hash_file(user):
    return "%s/password-%s.hash" % (STATE_DIR, user)


def vapp_nix(v, state, groups, nics, servers, search):
    """/etc/nixos/vapp.nix: the live values as NixOS options."""
    user = state["username"]
    out = [
        "# Written by vapp-seed at every boot from the VM's properties. Do not",
        "# edit: change the property, or put your own settings in local.nix.",
        "{",
        "  networking.hostName = %s;" % nix_str(v["vm_hostname"]),
        "  networking.domain = %s;" % nix_str(v["vm_domain"]),
        "  time.timeZone = %s;" % nix_str(v["vm_timezone"]),
        "",
        "  users.users.%s = {" % nix_str(user),
        "    isNormalUser = true;",
        "    uid = %d;" % state["uid"],
        "    extraGroups = %s;" % nix_list(groups),
        "    hashedPasswordFile = %s;" % nix_str(hash_file(user)),
        "    openssh.authorizedKeys.keys = [",
    ]
    out += ["      " + nix_str(k) for k in v["vm_ssh_key"]]
    out += ["    ];", "  };"]
    for name, addresses, gateway in nics:
        if not addresses:
            continue    # DHCP is the default of the template
        out += [
            "",
            "  systemd.network.networks.%s = {" % nix_str("05-vapp-" + name),
            "    matchConfig.Name = %s;" % nix_str(name),
            "    address = %s;" % nix_list(addresses),
        ]
        if gateway:
            out.append("    gateway = %s;" % nix_list([gateway]))
        if servers:
            out.append("    dns = %s;" % nix_list(servers))
        if search:
            out.append("    domains = %s;" % nix_list(search))
        out += [
            "    networkConfig = {",
            '      DHCP = "no";',
            '      LinkLocalAddressing = "no";',
            "      IPv6AcceptRA = false;",
            "    };",
            "  };",
        ]
    return "\n".join(out + ["}"]) + "\n"


def run(*cmd):
    """Run a command; a failure raises OSError with its message."""
    res = subprocess.run(cmd, capture_output=True, text=True)
    if res.returncode != 0:
        raise OSError("%s: %s" % (cmd[0], res.stderr.strip() or "exit %d" % res.returncode))


def admin_groups():
    with open(GROUPS_FILE) as f:
        return f.read().split()


def sort_passwd(path="/etc/passwd"):
    """Accounts in the order NixOS writes them at every boot (by UID), so the
    file doesn't change at the next one."""
    with open(path) as f:
        lines = f.read().splitlines()
    lines.sort(key=lambda line: int(line.split(":")[2]))
    write_if_changed(path, "\n".join(lines) + "\n", mode=0o644)


def create_user(state, groups):
    """Create the admin account. After a boot into a generation without it,
    the recorded UID is used again, so the files in its home still match."""
    user = state["username"]
    # No subordinate IDs: NixOS drops ranges it didn't assign itself.
    cmd = ["useradd", "-K", "SUB_UID_COUNT=0", "-K", "SUB_GID_COUNT=0",
           "-g", "users", "-G", ",".join(groups), "-s", SHELL,
           "-p", state["password_hash"]]
    if state.get("uid"):
        cmd += ["-u", str(state["uid"])]
    home = "/home/" + user
    cmd += ["-M" if os.path.isdir(home) else "-m", "-d", home, user]
    run(*cmd)
    sort_passwd()
    entry = pwd.getpwnam(user)
    os.chmod(entry.pw_dir, 0o700)
    state["uid"] = entry.pw_uid


def rename_user(state, new):
    """Rename the account and move its home."""
    old = state["username"]
    run("usermod", "-l", new, "-d", "/home/" + new, "-m", old)
    sort_passwd()
    state["former"] = sorted(set(state.get("former", [])) - {new} | {old})
    state["username"] = new


def drop_former(state):
    """Delete accounts under former names that an older generation created
    again, with their (empty) home, hash file and SSH keys."""
    failures = 0
    for name in state.get("former", []):
        try:
            if user_exists(name):
                run("userdel", name)
                log("deleted account %s (renamed to %s; an older generation "
                    "created it again)" % (name, state["username"]))
            for path in (hash_file(name), os.path.join(KEYS_DIR, name)):
                if os.path.lexists(path):
                    os.remove(path)
            home = "/home/" + name
            if os.path.isdir(home) and not os.listdir(home):
                os.rmdir(home)
        except OSError as e:
            log("ERROR: removing the former account %s failed: %s" % (name, e))
            failures += 1
    return failures


def apply_account(values, pw_hash, state, groups):
    """Account, name, password and keys. Returns the number of failures."""
    failures = 0
    new = values["vm_username"]
    first = not state.get("username")
    if first:
        if user_exists(new):
            log("ERROR: vm_username %s is an existing system account" % new)
            return 1
        state.update(username=new, password_hash=pw_hash)
    account = state["username"]
    if not user_exists(account):
        try:
            create_user(state, groups)
            log("created admin account %s (uid %d)" % (account, state["uid"]))
        except OSError as e:
            log("ERROR: creating %s failed: %s" % (account, e))
            if first:
                state.clear()
            return 1

    if new != account:
        # A former name may be back (created by an older generation).
        if new in state.get("former", []) and user_exists(new):
            failures += drop_former(dict(state, former=[new]))
        if user_exists(new):
            log("ERROR: can't rename %s to %s: user %s already exists" % (account, new, new))
            failures += 1
        else:
            try:
                rename_user(state, new)
                log("vm_username changed: renamed %s to %s" % (account, new))
                account = new
            except OSError as e:
                log("ERROR: renaming %s to %s failed: %s" % (account, new, e))
                failures += 1

    if pw_hash != state["password_hash"]:
        try:
            run("usermod", "-p", pw_hash, account)
            state["password_hash"] = pw_hash
            log("vm_password changed: updated password of %s" % account)
        except OSError as e:
            log("ERROR: setting password of %s failed: %s" % (account, e))
            failures += 1
    write_if_changed(hash_file(account), state["password_hash"] + "\n")
    if write_keys(account, values["vm_ssh_key"]):
        log("SSH keys of %s set from vm_ssh_key (%d key(s))"
            % (account, len(values["vm_ssh_key"])))
    return failures + drop_former(state)


def write_keys(account, keys):
    """The account's authorized keys; True if they changed. A file with the
    same keys is kept: NixOS writes it too, with other blank lines, and AIDE
    would report the difference."""
    path = os.path.join(KEYS_DIR, account)
    try:
        with open(path) as f:
            if [line.strip() for line in f if line.strip()] == keys:
                return False
    except FileNotFoundError:
        pass
    return write_if_changed(path, "\n".join(keys) + "\n", mode=0o444)


def write_audit_rules(account):
    """Audit watches on the account's ~/.ssh and shell start-up files."""
    try:
        entry = pwd.getpwnam(account)
    except KeyError:
        return
    ssh_dir = os.path.join(entry.pw_dir, ".ssh")
    try:
        # A watched folder must exist when the rules are loaded.
        if not os.path.lexists(ssh_dir):
            os.mkdir(ssh_dir, 0o700)
            os.chown(ssh_dir, entry.pw_uid, entry.pw_gid, follow_symlinks=False)
    except OSError as e:
        log("WARNING: %s can't be created: %s" % (ssh_dir, e))
    watches = [("path", os.path.join(entry.pw_dir, f), "shell-startup")
               for f in SHELL_STARTUP_FILES]
    if os.path.isdir(ssh_dir):
        watches.append(("dir", ssh_dir, "ssh-keys"))
    write_if_changed(AUDIT_RULES, "".join(
        "-a always,exit -F arch=%s -F %s=%s -F perm=wa -F key=%s\n" % (arch, field, path, key)
        for field, path, key in watches for arch in ("b64", "b32")))


def apply_hostname(host, domain):
    """/etc/hostname, the kernel's host name and the FQDN in /etc/hosts."""
    changed = write_if_changed("/etc/hostname", host + "\n", mode=0o644)
    if socket.gethostname() != host:
        socket.sethostname(host)
        changed = True
    want = "127.0.0.2 %s.%s %s" % (host, domain, host)
    with open("/etc/hosts") as f:
        lines = f.read().splitlines()
    if want not in [" ".join(line.split()) for line in lines]:
        lines = [line for line in lines if line.split()[:1] != ["127.0.0.2"]]
        write_if_changed("/etc/hosts", "\n".join(lines + [want]) + "\n", mode=0o644)
        changed = True
    return changed


def apply_timezone(tz):
    target = os.path.join(ZONEINFO, tz)
    if os.path.islink(LOCALTIME) and os.readlink(LOCALTIME) == target:
        return False
    tmp = LOCALTIME + ".vapp-seed"
    if os.path.lexists(tmp):
        os.remove(tmp)
    os.symlink(target, tmp)
    os.replace(tmp, LOCALTIME)
    return True


def reset_identity():
    """Reset the per-machine identity; it takes effect after a reboot."""
    # Empty, not removed: systemd then generates and saves a new id.
    with open(MACHINE_ID, "w") as f:
        os.fchmod(f.fileno(), 0o444)
    for path in IDENTITY_FILES + [AIDE_DB]:
        if os.path.lexists(path):
            os.remove(path)
    for name in os.listdir(SSH_HOST_KEY_DIR):
        if name.startswith("ssh_host_"):
            os.remove(os.path.join(SSH_HOST_KEY_DIR, name))


def main():
    source = platform_source()
    extra = {}
    if source == "cidata":
        props, extra = read_cidata()
        if props is None:
            return 1
    else:
        xml_text = read_ovf_env()
        if xml_text is None:
            log("ERROR: guestinfo.ovfEnv is empty (deployed without vApp properties?); "
                "keeping previous settings")
            return 1
        try:
            props = parse_properties(xml_text)
        except ET.ParseError as e:
            log("ERROR: guestinfo.ovfEnv is not valid XML (%s); keeping previous settings" % e)
            return 1

    values, errors = validate(props, load_defaults(), source)
    if errors:
        for e in errors:
            log("ERROR: " + e)
        log("ERROR: invalid %s; keeping previous settings" % SOURCE_NAMES[source])
        return 1

    state = load_state()
    # Logged right before a reboot, a message can be lost (the journal is
    # not on disk yet): it is kept in the state and logged again here.
    note = state.pop("reboot_note", None)
    if note:
        log("before the last reboot: " + note)
    # Keep the hash while it still matches the password, so nothing changes.
    if values["password_hash"]:
        pw_hash = values["password_hash"]
    elif password_matches(values["vm_password"], state.get("password_hash")):
        pw_hash = state["password_hash"]
    else:
        pw_hash = hash_password(values["vm_password"])

    groups = admin_groups()
    failures = apply_account(values, pw_hash, state, groups)
    try:
        if apply_hostname(values["vm_hostname"], values["vm_domain"]):
            log("host name set to %s.%s" % (values["vm_hostname"], values["vm_domain"]))
        if apply_timezone(values["vm_timezone"]):
            log("time zone set to %s" % values["vm_timezone"])
    except OSError as e:
        log("ERROR: setting the host name or time zone failed: %s" % e)
        failures += 1

    nics, servers, search = network_units(extra.get("network"), extra.get("dns"))
    apply_network(nics, servers, search)

    # No reset on first boot: the image ships without an identity.
    reboot = False
    old_uuid = state.get("vm_uuid")
    if values["vm_uuid"] != old_uuid:
        log("vm_uuid changed: %s -> %s" % (old_uuid or "<none>", values["vm_uuid"]))
        if old_uuid:
            reset_identity()
            state["reboot_note"] = (
                "reset machine identity for vm_uuid %s -> %s; rebooted to apply it"
                % (old_uuid, values["vm_uuid"]))
            log("reset machine identity; rebooting to apply it")
            reboot = True
        # Recorded before the reboot so the next boot doesn't reset again.
        state["vm_uuid"] = values["vm_uuid"]

    if state.get("username"):
        changed = write_if_changed(STATE_FILE, json.dumps(state, indent=2) + "\n")
        content = vapp_nix(values, state, groups, nics, servers, search)
        if write_if_changed(VAPP_NIX, content, mode=0o644):
            log("updated %s; the next nixos-rebuild uses it" % VAPP_NIX)
            changed = True
        if changed:
            write_if_changed(AIDE_ACCEPT_FLAG, "")
    log("settings applied for %s.%s (vm_uuid %s)"
        % (values["vm_hostname"], values["vm_domain"], values["vm_uuid"]))
    if reboot:
        subprocess.run(["systemctl", "reboot", "--no-block"], check=True)
    return 1 if failures else 0


if __name__ == "__main__":
    try:
        status = main()
    finally:
        # Also when the settings could not be read: the account is there.
        name = load_state().get("username")
        if name:
            write_audit_rules(name)
    sys.exit(status)
