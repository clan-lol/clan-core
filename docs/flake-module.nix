{ inputs, ... }:
{
  perSystem =
    {
      self',
      lib,
      pkgs,
      config,
      system,
      ...
    }:
    {
      packages = {
        generated-docs = pkgs.callPackage ./nix/generated-docs.nix {
          inherit (self'.packages) module-docs clan-cli-docs;
        };
      }
      // pkgs.callPackages ./nix/manifest.nix {
        inherit (config.packages) generated-docs;
      };
      legacyPackages.docs-check = inputs.clan-site-framework.lib.mkDocsCheck {
        inherit system;
        manifest = config.packages.docs-manifest;
      };
      checks = lib.optionalAttrs (!pkgs.stdenv.hostPlatform.isDarwin) {
        inherit (config.legacyPackages) docs-check;
      };
      devShells.docs = inputs.clan-site-framework.lib.mkDocsShell {
        inherit system;
        devManifest = config.packages.docs-dev-manifest;
      };
    };
}
