{
  lib,
  writeText,
  writeShellApplication,
  git,
  jq,
  generated-docs,
}:
let
  version = lib.trim (builtins.readFile ../../VERSION);
in
{
  docs-manifest = writeText "docs-manifest.json" (
    builtins.toJSON {
      inherit version;
      docs = {
        pages = [
          "${../src}"
          "${generated-docs}"
        ];
        embeds = "${../embeds}";
        nav = "${../nav.json}";
      };
    }
  );

  # Writes a manifest for the working tree and prints its path. The dev server
  # must read the hand-written pages from the working tree, so that it reloads
  # them on edit.
  docs-dev-manifest = writeShellApplication {
    name = "docs-dev-manifest";
    runtimeInputs = [
      git
      jq
    ];
    text = ''
      docs="$(git rev-parse --show-toplevel)/docs"
      out="$docs/.site-manifest.json"
      jq --null-input \
        --arg version ${lib.escapeShellArg version} \
        --arg docs "$docs" \
        --arg generated ${generated-docs} \
        '{
          version: $version,
          docs: {
            pages: ["\($docs)/src", $generated],
            embeds: "\($docs)/embeds",
            nav: "\($docs)/nav.json"
          }
        }' >"$out"
      echo "$out"
    '';
  };
}
