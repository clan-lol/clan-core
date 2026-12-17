import type {
  NavItemConfig,
  NavItemInput,
  NavItemsConfig,
  NavItemsInput,
  NavPathItemInput,
  NavPointer,
  NavSibling,
} from "#lib/models/docs.ts";
import type { ServerDocs } from "./docs.server.ts";
import { readFile } from "node:fs/promises";
import { visit } from "#lib/util.ts";

export class ServerNav {
  public static async init(docs: ServerDocs): Promise<ServerNav> {
    const nav = new ServerNav(docs);
    nav.#items = await nav.#toNavItems(docs.navConfig);
    return nav;
  }

  #docs: ServerDocs;
  #items!: NavItemsInput;
  public get items(): NavItemsInput {
    return this.#items;
  }
  private constructor(docs: ServerDocs) {
    this.#docs = docs;
  }

  public getPointer(path: string): NavPointer {
    const pointer: number[] = [];
    visit(this.#items, (navItem, i, parents) => {
      if ("children" in navItem || !("path" in navItem)) {
        return;
      }
      if (navItem.path === this.#docs.toDocsPath(path)) {
        pointer.push(...parents.map((parent) => parent.index), i);
      }
    });
    return pointer;
  }

  public getSiblings(
    path: string,
  ): readonly [NavSibling | undefined, NavSibling | undefined] {
    let index = -1;
    const pathItems: NavPathItemInput[] = [];
    let prev: NavSibling | undefined;
    let next: NavSibling | undefined;
    visit(this.#items, (navItem) => {
      if ("children" in navItem || !("path" in navItem)) {
        return;
      }
      if (index !== -1) {
        next = {
          label: navItem.label,
          path: navItem.path,
        };
        return "break";
      }
      pathItems.push(navItem);
      if (navItem.path !== this.#docs.toDocsPath(path)) {
        return;
      }
      index = pathItems.length - 1;
      const navPath = pathItems[index - 1];
      if (navPath) {
        prev = {
          label: navPath.label,
          path: navPath.path,
        };
      }
      return;
    });
    return [prev, next];
  }

  async #toNavItems(navItems: NavItemsConfig): Promise<NavItemsInput> {
    return await Promise.all(
      navItems.map(async (navItem) => await this.#toNavItem(navItem)),
    );
  }

  async #toNavItem(navItem: NavItemConfig): Promise<NavItemInput> {
    if (typeof navItem === "string") {
      return {
        label: this.#docs.pathTitleMap[navItem] || "<Missing Page>",
        path: this.#docs.toDocsPath(navItem),
      };
    }

    if ("children" in navItem) {
      const children = await this.#toNavItems(navItem.children);
      return {
        label: navItem.label,
        open: Boolean(navItem.open),
        children,
      };
    }

    if ("path" in navItem) {
      return {
        label: navItem.label,
        path: this.#docs.toDocsPath(navItem.path),
      };
    }

    if ("pathPrefix" in navItem) {
      return {
        label: navItem.label,
        open: false,
        children: this.#import(navItem.pathPrefix),
      };
    }

    return {
      label: navItem.label,
      url: navItem.url,
    };
  }

  #import(pathPrefix: string): NavItemsInput {
    const paths = Object.values(this.#docs.filenamePathMap).filter(
      (path) =>
        path !== undefined &&
        (path === pathPrefix || path.startsWith(`${pathPrefix}/`)),
    ) as string[];
    return paths
      .toSorted((a, b) => a.localeCompare(b))
      .map((path) => ({
        label: this.#docs.pathTitleMap[path] || "<Missing Page>",
        path: this.#docs.toDocsPath(path),
      }));
  }
}

export function findFirstNavPathItem(
  navItems: NavItemsInput,
): NavPathItemInput | undefined {
  for (const navItem of navItems) {
    if ("children" in navItem) {
      const item = findFirstNavPathItem(navItem.children);
      if (item) {
        return item;
      }
      continue;
    }
    if ("path" in navItem) {
      return navItem;
    }
  }
  return;
}

const navItemKinds = ["children", "path", "url", "pathPrefix"] as const;

/**
 * Read and validate the docs navigation tree. The file belongs to the docs
 * content, so its shape is checked here instead of by the type checker.
 */
export async function readNavConfig(filename: string): Promise<NavItemsConfig> {
  const content = await readFile(filename, { encoding: "utf8" });
  let value: unknown;
  try {
    value = JSON.parse(content);
  } catch (err) {
    throw new Error(`${filename}: invalid JSON`, { cause: err });
  }
  return parseNavItems(value, filename, "");
}

function parseNavItems(
  value: unknown,
  filename: string,
  at: string,
): NavItemsConfig {
  if (!Array.isArray(value)) {
    throw navError(filename, at, "expected an array");
  }
  return value.map((item, i) => parseNavItem(item, filename, `${at}/${i}`));
}

function parseNavItem(
  value: unknown,
  filename: string,
  at: string,
): NavItemConfig {
  if (typeof value === "string") {
    return value;
  }
  if (typeof value !== "object" || value === null || Array.isArray(value)) {
    throw navError(filename, at, "expected a page path or an object");
  }
  const item = value as Record<string, unknown>;
  const kinds = navItemKinds.filter((kind) => kind in item);
  const [kind] = kinds;
  if (kind === undefined || kinds.length > 1) {
    throw navError(
      filename,
      at,
      `expected exactly one of ${navItemKinds.join(", ")}`,
    );
  }
  const allowedKeys = new Set<string>(["label", kind]);
  if (kind === "children") {
    allowedKeys.add("open");
  }
  const unknownKey = Object.keys(item).find((key) => !allowedKeys.has(key));
  if (unknownKey !== undefined) {
    throw navError(filename, at, `unknown key "${unknownKey}"`);
  }
  const { label } = item;
  if (typeof label !== "string") {
    throw navError(filename, at, `"label" must be a string`);
  }

  if (kind === "children") {
    const { open } = item;
    if (open !== undefined && typeof open !== "boolean") {
      throw navError(filename, at, `"open" must be a boolean`);
    }
    return {
      label,
      ...(open === undefined ? {} : { open }),
      children: parseNavItems(item["children"], filename, `${at}/children`),
    };
  }

  const target = item[kind];
  if (typeof target !== "string") {
    throw navError(filename, at, `"${kind}" must be a string`);
  }
  switch (kind) {
    case "path": {
      return { label, path: target };
    }
    case "url": {
      return { label, url: target };
    }
    case "pathPrefix": {
      return { label, pathPrefix: target };
    }
  }
}

function navError(filename: string, at: string, message: string): Error {
  return new Error(`${filename}: ${at || "/"}: ${message}`);
}
