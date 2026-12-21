{ ... }:
{
  perSystem =
    { ... }:
    {
      clan.nixosTests.nixos-test-age-backend = {

        name = "nixos-test-age-backend";

        clan = {
          directory = ./.;
          test.useContainers = false;

          machines.machine =
            { lib, pkgs, ... }:
            let
              # Pre-generated fixture: machine private key.
              # Encrypted .age files are in secrets/clan-vars/ (referenced via
              # settings.directory) and included in the nix store automatically.
              fixtures = ./age-fixtures;
            in
            {
              clan.core.vars.settings.secretStore = "age";
              clan.core.vars.enableConsistencyCheck = false;
              clan.core.vars.age.secretLocation = lib.mkForce "/etc/secret-vars";
              clan.core.settings.directory = lib.mkForce ./.;

              # ── Generator declarations ──────────────────────────
              # These tell age.nix what activation scripts to create
              # and where decrypted secrets should appear.
              clan.core.vars.generators.test-generator = {
                files.service-secret = {
                  secret = true;
                  neededFor = "services";
                };
                files.user-secret = {
                  secret = true;
                  neededFor = "users";
                };
                files.activation-secret = {
                  secret = true;
                  neededFor = "activation";
                };
                script = ''
                  echo -n placeholder > "$out"/service-secret
                  echo -n placeholder > "$out"/user-secret
                  echo -n placeholder > "$out"/activation-secret
                '';
              };
              clan.core.vars.generators.shared-generator = {
                share = true;
                files.shared-secret = {
                  secret = true;
                  neededFor = "services";
                };
                script = ''
                  echo -n placeholder > "$out"/shared-secret
                '';
              };
              clan.core.vars.generators.perm-generator = {
                files.perm-secret = {
                  secret = true;
                  neededFor = "services";
                  owner = "nobody";
                  group = "nogroup";
                  mode = "0440";
                };
                script = ''
                  echo -n placeholder > "$out"/perm-secret
                '';
              };

              # ── Simulate upload: place machine key + activation secrets ──
              # In production, `clan machines update` uploads the machine key
              # and pre-decrypted activation secrets via SSH.
              # Encrypted .age files come from the nix store (via settings.directory).
              system.activationScripts.mockAgeUpload = {
                text = ''
                  mkdir -p /etc/secret-vars
                  cp ${fixtures}/key.txt /etc/secret-vars/key.txt
                  chmod 600 /etc/secret-vars/key.txt

                  # Simulate activation secrets uploaded as plaintext by the deployer
                  mkdir -p /etc/secret-vars/activation/per-machine/machine/test-generator
                  ${pkgs.age}/bin/age --decrypt -i /etc/secret-vars/key.txt \
                    -o /etc/secret-vars/activation/per-machine/machine/test-generator/activation-secret \
                    ${./secrets/clan-vars/per-machine/machine/test-generator/activation-secret/activation-secret.age}
                  chmod 400 /etc/secret-vars/activation/per-machine/machine/test-generator/activation-secret
                '';
                deps = [ "specialfs" ];
              };

              # Ensure age.nix activation scripts run after our mock upload
              system.activationScripts.setupSecrets.deps = [ "mockAgeUpload" ];
              system.activationScripts.setupUserSecrets.deps = [ "mockAgeUpload" ];
            };
        };

        testScript = ''
          start_all()
          machine.wait_for_unit("multi-user.target")

          # ── Test 1: Activation scripts ran and created ramfs mounts ──
          machine.succeed("mountpoint -q /run/secrets")
          print("✓ /run/secrets is a mountpoint")

          machine.succeed("mountpoint -q /run/user-secrets")
          print("✓ /run/user-secrets is a mountpoint")

          mount_type = machine.succeed("findmnt -n -o FSTYPE /run/secrets").strip()
          assert mount_type == "ramfs", f"Expected ramfs, got '{mount_type}'"
          print("✓ /run/secrets is ramfs")

          mount_type = machine.succeed("findmnt -n -o FSTYPE /run/user-secrets").strip()
          assert mount_type == "ramfs", f"Expected ramfs, got '{mount_type}'"
          print("✓ /run/user-secrets is ramfs")

          # ── Test 2: Service secrets decrypted at boot ───────────────
          result = machine.succeed("cat /run/secrets/per-machine/machine/test-generator/service-secret").strip()
          assert result == "per-machine-service-secret", f"service-secret: expected 'per-machine-service-secret', got '{result}'"
          print("✓ Service secret decrypted on boot")

          result = machine.succeed("cat /run/secrets/shared/shared-generator/shared-secret").strip()
          assert result == "shared-secret-content", f"shared-secret: expected 'shared-secret-content', got '{result}'"
          print("✓ Shared service secret decrypted on boot")

          # ── Test 3: User secrets decrypted before user creation ─────
          result = machine.succeed("cat /run/user-secrets/per-machine/machine/test-generator/user-secret").strip()
          assert result == "per-machine-user-secret", f"user-secret: expected 'per-machine-user-secret', got '{result}'"
          print("✓ User secret decrypted on boot")

          # ── Test 4: Activation secrets available (uploaded as plaintext) ─
          result = machine.succeed("cat /etc/secret-vars/activation/per-machine/machine/test-generator/activation-secret").strip()
          assert result == "activation-secret-content", f"activation-secret: expected 'activation-secret-content', got '{result}'"
          print("✓ Activation secret available (uploaded plaintext)")

          # ── Test 5: Permissions applied ─────────────────────────────
          stat_result = machine.succeed("stat -c '%U:%G' /run/secrets/per-machine/machine/perm-generator/perm-secret").strip()
          assert stat_result == "nobody:nogroup", f"perm-secret owner: expected 'nobody:nogroup', got '{stat_result}'"
          print("✓ Custom owner/group applied")

          mode_result = machine.succeed("stat -c '%a' /run/secrets/per-machine/machine/perm-generator/perm-secret").strip()
          assert mode_result == "440", f"perm-secret mode: expected '440', got '{mode_result}'"
          print("✓ Custom mode 0440 applied")

          default_mode = machine.succeed("stat -c '%a' /run/secrets/per-machine/machine/test-generator/service-secret").strip()
          assert default_mode == "400", f"service-secret mode: expected '400', got '{default_mode}'"
          print("✓ Default mode 0400 applied")

          # ── Test 6: Machine key exists but is protected ─────────────
          mode = machine.succeed("stat -c '%a' /etc/secret-vars/key.txt").strip()
          assert mode == "600", f"key.txt mode: expected '600', got '{mode}'"
          print("✓ Machine key has mode 0600")

          print("")
          print("═══════════════════════════════════════════════════")
          print("  NixOS age backend integration tests passed!")
          print("  Tested: activation scripts, boot ordering,")
          print("  ramfs, permissions, all secret phases")
          print("═══════════════════════════════════════════════════")
        '';
      };

      # Users-phase secrets with userborn, before /etc/passwd exists: an etc
      # overlay on a tmpfs root makes every boot a first boot.
      clan.nixosTests.nixos-test-age-backend-userborn =
        let
          # yescrypt hash of "hunter2", the content of password-hash.age
          passwordHash = "$y$j9T$gu33Hm1i5FjJy9JqNj2M31$2ROOw08huE9TROA34T7tW39R6zYDhrJht/JpExOBcE2";
          # yescrypt hash of "hunter3", alice's password in rotated-store
          rotatedHash = "$y$j9T$G7X3rEQwsk3VvHp4n3Gsb0$x2adYZpwxP7XrWT6pnE9ts8oLT3pvIC4WHfgC6S0rXB";

          common =
            externalStore:
            {
              config,
              lib,
              pkgs,
              ...
            }:
            {
              clan.core.vars.settings.secretStore = "age";
              clan.core.vars.settings.age.externalStore = externalStore;
              clan.core.vars.enableConsistencyCheck = false;
              clan.core.settings.directory = lib.mkForce ./.;

              services.userborn.enable = true;
              boot.initrd.systemd.enable = true;
              system.etc.overlay = {
                enable = true;
                mutable = true;
              };

              clan.core.vars.generators.userborn-generator = {
                files.password-hash = {
                  secret = true;
                  neededFor = "users";
                  mode = "0440";
                };
                script = ''
                  echo -n placeholder > "$out"/password-hash
                '';
              };
              clan.core.vars.generators.perm-generator = {
                files.perm-secret = {
                  secret = true;
                  neededFor = "services";
                  owner = "nobody";
                  group = "nogroup";
                  mode = "0440";
                };
                script = ''
                  echo -n placeholder > "$out"/perm-secret
                '';
              };

              users.users.alice = {
                isNormalUser = true;
                hashedPasswordFile = config.clan.core.vars.generators.userborn-generator.files.password-hash.path;
              };

              # Record whether /etc/passwd existed when the users phase ran.
              systemd.services.age-decrypt-user-secrets.serviceConfig.ExecStartPre = [
                (pkgs.writeShellScript "probe-etc-passwd" ''
                  if [ -e /etc/passwd ]; then
                    echo etc-passwd-present
                  else
                    echo etc-passwd-absent
                  fi
                '')
              ];
            };
        in
        {
          name = "nixos-test-age-backend-userborn";

          clan = {
            directory = ./.;
            test.useContainers = false;

            machines.machine = {
              imports = [ (common false) ];

              system.switch.enable = true;
              # Adds a user whose password is a new users-phase secret, so a
              # switch reruns userborn and changes age-decrypt-user-secrets.
              specialisation.newuser.configuration =
                { config, ... }:
                {
                  clan.core.vars.generators.userborn-generator-bob = {
                    files.password-hash = {
                      secret = true;
                      neededFor = "users";
                    };
                    script = ''
                      echo -n placeholder > "$out"/password-hash
                    '';
                  };
                  users.users.bob = {
                    isNormalUser = true;
                    hashedPasswordFile =
                      config.clan.core.vars.generators.userborn-generator-bob.files.password-hash.path;
                  };
                };
              # Only alice's encrypted password differs; rotated-store also
              # holds an unchanged copy of perm-secret.
              specialisation.rotated.configuration =
                { lib, ... }:
                {
                  clan.core.settings.directory = lib.mkOverride 40 ./rotated-store;
                };
            };

            machines.external = {
              imports = [ (common true) ];

              # Simulate populate_dir uploading the encrypted files next to the key.
              system.activationScripts.mockAgeExternalUpload = {
                text = ''
                  install -D -m 400 \
                    ${./secrets/clan-vars/per-machine/machine/userborn-generator/password-hash/password-hash.age} \
                    /etc/secret-vars/vars/per-machine/external/userborn-generator/password-hash/password-hash.age
                  install -D -m 400 \
                    ${./secrets/clan-vars/per-machine/machine/perm-generator/perm-secret/perm-secret.age} \
                    /etc/secret-vars/vars/per-machine/external/perm-generator/perm-secret/perm-secret.age
                '';
                deps = [ "testAgeKeySetup" ];
              };
            };
          };

          # tmpfs root: a fresh /etc overlay upper dir on every boot.
          defaults.virtualisation.diskImage = null;

          testScript = ''
            def check(m, name):
                m.wait_for_unit("multi-user.target")

                # Precondition: users did not exist yet when the users phase ran.
                m.succeed("journalctl -b -u age-decrypt-user-secrets.service --no-pager | grep -q etc-passwd-absent")

                active = m.succeed("systemctl show -P ActiveState age-decrypt-user-secrets.service").strip()
                assert active == "active", f"{name}: age-decrypt-user-secrets ActiveState={active}"
                result = m.succeed("systemctl show -P Result age-decrypt-user-secrets.service").strip()
                assert result == "success", f"{name}: age-decrypt-user-secrets Result={result}"

                failed = m.succeed("systemctl list-units --failed --no-legend --plain").strip()
                assert failed == "", f"{name}: failed units:\n{failed}"

                user_secret = f"/run/user-secrets/per-machine/{name}/userborn-generator/password-hash"
                st = m.succeed(f"stat -c '%U:%G %a' {user_secret}").strip()
                assert st == "root:root 440", f"{name}: users-phase secret stat: {st}"

                shadow = m.succeed("getent shadow alice").strip().split(":")[1]
                assert shadow == "${passwordHash}", f"{name}: alice hash: {shadow}"

                svc_secret = f"/run/secrets/per-machine/{name}/perm-generator/perm-secret"
                st = m.succeed(f"stat -c '%U:%G %a' {svc_secret}").strip()
                assert st == "nobody:nogroup 440", f"{name}: services-phase secret stat: {st}"

            start_all()
            for m, name in [(machine, "machine"), (external, "external")]:
                with subtest(f"{name}: first boot"):
                    check(m, name)
                with subtest(f"{name}: reboot with fresh root"):
                    m.shutdown()
                    m.start()
                    check(m, name)

            with subtest("machine: switch applies a rotated users-phase secret"):
                base = machine.succeed("readlink -f /run/current-system").strip()
                for toplevel, expected in [(f"{base}/specialisation/rotated", "${rotatedHash}"), (base, "${passwordHash}")]:
                    machine.succeed(f"{toplevel}/bin/switch-to-configuration test")
                    secret = machine.succeed("cat /run/user-secrets/per-machine/machine/userborn-generator/password-hash").strip()
                    assert secret == expected, f"{toplevel}: alice secret: {secret}"
                    shadow = machine.succeed("getent shadow alice").strip().split(":")[1]
                    assert shadow == expected, f"{toplevel}: alice hash: {shadow}"

            with subtest("machine: switch adds a user with a new users-phase secret"):
                machine.succeed("/run/current-system/specialisation/newuser/bin/switch-to-configuration test")
                shadow = machine.succeed("getent shadow bob").strip().split(":")[1]
                assert shadow == "${passwordHash}", f"bob hash after switch: {shadow}"
          '';
        };

      # Services-phase secrets with the key on a filesystem mounted late in
      # stage 2, read by a service ordered only after sysinit.target.
      clan.nixosTests.nixos-test-age-backend-key-mount = {
        name = "nixos-test-age-backend-key-mount";

        clan = {
          directory = ./.;
          test.useContainers = false;

          machines.machine =
            { config, lib, ... }:
            {
              clan.core.vars.settings.secretStore = "age";
              clan.core.vars.enableConsistencyCheck = false;
              clan.core.settings.directory = lib.mkForce ./.;
              clan.core.vars.age.secretLocation = "/persist/age";

              services.userborn.enable = true;
              # Test VMs aren't switchable by default.
              system.switch.enable = true;
              # Changes age-decrypt-secrets, like a secret update would.
              specialisation.changed.configuration = {
                systemd.services.age-decrypt-secrets.environment.TEST_GENERATION = "2";
              };

              clan.core.vars.generators.perm-generator = {
                files.perm-secret = {
                  secret = true;
                  neededFor = "services";
                  owner = "nobody";
                  group = "nogroup";
                  mode = "0440";
                };
                script = ''
                  echo -n placeholder > "$out"/perm-secret
                '';
              };

              # Default dependencies only: After=sysinit.target.
              systemd.services.secret-consumer = {
                wantedBy = [ "multi-user.target" ];
                serviceConfig = {
                  Type = "oneshot";
                  RemainAfterExit = true;
                  User = "nobody";
                  ExecStart = "/run/current-system/sw/bin/cat ${config.clan.core.vars.generators.perm-generator.files.perm-secret.path}";
                };
              };

              environment.etc."test-age-key".source = ./age-fixtures/key.txt;

              # Delay the key's mount and the decryption so that missing
              # ordering fails reliably.
              systemd.services.slow-persist = {
                unitConfig.DefaultDependencies = false;
                serviceConfig = {
                  Type = "oneshot";
                  ExecStart = "/run/current-system/sw/bin/sleep 5";
                };
              };
              systemd.services.age-decrypt-secrets.serviceConfig.ExecStartPre = [
                "/run/current-system/sw/bin/sleep 3"
              ];
            };
        };

        defaults = {
          virtualisation.emptyDiskImages = [ 64 ];
          virtualisation.fileSystems."/persist" = {
            device = "/dev/vdb";
            fsType = "ext4";
            autoFormat = true;
            options = [
              "x-systemd.requires=slow-persist.service"
              "x-systemd.after=slow-persist.service"
            ];
          };
        };

        testScript = ''
          machine.start()
          machine.wait_for_unit("persist.mount")
          machine.succeed("install -D -m 600 /etc/test-age-key /persist/age/key.txt")
          machine.shutdown()

          def check():
              machine.wait_for_unit("multi-user.target")

              for unit in ["age-decrypt-secrets", "secret-consumer"]:
                  result = machine.succeed(f"systemctl show -P Result {unit}.service").strip()
                  active = machine.succeed(f"systemctl show -P ActiveState {unit}.service").strip()
                  assert (active, result) == ("active", "success"), f"{unit}: {active}/{result}"

              failed = machine.succeed("systemctl list-units --failed --no-legend --plain").strip()
              assert failed == "", f"failed units:\n{failed}"

              st = machine.succeed("stat -c '%U:%G %a' /run/secrets/per-machine/machine/perm-generator/perm-secret").strip()
              assert st == "nobody:nogroup 440", f"services-phase secret stat: {st}"

          with subtest("boot with the key on a late mount"):
              machine.start()
              check()

          with subtest("switch restarts the changed decryption unit"):
              before = machine.succeed("systemctl show -P InvocationID age-decrypt-secrets.service").strip()
              machine.succeed("/run/current-system/specialisation/changed/bin/switch-to-configuration test")
              after = machine.succeed("systemctl show -P InvocationID age-decrypt-secrets.service").strip()
              assert before != after, "age-decrypt-secrets was not restarted on switch"
              check()
        '';
      };
    };
}
