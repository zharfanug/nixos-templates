# At boot: when the swap disk was enlarged, re-create the swap area at the new
# size, with the same UUID and label. Only ever touches the disk that already
# holds the swap area: never a blank or another disk.
{ lib, pkgs, ... }:
let
  swap-grow = pkgs.writeShellApplication {
    name = "swap-grow";
    runtimeInputs = with pkgs; [
      coreutils
      getconf
      gnugrep
      systemd
      util-linux
    ];
    text = ''
      # Wait until the devices found so far are processed: a disk that exists
      # is known by then.
      udevadm settle --timeout=10 || true
      link=/dev/disk/by-label/swap
      [ -e "$link" ] || { echo "$link not present: no swap disk"; exit 0; }
      dev=$(readlink -f "$link")
      [ "$(blkid -p -o value -s TYPE "$dev")" = swap ] || { echo "$dev is not swap; left alone"; exit 0; }

      # Swap header (version 1): last_page at byte 1028, little-endian u32.
      last=$(od -An -t u4 --endian=little -j 1028 -N 4 "$dev" | tr -d ' ')
      area=$(( (last + 1) * $(getconf PAGESIZE) ))
      size=$(blockdev --getsize64 "$dev")
      mib() { echo "$(( $1 / 1048576 )) MiB"; }
      if [ $(( size - area )) -le 1048576 ]; then
        echo "swap $dev: $(mib "$area"), disk $(mib "$size"): nothing to do"
        exit 0
      fi

      uuid=$(blkid -p -o value -s UUID "$dev")
      active=0
      if grep -q "^$dev " /proc/swaps; then
        active=1
        swapoff "$dev"
      fi
      mkswap -U "$uuid" -L swap "$dev" >/dev/null
      # Let udev read it again now, not at some later event.
      udevadm trigger --action=change --settle "$dev" || true
      [ "$active" = 0 ] || swapon "$dev"
      echo "swap grown: $dev $(mib "$area") -> $(mib "$size")"
    '';
  };
in
{
  systemd.services.swap-grow = {
    description = "Grow the swap area to the size of the swap disk";
    after = [ "swap.target" ];
    wantedBy = [ "multi-user.target" ];
    # At boot only, not during a rebuild.
    restartIfChanged = false;
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = lib.getExe swap-grow;
    };
  };
}
