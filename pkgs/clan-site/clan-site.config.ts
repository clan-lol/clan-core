import {
  getCustomMedia,
  getGeneratedDocsDir,
  getVersion,
} from "#lib/util.server.ts";
import pathutil from "node:path";

export const version = await getVersion();
export const customMedia = await getCustomMedia();
export const searchResultLimit = 20;
export const codeMinLineNumberLines = 4;
export const codeLightTheme = "catppuccin-latte";
export const codeDarkTheme = "catppuccin-macchiato";
export const maxTocDepth = 3;
export const copyButtonMessageDelay = 3000;
export const docsSrcDirs = [
  pathutil.resolve(import.meta.dirname, "../../docs/src"),
  getGeneratedDocsDir(),
] as const;
export const docsCodeEmbedsDir = pathutil.resolve(
  import.meta.dirname,
  "../../docs/embeds",
);
export const docsNavFile = pathutil.resolve(
  import.meta.dirname,
  "../../docs/nav.json",
);
export const docsBase = "/docs" as const;
