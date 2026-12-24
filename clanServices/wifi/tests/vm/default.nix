{
  name = "wifi";

  clan = {
    directory = ./.;
    test.useContainers = false;
    inventory = {

      machines.test = { };
      machines.second = { };

      instances = {
        wg-test-all = {
          module.name = "@clan/wifi";
          module.input = "self";
          roles.default.tags.all = { };
          roles.default.settings.networks.all = { };
        };

        wg-test-one = {
          module.name = "@clan/wifi";
          module.input = "self";

          roles.default.machines = {
            test.settings.networks.one = { };
          };
        };

        wg-test-open = {
          module.name = "@clan/wifi";
          module.input = "self";

          roles.default.machines = {
            test.settings.networks.open.keyMgmt = "none";
          };
        };
      };
    };
  };

  testScript = ''
    start_all()
    test.wait_for_unit("NetworkManager.service")
    # reached once NetworkManager-ensure-profiles.service has finished
    test.wait_for_unit("multi-user.target")
    psk = test.succeed("cat /run/NetworkManager/system-connections/one.nmconnection")
    assert "mock-prompt-value-password" in psk, f"Expected mock password in connection file:\n{psk}"

    # key-mgmt=none: no password entry in secrets file, no wifi-security section in connection file
    secrets = test.succeed("cat /run/secrets/NetworkManager/wifi-secrets-wg-test-open")
    assert "pw_open=" not in secrets, f"Expected no pw_open= in secrets file:\n{secrets}"
    open_conn = test.succeed("cat /run/NetworkManager/system-connections/open.nmconnection")
    assert "wifi-security" not in open_conn, f"Expected no wifi-security section in open connection file:\n{open_conn}"

    # only root can read the secrets file
    secrets_dir = "/run/secrets/NetworkManager"
    secrets_file = f"{secrets_dir}/wifi-secrets-wg-test-one"

    def check_secrets_file_permissions():
        assert "mock-prompt-value-password" in test.succeed(f"cat {secrets_file}")
        error = test.fail(f"runuser -u nobody -- cat {secrets_file} 2>&1")
        assert "Permission denied" in error, f"Expected permission denied for nobody:\n{error}"

    check_secrets_file_permissions()

    # a readable file left by an older version is replaced without a reboot
    test.succeed(f"chmod 755 {secrets_dir} && chmod 644 {secrets_file}")
    test.succeed(f"runuser -u nobody -- cat {secrets_file}")
    test.succeed("systemctl restart NetworkManager-ensure-profiles.service")
    check_secrets_file_permissions()
  '';
}
