{ config, pkgs, cfg, ... }:

{
  # CoreDNS sits behind AdGuard Home (the front door on :53, see
  # adguardhome.nix), on 127.0.0.1:5300 only, and forwards to Unbound. It
  # answers names under your domain itself, so they work offline. Its clients
  # are all AdGuard, 127.0.0.1: AdGuard's query log shows which device asked.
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
    forward . 127.0.0.1:5335
    log
    errors
    cache 60
}

.:5300 {
    bind 127.0.0.1
    forward . 127.0.0.1:5335
    log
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
