{ config, lib, pkgs, cfg, ... }:

# One floating DNS address, shared by two DNS nodes with keepalived (VRRP).
#
# cfg.vip.address is the address your router hands out as DNS, the only one.
# cfg.vip.primary (dns1) holds it while it is healthy; the other node is its
# backup and takes it over when the primary is drained, fails its checks, or
# is off, so clients never notice.
#
# The nodes talk unicast to each other (no multicast), on the wired interface.
# A node gives up the address, or won't take it, when:
#
#   - it is drained: the file /var/lib/keepalived/drained exists. The deploy
#     creates it before a reboot and removes it once the node is healthy, so a
#     node that has just booted takes nothing by itself. `sudo rm` it to
#     undrain by hand.
#   - DNS on it (AdGuard Home on :53, then CoreDNS) stops answering a name
#     under your domain.
#   - it can't resolve an internet name and its peer can. When both can't (the
#     internet is down), both lose the same priority and nothing moves: names
#     under your domain still answer.
#   - its connection-tracking table is 90% full and its peer's isn't. A full
#     table drops packets before DNS sees them, which the checks above,
#     asked over loopback, barely notice: on 2026-12-01 dns1's full table
#     dropped packets for 90 minutes while it passed them. DNS itself is no
#     longer tracked (conntrack.nix), so this is the backstop.
#
# AdGuard Home listens on every address, so it answers on the floating address
# as well as the node's own; the own addresses keep working.

let
  inherit (lib) mkOption types;
  me = config.networking.hostName;
  failover = config.bunkerDns.failover;
  # This node's own address and prefix, from its static interface config.
  own = builtins.head config.networking.interfaces.${failover.interface}.ipv4.addresses;
  drainFile = "/var/lib/keepalived/drained";
  dig = "${pkgs.dig}/bin/dig";

  notDrained = pkgs.writeShellScript "vrrp-not-drained" ''
    [ ! -e ${drainFile} ]
  '';
  localNames = pkgs.writeShellScript "vrrp-local-names" ''
    [ "$(${dig} +short +time=2 +tries=1 @127.0.0.1 vrrp-check.${cfg.domain} A)" = "${cfg.localIP}" ]
  '';
  internetNames = pkgs.writeShellScript "vrrp-internet-names" ''
    ${dig} +short +time=2 +tries=1 @127.0.0.1 cloudflare.com A | ${pkgs.gnugrep}/bin/grep -q .
  '';
  # Passes while the table is under 90% full, or conntrack isn't loaded.
  conntrackRoom = pkgs.writeShellScript "vrrp-conntrack-room" ''
    f=/proc/sys/net/netfilter/nf_conntrack
    [ -r "$f"_count ] || exit 0
    read -r count < "$f"_count
    read -r max < "$f"_max
    [ $((count * 10)) -lt $((max * 9)) ]
  '';
in
{
  options.bunkerDns.failover = {
    interface = mkOption {
      type = types.str;
      description = "The wired interface the floating address lives on. Its first static IPv4 address is this node's own.";
    };
    peer = mkOption {
      type = types.str;
      description = "The other DNS node's own address.";
    };
  };

  # Without cfg.vip (an older config.local.nix), the nodes have no floating
  # address and answer on their own only, as before.
  config = lib.mkIf (cfg ? vip) {
    services.keepalived = {
      enable = true;
      # VRRP and AH through the firewall.
      openFirewall = true;
      # Refuse to run a check that a non-root user could change. Ours are in
      # the Nix store, and run as keepalived_script.
      enableScriptSecurity = true;
      vrrpScripts = {
        # weight 0: failing puts the node in FAULT. init_fail: a script counts
        # as failing until it has passed `rise` times, so a node that has just
        # started takes nothing until it answers.
        not_drained = {
          script = "${notDrained}";
          interval = 2;
          timeout = 2;
          fall = 1;
          rise = 1;
          extraConfig = "init_fail";
        };
        local_names = {
          script = "${localNames}";
          interval = 3;
          timeout = 3;
          fall = 2;
          rise = 2;
          extraConfig = "init_fail";
        };
        internet_names = {
          script = "${internetNames}";
          interval = 5;
          timeout = 5;
          fall = 3;
          rise = 2;
          weight = -60;
          extraConfig = "init_fail";
        };
        # -100 puts a full primary (150) below a backup with room (100); with
        # the internet down for both, 1 (keepalived's floor) against 40. Both
        # full, the primary keeps the address.
        conntrack_room = {
          script = "${conntrackRoom}";
          interval = 3;
          timeout = 2;
          fall = 2;
          rise = 5;
          weight = -100;
        };
      };
      vrrpInstances.dns = {
        interface = failover.interface;
        virtualRouterId = 53;
        # The primary at 150, the backup at 100. The internet check takes 60
        # off, which puts the primary below the backup only when the backup
        # still passes; a full conntrack table takes 100 off. The drain and
        # local-name checks put a node in FAULT: it holds nothing and the
        # other takes over.
        priority = if me == cfg.vip.primary then 150 else 100;
        unicastSrcIp = own.address;
        unicastPeers = [ failover.peer ];
        virtualIps = [{
          addr = "${cfg.vip.address}/${toString own.prefixLength}";
          dev = failover.interface;
        }];
        trackScripts = [ "not_drained" "local_names" "internet_names" "conntrack_room" ];
        extraConfig = ''
          # Drop VRRP packets from anything but the peer.
          check_unicast_src
          # Repeat the gratuitous ARP every minute while master, so the router
          # and switches keep the address on this node's MAC.
          garp_master_refresh 60
        '';
      };
    };

    # The checks run as this user, not root.
    users.users.keepalived_script = {
      isSystemUser = true;
      group = "keepalived_script";
    };
    users.groups.keepalived_script = { };

    # Where the drain file goes. On the SD card, so a drain survives a reboot.
    systemd.tmpfiles.rules = [ "d /var/lib/keepalived 0755 root root -" ];

    observability.monitoredServices = [ "keepalived" ];
  };
}
