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
  manifest.exports.inputs = [
    "endpoints"
    "peer"
  ];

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
        roles,
        ...
      }:
      {

        exports = mkExports {
          # Per-machine A/AAAA records are published under the signed `dns`
          # namespace with the node's own identity key (data-mesher ADR 0008),
          # so machines come and go without registering keys per file name.
          dataMesher.namespaces = [ "dns" ];
        };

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

            # ---- Per-machine A/AAAA records ------------------------------
            #
            # Mesh services (zerotier, yggdrasil, mycelium, ...) announce their
            # addresses through `peer.hosts`. Every machine publishes only its
            # own addresses, as a fragment under its own signed-namespace path
            # (data-mesher ADR 0008). Receivers accept a fragment only for the
            # machine whose identity key signed it (`dm-dns sync`), so one IP
            # change never regenerates or re-pushes a clan-wide file.
            #
            # Values are read like yggdrasil reads them: plain strings, or var
            # references through the public value store, where a var that is not
            # generated yet yields "" instead of failing evaluation. Only this
            # machine's own vars count: publishing another machine's address
            # under this hostname would be a lie. The internet service announces
            # how to reach a machine from outside, not a mesh address, so it is
            # skipped.
            hostValue =
              item:
              if item ? plain then
                if item.plain == null then "" else item.plain
              else if item ? var && item.var.machine == machine.name then
                clanLib.getPublicValue (item.var // { default = ""; })
              else
                "";

            machineAddresses = lib.unique (
              lib.filter (address: address != "") (
                lib.concatLists (
                  lib.mapAttrsToList (
                    scopeKey: exportValue:
                    lib.optionals ((clanLib.parseScope scopeKey).serviceName != "clan-core/internet") (
                      map (item: lib.trim (hostValue item)) (exportValue.peer.hosts or [ ])
                    )
                  ) machineExports
                )
              )
            );

            # Public identity keys of the dm-dns machines. A fragment's path is
            # the signer's key, which maps it back to the one machine whose
            # records it may contain. Machines without a generated identity yet
            # are left out until they have one.
            identities = lib.filterAttrs (_: pem: pem != null) (
              lib.mapAttrs (
                name: _:
                clanLib.getPublicValue {
                  flake = config.clan.core.settings.directory;
                  machine = name;
                  generator = "data-mesher-node-identity";
                  file = "identity.pub";
                  default = null;
                }
              ) roles.default.machines
            );
            identitiesFile = pkgs.writeText "dm-dns-identities.json" (builtins.toJSON identities);
            addressesFile = pkgs.writeText "dm-dns-addresses.json" (builtins.toJSON machineAddresses);

            # The identity key and certificate that sign the fragment.
            meshVars =
              let
                generators = config.clan.core.vars.generators;
                identity = generators."data-mesher-node-identity" or null;
                network = generators."data-mesher-network" or null;
              in
              if identity == null || network == null then
                null
              else
                {
                  identityKey = toString identity.files."identity.key".path;
                  identityCert = toString identity.files."identity.cert".path;
                  networkPub = toString network.files."network.pub".path;
                };

            hasMachineRecords = meshVars != null && identities ? ${machine.name} && machineAddresses != [ ];

            # Records expire after 24h; the timer refreshes every 6h.
            recordTtl = "24h";
            refreshInterval = "6h";

            # Publishes this machine's records and validates received ones.
            dmDns = pkgs.writers.writePython3Bin "dm-dns" {
              flakeIgnore = [ "E501" ];
            } (builtins.readFile ./dm-dns.py);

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

            # unbound only loads the validated zone, never data-mesher's files.
            zoneDir = "/var/lib/dm-dns";
            unboundControl = "${config.services.unbound.package}/bin/unbound-control -s /run/unbound/unbound.ctl";
          in
          lib.mkMerge [
            {
              # Warn rather than assert: a machine that announces peer.hosts
              # without data-mesher used to silently publish nothing, and
              # failing evaluation here would break such configs outright.
              warnings = lib.optionals (machineAddresses != [ ] && meshVars == null) [
                "dm-dns: '${machine.name}' announces `peer.hosts` but has no data-mesher identity vars, so its A/AAAA records cannot be published. Enable the data-mesher service on this machine."
              ];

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

              # `dm-dns key-id <identity.pub>` names a machine's fragment file.
              environment.systemPackages = [ dmDns ];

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

                    # Records received via data-mesher, validated by dm-dns-zone
                    include = ''"${zoneDir}/*.conf"'';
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

              # Build the validated zone before unbound starts. unbound restarts
              # when the set of identities changes, which re-runs the sync.
              systemd.services.unbound = {
                wants = [ "dm-dns-zone.service" ];
                after = [
                  "data-mesher.service"
                  "dm-dns-zone.service"
                ];
                restartTriggers = [ identitiesFile ];
                # "-": the directory is missing until dm-dns-zone first ran.
                serviceConfig.BindReadOnlyPaths = [ "-${zoneDir}" ];
              };

              # dm-dns-zone parses data received from the network, so it runs as
              # its own unprivileged user. data-mesher's files are 0640 in
              # data-mesher's group.
              users.users.dm-dns = {
                isSystemUser = true;
                group = "dm-dns";
              };
              users.groups.dm-dns = { };

              # Rebuild the zone and reload unbound whenever data-mesher's files
              # change (pushes, new fragments, expiry).
              systemd.paths.dm-dns-zone = {
                description = "Watch for clan DNS zone file changes";
                wantedBy = [ "multi-user.target" ];
                pathConfig = {
                  PathChanged = dmFilesDir;
                  Unit = "dm-dns-zone.service";
                };
              };

              systemd.services.dm-dns-zone = {
                description = "Validate received clan DNS records for unbound";
                after = [ "data-mesher.service" ];
                serviceConfig = {
                  Type = "oneshot";
                  User = "dm-dns";
                  Group = "dm-dns";
                  SupplementaryGroups = [ config.services.data-mesher.group ];
                  StateDirectory = "dm-dns";
                  StateDirectoryMode = "0755";
                  UMask = "0022";
                  ExecStart = lib.concatStringsSep " " [
                    "${dmDns}/bin/dm-dns sync"
                    "--domain ${domain}"
                    "--identities ${identitiesFile}"
                    "--files-dir ${dmFilesDir}"
                    "--out ${zoneDir}/zone.conf"
                  ];
                  # "+": only the reload needs access to unbound's control socket.
                  # "-": fails harmlessly when this runs ahead of unbound's start.
                  ExecStartPost = "+-${unboundControl} reload";
                  # A failed run (e.g. the reload failing to spawn) leaves unbound
                  # on the old zone until data-mesher's files change again.
                  Restart = "on-failure";
                  RestartSec = "2s";

                  CapabilityBoundingSet = "";
                  NoNewPrivileges = true;
                  PrivateNetwork = true;
                  RestrictAddressFamilies = [ "AF_UNIX" ];
                  PrivateDevices = true;
                  PrivateTmp = true;
                  ProtectSystem = "strict";
                  ProtectHome = true;
                  ProtectProc = "invisible";
                  ProcSubset = "pid";
                  ProtectClock = true;
                  ProtectHostname = true;
                  ProtectKernelLogs = true;
                  ProtectKernelModules = true;
                  ProtectKernelTunables = true;
                  ProtectControlGroups = true;
                  RestrictNamespaces = true;
                  RestrictRealtime = true;
                  RestrictSUIDSGID = true;
                  LockPersonality = true;
                  MemoryDenyWriteExecute = true;
                  SystemCallArchitectures = "native";
                  SystemCallFilter = [
                    "@system-service"
                    "~@privileged @resources"
                  ];
                };
              };
            }

            # Publish this machine's own A/AAAA records into the shared zone.
            (lib.mkIf hasMachineRecords {
              systemd.services.dm-dns-publish = {
                description = "Publish this machine's A/AAAA records to the clan DNS zone";
                wantedBy = [ "multi-user.target" ];
                after = [
                  "data-mesher.service"
                  "network-online.target"
                ];
                wants = [
                  "data-mesher.service"
                  "network-online.target"
                ];
                path = [ config.services.data-mesher.package ];
                serviceConfig = {
                  # No RemainAfterExit: the timer can only start an inactive unit.
                  Type = "oneshot";
                  # The identity key and certificate are secret vars owned by the
                  # data-mesher user.
                  User = config.services.data-mesher.user;
                  Group = config.services.data-mesher.group;
                  ExecStart = lib.concatStringsSep " " [
                    "${dmDns}/bin/dm-dns publish"
                    "--machine ${machine.name}"
                    "--domain ${domain}"
                    "--identities ${identitiesFile}"
                    "--addresses ${addressesFile}"
                    "--network-id ${meshVars.networkPub}"
                    "--key ${meshVars.identityKey}"
                    "--cert ${meshVars.identityCert}"
                    "--ttl ${recordTtl}"
                  ];
                  # The node may not have joined the network yet right after boot.
                  Restart = "on-failure";
                  RestartSec = "15s";
                };
              };

              systemd.timers.dm-dns-publish = {
                description = "Refresh this machine's clan DNS records before they expire";
                wantedBy = [ "timers.target" ];
                timerConfig = {
                  OnBootSec = "20s";
                  OnUnitActiveSec = refreshInterval;
                  RandomizedDelaySec = "5m";
                };
              };
            })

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
