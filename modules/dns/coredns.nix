{ config, pkgs, cfg, ... }:

let
  # Unbound first, as always: it recurses from the root itself. Only when it
  # answers SERVFAIL does the query go on to Cloudflare and Quad9, over
  # DNS-over-TLS (each with its own certificate name, after the %).
  #
  # Recursion depends on the ISP reaching every zone's own name servers. On
  # 2026-12-01 Free lost its route to Google's (216.239.x), so every domain on
  # Google Cloud DNS went SERVFAIL while 1.1.1.1 and 9.9.9.9 still answered.
  #
  # The fallbacks are tried in order, Cloudflare first, moving on when one
  # can't be reached or answers SERVFAIL or REFUSED: on 2026-12-01 Quad9
  # answered REFUSED to everything from the house's address, DoT included.
  #
  # `next` acts on a SERVFAIL reply only. If Unbound doesn't answer at all
  # (stopped, or still working after CoreDNS's 5 s), the client gets SERVFAIL.
  # Unbound validates DNSSEC; the fallback answers are validated by
  # Cloudflare and Quad9, not here.
  fallbacks = [
    "tls://1.1.1.1%cloudflare-dns.com"
    "tls://1.0.0.1%cloudflare-dns.com"
    "tls://9.9.9.9%dns.quad9.net"
    "tls://149.112.112.112%dns.quad9.net"
  ];
  # Indented to sit inside a server block of the Corefile below.
  forwardToUnbound = builtins.concatStringsSep "\n" [
    "    forward . 127.0.0.1:5335 {"
    "        next SERVFAIL"
    "    }"
    "    forward . ${builtins.concatStringsSep " " fallbacks} {"
    "        policy sequential"
    "        failover SERVFAIL REFUSED"
    "    }"
    ""
  ];
in
{
  # CoreDNS sits behind AdGuard Home (the front door on :53, see
  # adguardhome.nix), on 127.0.0.1:5300 only, and forwards to Unbound. It
  # answers names under your domain itself, so they work offline. Its clients
  # are all AdGuard, 127.0.0.1: AdGuard's query log shows which device asked.
  # Unbound's SERVFAILs go on to Cloudflare and Quad9 (forwardToUnbound).
  # The `log` plugin records what reached CoreDNS (AdGuard's cache misses).
  # To keep this off the SD card, CoreDNS logs into its own volatile
  # (RAM-backed) journald namespace, bounded to 16M. Read it with:
  #   journalctl --namespace=coredns -f
  environment.etc."systemd/journald@coredns.conf".text = ''
    [Journal]
    Storage=volatile
    RuntimeMaxUse=16M
  '';

  environment.etc."coredns/Corefile".text = ''
${cfg.domain}:5300 {
    bind 127.0.0.1
    # Wildcard A: *.${cfg.domain} resolves to the homelab server, so local
    # services keep resolving even when the internet is down. fallthrough
    # lets every *other* query type (SOA, TXT, MX, NS, AAAA) drop to the
    # forward below instead of SERVFAILing — without it CoreDNS shadows the
    # whole public zone and breaks Let's Encrypt DNS-01 (SOA + _acme-challenge
    # TXT lookups) and email record lookups on the LAN.
    template IN A {
        match ^(.*)\.${cfg.domain}\.$
        answer "{{ .Name }} 60 IN A ${cfg.localIP}"
        fallthrough
    }
${forwardToUnbound}    log
    errors
    cache 60
}

.:5300 {
    bind 127.0.0.1
${forwardToUnbound}    log
    cache 300
    errors
    prometheus :9153
}
  '';

  services.coredns = {
    enable = true;
  };

  systemd.services.coredns = {
    after = [ "unbound.service" ];
    wants = [ "unbound.service" ];
    # Force a restart when the Corefile changes (NixOS otherwise only
    # restarts services whose unit definitions change, not their external
    # config files).
    restartTriggers = [ config.environment.etc."coredns/Corefile".source ];
  };

  systemd.services.coredns.serviceConfig = {
    ExecStart = [
      ""
      "${pkgs.coredns}/bin/coredns -conf /etc/coredns/Corefile"
    ];
    MemoryMax = "64M";
    # Route query logs into the RAM-backed journald namespace above.
    LogNamespace = "coredns";
  };
}
