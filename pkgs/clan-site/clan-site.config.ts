import { getCustomMedia, readManifest } from "#lib/util.server.ts";

const manifest = await readManifest();

export const { version } = manifest;
export const customMedia = await getCustomMedia();
export const searchResultLimit = 20;
export const codeMinLineNumberLines = 4;
export const codeLightTheme = "catppuccin-latte";
export const codeDarkTheme = "catppuccin-macchiato";
export const maxTocDepth = 3;
export const copyButtonMessageDelay = 3000;
export const docsSrcDirs = manifest.docs.pages;
export const docsCodeEmbedsDir = manifest.docs.embeds;
export const docsNavFile = manifest.docs.nav;
export const docsBase = "/docs" as const;
