{ config, lib, ... }:

# Keep DNS out of the kernel's connection tracking (conntrack), and give what
# is left more room.
#
# The firewall tracks every flow it sees, and a DNS query is a new flow at
# each hop: the device to AdGuard Home (:53), AdGuard to CoreDNS (:5300), and
# CoreDNS to Unbound (:5335). A UDP flow stays in the table for 30 s, answered
# or not. On 2026-12-01 Free went down from about 23:36Z to 01:10Z. Every
# internet name then failed after seconds, devices asked again and again, and
# dns1, holding the floating address, filled its 4096-entry table from 23:41Z
# to 01:12Z: "nf_conntrack: table full, dropping packet", 3,479 times. It
# dropped devices' queries and its own VRRP adverts, so the address bounced
# to dns2 and back.
#
# None of this needs tracking. The firewall accepts DNS by port, not by
# connection state, and loopback is accepted whole, so these are untracked
# (NOTRACK, in the raw table, before conntrack sees them):
#
#   - loopback: AdGuard to CoreDNS to Unbound, and keepalived's checks
#   - DNS asked of this node, on udp and tcp 53, and its answers
#   - VRRP (protocol 112), keepalived's adverts to and from its peer
#
# Unbound's and CoreDNS's own queries to the internet stay tracked, so their
# answers come back in through the firewall as replies.
#
# Only with the firewall on: without it (kitchen-music) conntrack isn't loaded.

let
  fw = config.networking.firewall;
in
lib.mkIf fw.enable {
  networking.firewall.extraCommands = ''
    # Our own chains in the raw table, rebuilt on every firewall (re)start.
    for c in bunker-notrack-in:PREROUTING bunker-notrack-out:OUTPUT; do
      chain=''${c%%:*} hook=''${c##*:}
      ip46tables -t raw -D "$hook" -j "$chain" 2>/dev/null || true
      ip46tables -t raw -N "$chain" 2>/dev/null || true
      ip46tables -t raw -F "$chain"
      ip46tables -t raw -I "$hook" -j "$chain"
    done

    ip46tables -t raw -A bunker-notrack-in -i lo -j CT --notrack
    ip46tables -t raw -A bunker-notrack-in -p udp --dport 53 -j CT --notrack
    ip46tables -t raw -A bunker-notrack-in -p tcp --dport 53 -j CT --notrack
    iptables -t raw -A bunker-notrack-in -p 112 -j CT --notrack

    ip46tables -t raw -A bunker-notrack-out -o lo -j CT --notrack
    ip46tables -t raw -A bunker-notrack-out -p udp --sport 53 -j CT --notrack
    ip46tables -t raw -A bunker-notrack-out -p tcp --sport 53 -j CT --notrack
    iptables -t raw -A bunker-notrack-out -p 112 -j CT --notrack
  '';

  networking.firewall.extraStopCommands = ''
    for c in bunker-notrack-in:PREROUTING bunker-notrack-out:OUTPUT; do
      chain=''${c%%:*} hook=''${c##*:}
      ip46tables -t raw -D "$hook" -j "$chain" 2>/dev/null || true
      ip46tables -t raw -F "$chain" 2>/dev/null || true
      ip46tables -t raw -X "$chain" 2>/dev/null || true
    done
  '';

  # What is still tracked (SSH, metrics scrapes, Unbound's and CoreDNS's
  # queries out) gets 8 times the room the Zero 2 W's kernel picks for itself
  # (4096, from its RAM). An entry is about 300 bytes, so a full table is
  # about 10 MB; it takes memory only as it fills. Load nf_conntrack at boot,
  # so these are set before anything uses it; sysctl can't set them before.
  boot.kernelModules = [ "nf_conntrack" ];
  boot.kernel.sysctl = {
    "net.netfilter.nf_conntrack_buckets" = 8192;
    "net.netfilter.nf_conntrack_max" = 32768;
  };
}
