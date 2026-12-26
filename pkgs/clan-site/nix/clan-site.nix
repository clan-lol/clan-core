{
  lib,
  nodejs_24,
  fetchPnpmDeps,
  pnpmConfigHook,
  pnpm_12,
  stdenv,
  jq,
  git,
  playwright,
  makeFontsConf,
  mona-sans,
  clan-site-assets,
  clan-site-cli,
  docs-manifest,
}:
let
  RED = "\\033[1;31m";
  NC = "\\033[0m";
in
stdenv.mkDerivation (
  finalAttrs:
  let
    fodArgs = {
      inherit (finalAttrs) src version;
      pnpm = pnpm_12;
      sourceRoot = "${finalAttrs.src.name}/${finalAttrs.pnpmRoot}";
      fetcherVersion = 4;
    };
    fodAttrs = fodArgs // {
      pname = builtins.hashString "md5" (builtins.toJSON fodArgs);
    };
  in
  {
    pname = "clan-site";
    version = "0.0.1";

    pnpmRoot = "pkgs/clan-site";
    src = lib.fileset.toSource {
      root = ../../../.;
      fileset = ../../../${finalAttrs.pnpmRoot};
    };

    nativeBuildInputs = [
      nodejs_24
      pnpmConfigHook
      clan-site-cli
      clan-site-cli.pnpm
      jq
      git
    ];

    pnpmDeps = fetchPnpmDeps (
      fodAttrs
      // {
        hash = "sha256-N1mcurfmPGULwSG5zP8KQy2ytseWxwEUuxLein/JRZM=";
      }
    );

    env = {
      CLAN_SITE_MANIFEST = docs-manifest;
      PLAYWRIGHT_BROWSERS_PATH = playwright.browsers.override {
        withFfmpeg = false;
        withFirefox = false;
        withWebkit = false;
        withChromium = false;
        withChromiumHeadlessShell = true;
      };
      PLAYWRIGHT_SKIP_VALIDATE_HOST_REQUIREMENTS = 1;
      # This is needed because mermaid needs a font to correctly render text
      FONTCONFIG_FILE = makeFontsConf {
        fontDirectories = [ mona-sans ];
      };
    };

    buildPhase = ''
      runHook preBuild
      cd ${finalAttrs.pnpmRoot}
      ${finalAttrs.passthru.devShellHook}
      clan-site build
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      mv build $out
      runHook postInstall
    '';
    passthru = {
      devShellEnv = lib.removeAttrs finalAttrs.env [
        "FONTCONFIG_FILE"
        "CLAN_SITE_MANIFEST"
      ];
      devShellHook = ''
        mkdir -p src/lib/assets
        cp -R ${clan-site-assets}/* src/lib/assets
        chmod -R +w src/lib/assets

        playwright_ver=$(jq --raw-output .dependencies.playwright ${../packages/svelte-md/package.json})
        if [[ $playwright_ver != '${playwright.version}' ]]; then
          echo >&2 -en '${RED}'
          echo >&2 "Error: The npm package "playwright" is of a different version ($playwright_ver) than the one used in nixpkgs (${playwright.version})"
          echo >&2 "Run this command to update the former"
          echo >&2
          echo >&2 "  pnpm add -E --filter @clan.lol/svelte-md playwright@${playwright.version}"
          echo >&2
          echo >&2 -en '${NC}'
          exit 1
        fi
      '';
      tests = {
        "${finalAttrs.pname}-lint" = stdenv.mkDerivation {
          name = "${finalAttrs.pname}-lint";
          inherit (finalAttrs)
            pnpmRoot
            src
            nativeBuildInputs
            pnpmDeps
            env
            ;
          buildPhase = ''
            runHook preBuild
            cd ${finalAttrs.pnpmRoot}
            ${finalAttrs.passthru.devShellHook}
            clan-site lint
            runHook postBuild
          '';
          installPhase = ''
            runHook preInstall
            : >$out
            runHook postInstall
          '';
        };
      };
      # Checks the docs sources named in a site manifest, without building the
      # site
      checkDocs =
        manifest:
        stdenv.mkDerivation {
          name = "docs-check";
          inherit (finalAttrs)
            pnpmRoot
            src
            pnpmDeps
            ;
          nativeBuildInputs = [
            nodejs_24
            pnpmConfigHook
            clan-site-cli
            clan-site-cli.pnpm
          ];
          env.CLAN_SITE_MANIFEST = manifest;
          buildPhase = ''
            runHook preBuild
            cd ${finalAttrs.pnpmRoot}
            clan-site check
            runHook postBuild
          '';
          installPhase = ''
            runHook preInstall
            : >$out
            runHook postInstall
          '';
        };
    };
  }
)
