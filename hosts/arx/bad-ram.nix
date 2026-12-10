# A memtest-confirmed bad 4 KiB page of RAM at physical address 0x36c5f7000.
# Reserve it on the kernel command line so nothing (initrd, ZFS, the kernel
# itself) ever uses it. systemd-boot passes the `$` through unescaped.
{ ... }:
{
  # TODO: Going to bios update, idk if that'll shift this, reupdate with new address memtest after
#  boot.kernelParams = [ "memmap=4K$0x36c5f7000" ];
}
