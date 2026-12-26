{
  lib,
  mkShellNoCC,
  clan-site,
  clan-site-cli,
  # A program that writes the site manifest for the working tree and prints
  # its path
  devManifest,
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
    CLAN_SITE_MANIFEST=$(${lib.getExe devManifest})
    export CLAN_SITE_MANIFEST
    ${clan-site.devShellHook}
    pnpm install --frozen-lockfile
  '';
}
