{
  name = "dm-dns";

  clan = {
    directory = ./.;

    modules.test-endpoint = ./test-endpoint.nix;
    modules.test-peer = ./test-peer.nix;

    inventory = {
      meta.domain = "test";

      machines.server = { };
      machines.client = { };

      instances = {
        dm-dns = {
          module.name = "@clan/dm-dns";
          module.input = "self";
          roles.default.machines.server = { };
          roles.default.machines.client = { };
          roles.default.extraModules = [
            (
              { pkgs, lib, ... }:
              {
                environment.systemPackages = [ pkgs.dnsutils ];
                services.resolved.enable = true;
                services.data-mesher.settings = {
                  log_level = lib.mkForce "debug";
                  # reduce this interval to speed up the test
                  cluster.push_pull_interval = lib.mkForce "5s";
                };
              }
            )
          ];

          roles.push.machines.server = { };
          roles.push.extraModules = [
            (
              { lib, ... }:
              {
                # Deploy the signing key so the test can use it to push zone files
                clan.core.vars.generators.dm-dns-signing-key.files."signing.key".deploy = lib.mkForce true;
              }
            )
          ];
        };

        test-endpoint = {
          module.name = "test-endpoint";
          module.input = "self";
          roles.default.machines.server = { };
        };

        # client announces its own mesh addresses; dm-dns publishes them as
        # A/AAAA records under the signed `dns` namespace.
        test-peer = {
          module.name = "test-peer";
          module.input = "self";
          roles.default.machines.client = {
            settings.addresses = [
              "10.0.0.2"
              "fd00::2"
              # Not an IP: skipped by the publisher instead of breaking unbound.
              "host:22"
            ];
          };
        };

        data-mesher = {
          module.name = "data-mesher";
          roles.default.machines.server = { };
          roles.default.machines.client = { };
          roles.bootstrap.machines = {
            client = { };
            server = { };
          };
        };
      };
    };
  };

  containers = {
    server.networking.hosts."10.0.0.1" = [ "server.test" ];
    client.networking.hosts."10.0.0.1" = [ "server.test" ];
  };

  testScript =
    { nodes, ... }:
    let
      inherit (nodes.server.clan.core.vars) generators;
      clientIdentity = nodes.client.clan.core.vars.generators.data-mesher-node-identity.files;

      networkID = generators.data-mesher-network.files."network.pub".path;
      signingKeyPath = generators.dm-dns-signing-key.files."signing.key".path;
      zoneConfPath = generators.dm-dns.files."zone.conf".path;
    in
    ''
      start_all()

      # Wait for services to start
      server.wait_for_unit("unbound.service")
      client.wait_for_unit("unbound.service")
      server.wait_for_unit("data-mesher.service")
      client.wait_for_unit("data-mesher.service")

      # Verify A record from networking.hosts resolves via unbound
      server.wait_until_succeeds("dig +short @127.0.0.1 -p 5353 server.test A | grep 10.0.0.1")

      # Sign and push the zone file to data-mesher
      server.succeed("data-mesher file update --network-id ${networkID} ${zoneConfPath} --url http://localhost:7331 --key ${signingKeyPath} --name dns/cnames")

      # The path watcher (dm-dns-zone.path) should rebuild the zone and reload unbound.
      # Wait until the CNAME record resolves.
      server.wait_until_succeeds("dig +short @127.0.0.1 -p 5353 myapp.test CNAME | grep server.test", timeout=30)

      # The CNAME target must actually resolve to an address, otherwise the
      # endpoint is unreachable. This is the machine A/AAAA record that only
      # client itself can publish, gossiped to server.
      server.wait_until_succeeds(
        "dig +short @127.0.0.1 -p 5353 client.test A | grep 10.0.0.2",
        timeout=60,
      )
      server.wait_until_succeeds(
        "dig +short @127.0.0.1 -p 5353 client.test AAAA | grep fd00::2",
        timeout=60,
      )

      # Clan names resolve through systemd-resolved, which delegates the clan
      # domain to unbound.
      server.succeed("dig +short @127.0.0.53 server.test A | grep 10.0.0.1")
      client.wait_until_succeeds("dig +short @127.0.0.53 server.test A | grep 10.0.0.1")

      # Unknown clan names are NXDOMAIN at once, not a forwarding loop between
      # unbound and resolved.
      server.succeed("dig +time=2 +tries=1 @127.0.0.1 -p 5353 nope.test A | grep 'status: NXDOMAIN'")
      server.succeed("dig +time=2 +tries=1 @127.0.0.53 nope.test A | grep 'status: NXDOMAIN'")

      # A fragment is accepted only for the machine that signed it, and only
      # as A/AAAA records: client signs records for server, an invalid AAAA
      # and raw unbound config. Only its own valid record may come through.
      # Stop the refresh timer so it cannot republish in between.
      client.succeed("systemctl stop dm-dns-publish.timer")
      client_key = client.succeed("dm-dns key-id ${clientIdentity."identity.pub".path}").strip()
      client.succeed(
          "cat > /tmp/bad.conf <<'EOF'\n"
          'local-data: "server.test. A 6.6.6.6"\n'
          'local-data: "client.test. AAAA host:22"\n'
          'forward-zone:\n'
          '  name: "example.com."\n'
          '  forward-addr: 6.6.6.6\n'
          'local-data: "client.test. A 10.0.0.66"\n'
          "EOF"
      )
      client.succeed(
          "data-mesher file update /tmp/bad.conf --url http://127.0.0.1:7331"
          " --network-id ${networkID}"
          " --key ${clientIdentity."identity.key".path}"
          " --cert ${clientIdentity."identity.cert".path}"
          f" --name dns/{client_key} --expires-in 1h"
      )
      server.wait_until_succeeds("dig +short @127.0.0.1 -p 5353 client.test A | grep -x 10.0.0.66", timeout=60)
      server.succeed("systemctl is-active unbound.service")
      server.succeed("dig +short @127.0.0.1 -p 5353 server.test A | grep -x 10.0.0.1")
      server.fail("grep -r 6.6.6.6 /var/lib/dm-dns")

      # The refresh can run again after the first publish (the timer starts
      # the same unit) and restores client's real records.
      client.succeed("systemctl start dm-dns-publish.service")
      server.wait_until_succeeds("dig +short @127.0.0.1 -p 5353 client.test A | grep -x 10.0.0.2", timeout=60)

      # Names outside the clan domain never reach unbound.
      def unbound_queries():
          return server.succeed(
              "unbound-control -s /run/unbound/unbound.ctl stats_noreset | grep '^total.num.queries=' | cut -d= -f2"
          ).strip()

      before = unbound_queries()
      server.execute("dig +time=2 +tries=1 @127.0.0.53 example.com A")
      after = unbound_queries()
      assert before == after, f"example.com reached unbound ({before} -> {after} queries)"
    '';
}
