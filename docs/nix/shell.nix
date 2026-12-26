{
  lib,
  mkShellNoCC,
  clan-site,
  clan-site-cli,
  docs-dev-manifest,
}:
mkShellNoCC {
  inputsFrom = [
    clan-site
  ];
  packages = [
    clan-site-cli
  ];
  env = clan-site.devShellEnv;
  shellHook = ''
    CLAN_SITE_MANIFEST=$(${lib.getExe docs-dev-manifest})
    export CLAN_SITE_MANIFEST
    cd ../pkgs/clan-site
    export CLAN_SITE_DIR="$PWD"
    ${clan-site.devShellHook}
    echo "Run 'clan-site' to start the live docs server"
  '';
}
