# age.nix asserts that users-phase secrets are root:root.
{ lib, pkgs }:
let
  mockModule = {
    options = {
      assertions = lib.mkOption {
        type = lib.types.listOf lib.types.raw;
        default = [ ];
      };
      clan.core.vars = {
        settings = {
          secretStore = lib.mkOption {
            type = lib.types.str;
            default = "age";
          };
          fileModule = lib.mkOption {
            type = lib.types.raw;
            default = _: { };
          };
          age.externalStore = lib.mkOption {
            type = lib.types.bool;
            default = false;
          };
        };
        generators = lib.mkOption {
          type = lib.types.attrsOf lib.types.raw;
          default = { };
        };
      };
      system.activationScripts = lib.mkOption {
        type = lib.types.raw;
        default = { };
      };
      systemd.services = lib.mkOption {
        type = lib.types.raw;
        default = { };
      };
      systemd.sysusers.enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
      };
      services.userborn.enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
      };
    };
  };

  mkFile =
    attrs:
    {
      secret = true;
      deploy = true;
      owner = "root";
      group = "root";
      mode = "0400";
      rel_dir = "per-machine/machine/gen";
    }
    // attrs;

  failedAssertions =
    files:
    let
      eval = lib.evalModules {
        specialArgs = {
          _class = "nixos";
          inherit pkgs;
        };
        modules = [
          mockModule
          ../secret/age.nix
          { clan.core.vars.generators.gen.files = files; }
        ];
      };
    in
    map (a: a.message) (lib.filter (a: !a.assertion) eval.config.assertions);
in
{
  test_users_phase_root_owned_ok = {
    expr = failedAssertions { pw = mkFile { neededFor = "users"; }; };
    expected = [ ];
  };

  test_users_phase_non_root_owner_asserts = {
    expr = failedAssertions {
      pw = mkFile {
        neededFor = "users";
        owner = "alice";
      };
    };
    expected = [
      ''clan.core.vars.generators.gen.files.pw: neededFor = "users" secrets are decrypted before users exist, so they must be root:root, not alice:root.''
    ];
  };

  test_users_phase_non_root_group_asserts = {
    expr = failedAssertions {
      pw = mkFile {
        neededFor = "users";
        group = "users";
      };
    };
    expected = [
      ''clan.core.vars.generators.gen.files.pw: neededFor = "users" secrets are decrypted before users exist, so they must be root:root, not root:users.''
    ];
  };

  test_users_phase_numeric_root_ok = {
    expr = failedAssertions {
      pw = mkFile {
        neededFor = "users";
        owner = "0";
        group = "0";
      };
    };
    expected = [ ];
  };

  test_services_phase_non_root_ok = {
    expr = failedAssertions {
      key = mkFile {
        neededFor = "services";
        owner = "nobody";
        group = "nogroup";
      };
    };
    expected = [ ];
  };

  test_public_users_phase_ignored = {
    expr = failedAssertions {
      pub = mkFile {
        neededFor = "users";
        secret = false;
        owner = "alice";
      };
    };
    expected = [ ];
  };
}
