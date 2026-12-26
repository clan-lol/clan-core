import type { NavItemsConfig, NavItemsInput } from "./nav.ts";
import type * as sveltemd from "@clan.lol/svelte-md";
import { devPagePath, ServerDocs } from "./docs.server.ts";
import { visit } from "#lib/util.ts";

// Links are resolved against this origin, to tell links to other sites apart
const siteOrigin = "https://site.invalid";

interface Page {
  readonly filename: string;
  readonly analysis: sveltemd.Analysis;
}

export interface DocsCheck {
  readonly pageCount: number;
  readonly problems: readonly string[];
}

/**
 * Check the docs sources without rendering them: each menu entry has a page,
 * each page is in the menu, and each link to a docs page goes to an existing
 * page and heading anchor
 */
export async function checkDocs(): Promise<DocsCheck> {
  const docs = await ServerDocs.load();
  const analyses = await docs.analyzeAllFiles();
  // The pages by URL path
  const pages = new Map<string, Page>();
  for (const [filename, path] of Object.entries(docs.filenamePathMap)) {
    const analysis = path === undefined ? undefined : analyses[path];
    if (path === undefined || path === devPagePath || !analysis) {
      continue;
    }
    pages.set(docs.toDocsPath(path), { filename, analysis });
  }
  const navFile = docs.config.docsNavFile;
  return {
    pageCount: pages.size,
    problems: [
      ...checkNavTargets(docs.navConfig, docs.nav.items, pages, navFile, ""),
      ...checkNavCoverage(docs.nav.items, pages, navFile),
      ...[...pages].flatMap(([urlPath, page]) =>
        checkLinks(urlPath, page, pages, docs.config.docsBase),
      ),
    ],
  };
}

function checkNavTargets(
  configItems: NavItemsConfig,
  items: NavItemsInput,
  pages: ReadonlyMap<string, Page>,
  navFile: string,
  at: string,
): string[] {
  return configItems.flatMap((configItem, i) => {
    const item = items[i];
    const itemAt = `${at}/${i}`;
    if (typeof configItem === "string") {
      return item && "path" in item && !pages.has(item.path)
        ? [`${navFile}: ${itemAt}: no page has the path "${configItem}"`]
        : [];
    }
    if ("path" in configItem) {
      return item && "path" in item && !pages.has(item.path)
        ? [`${navFile}: ${itemAt}: no page has the path "${configItem.path}"`]
        : [];
    }
    if ("pathPrefix" in configItem) {
      return item && "children" in item && item.children.length === 0
        ? [
            `${navFile}: ${itemAt}: no page has the path prefix "${configItem.pathPrefix}"`,
          ]
        : [];
    }
    if ("children" in configItem && item && "children" in item) {
      return checkNavTargets(
        configItem.children,
        item.children,
        pages,
        navFile,
        `${itemAt}/children`,
      );
    }
    return [];
  });
}

function checkNavCoverage(
  items: NavItemsInput,
  pages: ReadonlyMap<string, Page>,
  navFile: string,
): string[] {
  const navPaths = new Set<string>();
  visit(items, (item) => {
    if ("path" in item) {
      navPaths.add(item.path);
    }
  });
  return [...pages]
    .filter(([urlPath]) => !navPaths.has(urlPath))
    .map(([, { filename }]) => `${filename}: the page is not in ${navFile}`);
}

function checkLinks(
  urlPath: string,
  page: Page,
  pages: ReadonlyMap<string, Page>,
  docsBase: string,
): string[] {
  const base = new URL(urlPath, siteOrigin);
  return page.analysis.links.flatMap((link) => {
    const at =
      link.line === undefined ? page.filename : `${page.filename}:${link.line}`;
    let url: URL;
    let targetPath: string;
    let id: string;
    try {
      url = new URL(link.url, base);
      targetPath = decodeURI(url.pathname).replace(/(?<=.)\/$/, "");
      id = decodeURIComponent(url.hash.slice(1));
    } catch {
      return [`${at}: invalid link "${link.url}"`];
    }
    if (url.origin !== siteOrigin || !url.pathname.startsWith(`${docsBase}/`)) {
      return [];
    }
    const target = pages.get(targetPath);
    if (!target) {
      return [`${at}: link to a missing page "${link.url}"`];
    }
    if (id && !target.analysis.ids.has(id)) {
      return [`${at}: link to a missing anchor "${link.url}"`];
    }
    return [];
  });
}
