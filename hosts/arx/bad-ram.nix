# A memtest-confirmed bad 4 KiB page of RAM. At boot, ask the kernel to
# migrate whatever is on it and never hand it out again.
{ ... }:
let
  badPage = "0x36c5f7000";  # physical address
in
{
  systemd.services.offline-bad-ram-page = {
    description = "Soft-offline bad RAM page ${badPage}";
    # Run as early as possible, before most services start allocating memory.
    wantedBy = [ "sysinit.target" ];
    before = [ "sysinit.target" ];
    unitConfig.DefaultDependencies = false;
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = "echo ${badPage} > /sys/devices/system/memory/soft_offline_page";
  };
}
