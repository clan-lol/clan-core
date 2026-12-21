{ ... }:
{
  _class = "clan.service";
  manifest.name = "test-peer";
  manifest.description = "Dummy mesh service for dm-dns testing";
  manifest.readme = "Dummy readme to silence eval warnings.";
  manifest.exports.out = [ "peer" ];

  roles.default = {
    description = "Dummy description to silence eval warnings.";

    interface =
      { lib, ... }:
      {
        options.addresses = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
        };
      };

    perInstance =
      {
        mkExports,
        settings,
        ...
      }:
      {
        exports = mkExports {
          peer.hosts = map (addr: { plain = addr; }) settings.addresses;
        };

        nixosModule = { ... }: { };
      };
  };
}
