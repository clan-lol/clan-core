{ lib, ... }:
let
  inherit (lib)
    concatMapAttrsStringSep
    flip
    mapAttrs
    ;
in
{
  _class = "clan.service";
  manifest.name = "wifi";
  manifest.description = "Pre-configure Wi-Fi networks to connect to";
  manifest.categories = [ "Network" ];
  manifest.readme = builtins.readFile ./README.md;

  roles.default = {
    description = "Placeholder role to apply the Wi-Fi service";
    interface = {
      options.networks = lib.mkOption {
        type = lib.types.attrsOf (
          lib.types.submodule (
            { ... }:
            {
              options = {
                enable = lib.mkOption {
                  type = lib.types.bool;
                  default = true;
                  description = "Enable this Wi-Fi network";
                };
                autoConnect = lib.mkOption {
                  type = lib.types.bool;
                  default = true;
                  description = "Automatically try to join this Wi-Fi network";
                };
                keyMgmt = lib.mkOption {
                  type = lib.types.str;
                  default = "wpa-psk";
                  description = ''
                    Key management used for the connection.
                    One of "none" (WEP or no password protection), "ieee8021x" (Dynamic WEP), "owe" (Opportunistic Wireless Encryption), "wpa-psk" (WPA2 + WPA3 personal),
                    "sae" (WPA3 personal only), "wpa-eap" (WPA2 + WPA3 enterprise) or "wpa-eap-suite-b-192" (WPA3 enterprise only).
                  '';
                };
              };
            }
          )
        );
        default = { };
        example = {
          home = { };
          guest = {
            autoConnect = false;
            keyMgmt = "wpa-eap";
          };
        };
        description = ''
          List of Wi-Fi networks to configure for connection.
          Each attribute name is an internal identifier (not the SSID).
          For each network, you will be prompted to enter the SSID and password as secrets.
        '';
      };
    };

    perInstance =
      { instanceName, settings, ... }:
      {
        nixosModule =
          { pkgs, config, ... }:
          let
            password_path =
              network_name: config.clan.core.vars.generators."wifi.${network_name}".files.password.path;

            ssid_path =
              network_name: config.clan.core.vars.generators."wifi.${network_name}".files.network-name.path;

            secret_generator = name: networkCfg: {
              name = "wifi.${name}";
              value = {
                prompts = {
                  network-name.type = "line";
                  network-name.persist = true;
                  network-name.description = "name of the Wi-Fi network";
                }
                // lib.optionalAttrs (networkCfg.keyMgmt != "none") {
                  password.type = "hidden";
                  password.persist = true;
                };
                share = true;
              };
            };
          in
          lib.mkIf (settings.networks != { }) {

            clan.core.vars.generators = lib.mapAttrs' secret_generator settings.networks;

            networking.networkmanager.enable = true;

            networking.networkmanager.ensureProfiles.environmentFiles = [
              "/run/secrets/NetworkManager/wifi-secrets-${instanceName}"
            ];

            networking.networkmanager.ensureProfiles.profiles = flip mapAttrs settings.networks (
              name: networkCfg:
              {
                connection.id = "$ssid_${name}";
                connection.type = "wifi";
                connection.autoconnect = networkCfg.autoConnect;
                wifi.mode = "infrastructure";
                wifi.ssid = "$ssid_${name}";
              }
              // lib.optionalAttrs (networkCfg.keyMgmt != "none") {
                wifi-security.psk = "$pw_${name}";
                wifi-security.key-mgmt = networkCfg.keyMgmt;
              }
            );

            # service to generate the environment file containing all secrets, as
            #   expected by the nixos NetworkManager-ensure-profile service
            systemd.services."NetworkManager-setup-secrets-${instanceName}" = {
              description = "Generate Wi-Fi secrets for NetworkManager";
              requiredBy = [ "NetworkManager-ensure-profiles.service" ];
              partOf = [ "NetworkManager-ensure-profiles.service" ];
              before = [ "NetworkManager-ensure-profiles.service" ];
              serviceConfig = {
                Type = "oneshot";
                UMask = "0077";
                ExecStart = pkgs.writeShellScript "wifi-secrets" ''
                  set -euo pipefail

                  env_file=/run/secrets/NetworkManager/wifi-secrets-${instanceName}
                  mkdir -p "$(dirname "$env_file")"
                  # Recreate the file, since truncating it would keep the
                  #   permissions of an existing one
                  rm -f "$env_file"

                  # Generate the secrets file
                  echo "Generating wifi secrets file: $env_file"
                  ${flip (concatMapAttrsStringSep "\n") settings.networks (
                    name: networkCfg:
                    ''
                      echo "ssid_${name}=\"$(cat "${ssid_path name}")\"" >> "$env_file"
                    ''
                    + lib.optionalString (networkCfg.keyMgmt != "none") ''
                      echo "pw_${name}=\"$(cat "${password_path name}")\"" >> "$env_file"
                    ''
                  )}
                '';
              };
            };
          };
      };
  };
}
