# Time with NTS (authenticated NTP): outbound TCP 4460 and UDP 123.
{
  services.chrony = {
    enable = true;
    enableNTS = true;
    servers = [
      "time.cloudflare.com"
      "nts.netnod.se"
      "ptbtime1.ptb.de"
      "ptbtime2.ptb.de"
    ];
    # Step the clock when it is off by more than 1 s, at boot only.
    makestep = {
      enable = true;
      threshold = 1;
      limit = 3;
    };
    enableRTCTrimming = false;
    extraConfig = ''
      rtcsync
      # Adjust the clock only when at least 2 sources agree.
      minsources 2
      # The clock may be too wrong at boot to check certificate dates.
      nocerttimecheck 1
      maxupdateskew 100.0
    '';
  };
}
