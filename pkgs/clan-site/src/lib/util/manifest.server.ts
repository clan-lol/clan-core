import pathutil from "node:path";
import { readFile } from "node:fs/promises";

export const manifestEnvVar = "CLAN_SITE_MANIFEST";

export interface SiteManifest {
  readonly version: string;
  readonly docs: DocsSource;
}

export interface DocsSource {
  readonly pages: readonly string[];
  readonly embeds: string;
  readonly nav: string;
}

export function getManifestFile(): string {
  const filename = process.env[manifestEnvVar];
  if (!filename) {
    throw new Error(`Environment variable ${manifestEnvVar} is not set`);
  }
  return pathutil.resolve(filename);
}

/**
 * Read and validate the site manifest. Relative paths in it are resolved
 * against the directory of the manifest.
 */
export async function readManifest(): Promise<SiteManifest> {
  const filename = getManifestFile();
  const content = await readFile(filename, { encoding: "utf8" });
  let value: unknown;
  try {
    value = JSON.parse(content);
  } catch (err) {
    throw new Error(`${filename}: invalid JSON`, { cause: err });
  }
  const dir = pathutil.dirname(filename);
  const manifest = parseObject(value, filename, "", ["version", "docs"]);
  const docs = parseObject(manifest["docs"], filename, "/docs", [
    "pages",
    "embeds",
    "nav",
  ]);
  const { pages } = docs;
  if (!Array.isArray(pages) || pages.length === 0) {
    throw manifestError(filename, "/docs/pages", "expected a non-empty array");
  }
  return {
    version: parseString(manifest["version"], filename, "/version"),
    docs: {
      pages: pages.map((page, i) =>
        pathutil.resolve(dir, parseString(page, filename, `/docs/pages/${i}`)),
      ),
      embeds: pathutil.resolve(
        dir,
        parseString(docs["embeds"], filename, "/docs/embeds"),
      ),
      nav: pathutil.resolve(
        dir,
        parseString(docs["nav"], filename, "/docs/nav"),
      ),
    },
  };
}

function parseObject(
  value: unknown,
  filename: string,
  at: string,
  keys: readonly string[],
): Record<string, unknown> {
  if (typeof value !== "object" || value === null || Array.isArray(value)) {
    throw manifestError(filename, at, "expected an object");
  }
  const object = value as Record<string, unknown>;
  const unknownKey = Object.keys(object).find((key) => !keys.includes(key));
  if (unknownKey !== undefined) {
    throw manifestError(filename, at, `unknown key "${unknownKey}"`);
  }
  return object;
}

function parseString(value: unknown, filename: string, at: string): string {
  if (typeof value !== "string" || value === "") {
    throw manifestError(filename, at, "expected a non-empty string");
  }
  return value;
}

function manifestError(filename: string, at: string, message: string): Error {
  return new Error(`${filename}: ${at || "/"}: ${message}`);
}
