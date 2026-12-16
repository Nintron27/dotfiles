# Hytale dedicated server.
#
# Follows the official server manual:
# https://support.hytale.com/hc/en-us/articles/45326769420827-Hytale-Server-Manual
#
# The server binaries are not in the Nix store on purpose. Clients and servers
# must run the exact same protocol version, and the server updates itself
# (downloads to updater/staging/, then exits with code 8). Pinning it in Nix
# would lock players out after every game patch until this file was bumped.
# Nix owns the service, Java, JVM flags, and firewall; everything under
# /var/lib/hytale is the server's state.
#
# First start (one time):
#   1. Deploy. With no install present, the service fetches the public
#      HytaleServer.jar from maven.hytale.com and starts it in --bootstrap mode.
#   2. `hytale-console auth login device`, then open the URL from
#      `journalctl -fu hytale-server` and sign in.
#   3. `hytale-console update setup` (or `update download` if that doesn't
#      install). The bootstrap writes Assets.zip and Server/ (carrying over
#      the auth from step 2), exits, and the real server starts right away.
#
# Admin: `hytale-console <command>` (no leading slash needed); output goes to
# the journal. Players connect to arx.stelo.finance (port 5520 is the default).
# Router: forward UDP 5520 to arx. QUIC only, no TCP.
{ config, lib, pkgs, ... }:
let
  port = 5520;
  stateDir = "/var/lib/hytale";
  fifo = "/run/hytale-server.stdin";
  java = pkgs.jdk25_headless; # The manual requires Java 25.

  jvmOpts = [
    # The manual's minimum is 4G. View distance is the main thing that drives
    # memory use; it recommends capping it at 12 chunks.
    "-Xms4G"
    "-Xmx6G"
  ];

  serverArgs = [
    "--assets" "../Assets.zip"
    "--bind" "0.0.0.0:${toString port}"
    # The same defaults as the vendor start.sh: periodic world backups into
    # Server/backups.
    "--backup" "--backup-dir" "backups" "--backup-frequency" "30"
  ];

  launcher = pkgs.writeShellScript "hytale-server-launch" ''
    set -euo pipefail
    cd ${stateDir}

    # Workaround for a server bug (seen in 0.8.0 and 0.8.1, on both OpenJDK
    # and Temurin): when permissions.json is missing, the server writes the
    # default file, flushes a writer it already closed, and dies with
    # "Failed to syncLoad() .../permissions.json: Stream closed". When the file
    # exists, it backs it up to permissions.json.bak and writes its defaults,
    # so an empty object is enough. This does nothing once the file exists.
    seed_permissions() { [ -e permissions.json ] || echo '{}' > permissions.json; }

    # First run: install via the server's own bootstrap mode, which
    # authenticates, downloads the full payload, and exits.
    if [ ! -f Server/HytaleServer.jar ]; then
      if [ ! -f HytaleServer.jar ]; then
        repo=https://maven.hytale.com/release/com/hypixel/hytale/Server
        version=$(curl -fsSL "$repo/maven-metadata.xml" \
          | sed -n 's|.*<release>\(.*\)</release>.*|\1|p')
        echo "[hytale] Fetching bootstrap HytaleServer.jar $version"
        curl -fL -o HytaleServer.jar.part "$repo/$version/Server-$version.jar"
        mv HytaleServer.jar.part HytaleServer.jar
      fi
      echo "[hytale] No install found; starting in bootstrap mode."
      echo "[hytale] Run: hytale-console auth login device, then: hytale-console update setup"
      seed_permissions
      java -jar HytaleServer.jar --bootstrap || true
      [ -f Server/HytaleServer.jar ] || { echo "[hytale] Bootstrap did not complete."; exit 1; }
      # The bootstrap moves auth and config.json into Server/; the permissions
      # file it leaves behind holds only defaults.
      rm -f HytaleServer.jar permissions.json permissions.json.bak
    fi

    # Apply a staged self-update. This copies the same files as the vendor
    # start.sh does (config, saves and mods are kept). If an update ever fails
    # to apply, compare this block with a fresh ${stateDir}/start.sh.
    if [ -f updater/staging/Server/HytaleServer.jar ]; then
      echo "[hytale] Applying staged update..."
      cp -f updater/staging/Server/HytaleServer.jar Server/
      [ -f updater/staging/Server/HytaleServer.aot ] && cp -f updater/staging/Server/HytaleServer.aot Server/
      [ -d updater/staging/Server/Licenses ] && rm -rf Server/Licenses && cp -r updater/staging/Server/Licenses Server/
      [ -f updater/staging/Assets.zip ] && cp -f updater/staging/Assets.zip ./
      [ -f updater/staging/start.sh ] && cp -f updater/staging/start.sh ./
      rm -rf updater/staging
    fi

    cd Server
    seed_permissions
    # The pre-trained AOT cache speeds up boot. The JVM ignores it, with a
    # warning, if it was built for a different JDK build.
    aot=()
    [ -f HytaleServer.aot ] && aot=(-XX:AOTCache=HytaleServer.aot)
    exec java "''${aot[@]}" ${lib.escapeShellArgs jvmOpts} \
      -jar HytaleServer.jar ${lib.escapeShellArgs serverArgs}
  '';

  # Graceful shutdown: ask the server to stop (it saves the world), then wait
  # for it to exit so systemd doesn't SIGKILL it.
  stopScript = pkgs.writeShellScript "hytale-server-stop" ''
    echo stop > ${fifo}
    while kill -0 "$1" 2>/dev/null; do sleep 1; done
  '';

  console = pkgs.writeShellScriptBin "hytale-console" ''
    if [ $# -eq 0 ]; then
      echo "usage: hytale-console <server command...>   (output: journalctl -fu hytale-server)" >&2
      exit 1
    fi
    # The FIFO only exists while hytale-server is running (the socket is bound
    # to the service); without this check, bash's error is a misleading
    # "Permission denied" from trying to create a file in /run.
    if [ ! -p ${fifo} ]; then
      echo "hytale-console: ${fifo} is missing; hytale-server isn't running." >&2
      echo "  systemctl status hytale-server; journalctl -u hytale-server -b" >&2
      exit 1
    fi
    cmd="$*"
    echo "''${cmd#/}" > ${fifo}
  '';
in
{
  users.users.hytale = {
    isSystemUser = true;
    group = "hytale";
    home = stateDir;
  };
  users.groups.hytale = { };
  # Lets nintron use hytale-console and read the server files without sudo.
  users.users.nintron.extraGroups = [ "hytale" ];

  environment.systemPackages = [ console ];

  networking.firewall.allowedUDPPorts = [ port ];

  # stdin is a FIFO held open by systemd (like nixpkgs' minecraft-server), so
  # console commands can be sent to the headless server.
  systemd.sockets.hytale-server = {
    bindsTo = [ "hytale-server.service" ];
    socketConfig = {
      ListenFIFO = fifo;
      SocketUser = "hytale";
      SocketGroup = "hytale";
      SocketMode = "0660";
      RemoveOnStop = true;
      FlushPending = true;
    };
  };

  systemd.services.hytale-server = {
    description = "Hytale dedicated server";
    wantedBy = [ "multi-user.target" ];
    requires = [ "hytale-server.socket" ];
    after = [ "hytale-server.socket" "network-online.target" ];
    wants = [ "network-online.target" ];
    path = [ java pkgs.curl pkgs.coreutils pkgs.gnused ];

    serviceConfig = {
      User = "hytale";
      Group = "hytale";
      StateDirectory = "hytale";
      StateDirectoryMode = "0750";
      WorkingDirectory = stateDir;

      ExecStart = launcher;
      ExecStop = "${stopScript} $MAINPID";
      TimeoutStopSec = "2min";
      StandardInput = "socket";
      StandardOutput = "journal";
      StandardError = "journal";

      # Exit code 8 means "update staged, restart me". The launcher applies the
      # update on the next start.
      Restart = "on-failure";
      RestartForceExitStatus = "8";
      RestartSec = "10s";

      # Hardening (the JVM JIT needs W+X memory, so MemoryDenyWriteExecute stays off).
      NoNewPrivileges = true;
      PrivateTmp = true;
      PrivateDevices = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      ProtectClock = true;
      ProtectHostname = true;
      RestrictSUIDSGID = true;
      RestrictNamespaces = true;
      LockPersonality = true;
      RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
      UMask = "0027";
    };
  };
}
