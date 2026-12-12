{
  clanLib,
  lib,
  directory,
  ...
}:
{
  _class = "clan.service";
  manifest.name = "dm-dns";
  manifest.description = "Distributed DNS zone propagation for clan networks";
  manifest.categories = [ "Network" ];
  manifest.readme = builtins.readFile ./README.md;
  manifest.exports.out = [ "dataMesher" ];
  manifest.exports.inputs = [ "endpoints" ];

  # Push role — machines that can sign and send the zone file to data-mesher
  roles.push = {
    description = "Can push DNS zone files to the clan via data-mesher";
    interface = { };

    perInstance =
      {
        mkExports,
        machine,
        ...
      }:
      {
        exports = mkExports {
          dataMesher.files = {
            "dns/cnames" = [
              (clanLib.getPublicValue {
                flake = directory;
                generator = "dm-dns-signing-key";
                file = "signing.pub";
                default = throw ''
                  dm-dns: Signing key not yet generated.
                  Run 'clan vars generate ${machine.name} -g dm-dns-signing-key' to generate it.
                '';
              })
            ];
          };
        };

        nixosModule =
          { config, pkgs, ... }:
          {
            # Signing key for zone file distribution via data-mesher
            clan.core.vars.generators.dm-dns-signing-key = {
              share = true;
              files = {
                "signing.key" = { };
                "signing.pub".secret = false;
              };
              runtimeInputs = [ config.services.data-mesher.package ];
              script = ''
                data-mesher generate signing-key \
                  --private-key-path "$out/signing.key" \
                  --public-key-path "$out/signing.pub"
              '';
            };

            environment.systemPackages = [
              (pkgs.writeShellApplication {
                name = "dm-send-dns";
                runtimeInputs = [ config.services.data-mesher.package ];
                text = ''
                  KEY="${config.clan.core.vars.generators.dm-dns-signing-key.files."signing.key".path}"
                  if [ ! -r "$KEY" ]; then
                    echo "Error: cannot read signing key at $KEY (are you root?)"
                    exit 1
                  fi

                  ZONE="${config.clan.core.vars.generators.dm-dns.files."zone.conf".path}"
                  if [ ! -r "$ZONE" ]; then
                    echo "Error: cannot read zone file at $ZONE"
                    exit 1
                  fi

                  data-mesher file update "$ZONE" \
                    --network-id ${config.clan.core.vars.generators.data-mesher-network.files."network.pub".path} \
                    --url http://localhost:7331 \
                    --key "$KEY" \
                    --name "dns/cnames"

                  echo "DNS zone file pushed to data-mesher"
                '';
              })
            ];
          };
      };
  };

  roles.default = {
    description = "DNS zone propagation via data-mesher and unbound";

    interface = { };

    perInstance =
      {
        exports,
        machine,
        mkExports,
        ...
      }:
      {

        exports = mkExports { };

        nixosModule =
          {
            pkgs,
            config,
            ...
          }:
          let
            domain = config.clan.core.settings.domain;

            # Collect all exports from the entire clan (for CNAME entries)
            allExports = clanLib.selectExports (_scope: true) exports;

            # Exports from this machine
            machineExports = clanLib.selectExports (scope: scope.machineName == machine.name) exports;

            # Helper to check if a host is internal (matches *.${domain})
            isInternalHost = host: lib.hasSuffix ".${domain}" host;

            # Helper to extract endpoint name from host: "music.pin" -> "music"
            extractEndpoint = host: lib.removeSuffix ".${domain}" host;

            # Internal hostnames of this machine from endpoint exports
            machineInternalHosts = lib.unique (
              lib.concatLists (
                lib.mapAttrsToList (
                  _scopeKey: exportValue: lib.filter isInternalHost (exportValue.endpoints.hosts or [ ])
                ) machineExports
              )
            );

            # Extract endpoints.hosts from exports, generate CNAME entries for the zone file
            cnameEntries = lib.concatLists (
              lib.mapAttrsToList (
                scopeKey: exportValue:
                let
                  parsed = clanLib.parseScope scopeKey;
                  hostname = parsed.machineName;
                  hosts = exportValue.endpoints.hosts or [ ];
                  internalHosts = lib.filter isInternalHost hosts;
                in
                map (
                  host:
                  let
                    endpoint = extractEndpoint host;
                  in
                  ''local-data: "${endpoint}.${domain}. CNAME ${hostname}.${domain}."''
                ) internalHosts
              ) allExports
            );

            internalListenAddresses = config.clan.core.networking.internalListenAddresses;

            # Zone file content distributed via data-mesher. The local-zone itself
            # is declared in unbound's own config, so it exists before any push.
            zoneContent = lib.concatStringsSep "\n" cnameEntries;

            # Generate local-data entries from networking.hosts
            localDataFromHosts = lib.flatten (
              lib.mapAttrsToList (
                ip: hostnames:
                map (
                  hostname: if lib.hasInfix ":" ip then ''"${hostname}. AAAA ${ip}"'' else ''"${hostname}. A ${ip}"''
                ) (lib.filter (h: h != "localhost") hostnames)
              ) config.networking.hosts
            );

            dmFilesDir = "/var/lib/data-mesher/files/home/dns";
          in
          lib.mkMerge [
            {
              # Zone file content to be signed and pushed to data-mesher
              clan.core.vars.generators.dm-dns = {
                share = true;
                files."zone.conf".secret = false;
                # Regenerate when exports change
                validation.zoneContent = zoneContent;
                runtimeInputs = [ pkgs.coreutils ];
                script = ''
                  cat > "$out/zone.conf" << 'ZONE'
                  ${zoneContent}
                  ZONE
                '';
              };

              # Create dns subdirectory in data-mesher's file storage early in boot
              services.data-mesher.pluginDirectories = [ "dns" ];

              # Add unbound to data-mesher group so it can read distributed zone files
              users.users.unbound.extraGroups = [ config.services.data-mesher.group ];

              # Route only the clan domain to unbound. A dns-delegate is not a
              # default route; DNS= in resolved.conf would be, and would send
              # every query to unbound, which forwards "." back to resolved.
              services.resolved.dnsDelegates.${domain}.Delegate = {
                DNS = "127.0.0.1:5353";
                Domains = "~${domain}";
              };

              services.unbound = {
                enable = true;
                localControlSocketPath = "/run/unbound/unbound.ctl";
                settings = {
                  server = {
                    port = 5353;
                    interface = [ "127.0.0.1" ];
                    access-control = [ "127.0.0.0/8 allow" ];
                    do-not-query-localhost = "no";
                    domain-insecure = [ "${domain}." ];

                    # Answer the whole clan domain locally: names without
                    # local-data are NXDOMAIN instead of being forwarded to
                    # resolved, which routes them straight back here.
                    local-zone = [ ''"${domain}." static'' ];

                    # A/AAAA records from networking.hosts
                    local-data = localDataFromHosts;

                    # Zone data (CNAME entries etc.) distributed via data-mesher
                    include = ''"${dmFilesDir}/*"'';
                  };
                  # Only names outside the clan domain (e.g. CNAME targets) are
                  # forwarded; resolved sends those to the uplink, not back here.
                  forward-zone = [
                    {
                      name = ".";
                      forward-addr = "127.0.0.53@53";
                    }
                  ];
                };
              };

              # Allow unbound's sandbox to access data-mesher's dns file directory
              systemd.services.unbound.after = [ "data-mesher.service" ];
              systemd.services.unbound.serviceConfig.BindReadOnlyPaths = [ dmFilesDir ];

              # Watch for zone file changes from data-mesher and reload unbound
              systemd.paths.unbound-reload-zones = {
                description = "Watch for zone file changes";
                wantedBy = [ "multi-user.target" ];
                pathConfig = {
                  PathChanged = dmFilesDir;
                  Unit = "unbound-reload-zones.service";
                };
              };

              systemd.services.unbound-reload-zones = {
                description = "Reload unbound zone configuration";
                after = [ "unbound.service" ];
                requires = [ "unbound.service" ];
                serviceConfig = {
                  Type = "oneshot";
                  ExecStart = "${config.services.unbound.package}/bin/unbound-control -s /run/unbound/unbound.ctl reload";
                };
              };
            }

            # Restrict internal virtualHosts to VPN addresses only
            (lib.mkIf (internalListenAddresses != [ ]) (
              let
                isIPv6 = addr: builtins.match ".*:.*:.*" addr != null;
                escapeIPv6 = addr: if isIPv6 addr then "[${addr}]" else addr;
                addrs = map escapeIPv6 (
                  internalListenAddresses
                  ++ [
                    "127.0.0.1"
                    "::1"
                  ]
                );
                hostOverrides = lib.listToAttrs (
                  map (host: {
                    name = host;
                    value.listenAddresses = lib.mkDefault addrs;
                  }) machineInternalHosts
                );
              in
              {
                services.nginx.virtualHosts = hostOverrides;
                services.caddy.virtualHosts = hostOverrides;
              }
            ))
          ];
      };
  };

}
