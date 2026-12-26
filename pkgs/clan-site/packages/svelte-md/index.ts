import type { Root } from "hast";
import type { TocItems } from "./rehype-toc.ts";
import { matter } from "vfile-matter";
import rehypeAutolinkHeadings from "rehype-autolink-headings";
import rehypeEscape from "./rehype-escape.ts";
import rehypeMermaid from "rehype-mermaid";
import rehypeShiki from "@shikijs/rehype";
import rehypeSlug from "rehype-slug";
import rehypeStringify from "rehype-stringify";
import rehypeToc from "./rehype-toc.ts";
import remarkAdmonition from "./remark-admonition.ts";
import remarkCodeEmbed from "./remark-code-embed.ts";
import remarkDirective from "remark-directive";
import remarkDisableTextDirective from "./remark-disable-text-directive.ts";
import remarkDocsLinks from "./remark-docs-links.ts";
import remarkGfm from "remark-gfm";
import remarkParse from "remark-parse";
import remarkRehype from "remark-rehype";
import remarkTabs from "./remark-tabs.ts";
import remarkTemplateVariables from "./remark-template-variables.ts";
import transformerCustom from "./shiki-transformer-custom.ts";
import {
  transformerMetaHighlight,
  transformerNotationDiff,
  transformerNotationHighlight,
  transformerRenderIndentGuides,
} from "@shikijs/transformers";
import { unified } from "unified";
import { VFile } from "vfile";
import { visit } from "unist-util-visit";

export interface AnalyzeOptions {
  readonly root: string;
  readonly filename: string;
  readonly maxTocDepth: number;
  readonly codeEmbedDir: string;
  readonly variables: Readonly<Record<string, string>>;
}

export interface Options extends AnalyzeOptions {
  readonly codeLightTheme: string;
  readonly codeDarkTheme: string;
  readonly minLineNumberLines: number;
}

export type { AdmonitionType } from "./remark-admonition.ts";
export type { TocItem } from "./rehype-toc.ts";
export type { TocItems };

export type Frontmatter = Readonly<Record<string, unknown>>;

export interface Output {
  readonly title: string;
  readonly frontmatter: Frontmatter;
  readonly svelteComponents: Set<string>;
  readonly markup: string;
  readonly toc: TocItems;
}

export interface Link {
  readonly url: string;
  readonly line?: number;
}

export interface Analysis {
  readonly title: string;
  readonly links: readonly Link[];
  // The ids of all elements, which links can target with a URL fragment
  readonly ids: ReadonlySet<string>;
}

interface Data extends Record<string, unknown> {
  svelteComponents: Set<string>;
  title: string;
  toc: TocItems;
  frontmatter: Frontmatter;
}

/**
 * Run only the part of compile() that decides the title, the heading ids and
 * the link URLs. It renders no code and no diagrams.
 */
export async function analyze(
  source: string,
  opts: AnalyzeOptions,
): Promise<Analysis> {
  const { tree, data } = await parse(source, opts);
  const links: Link[] = [];
  const ids = new Set<string>();
  visit(tree, "element", (node) => {
    const { id, href } = node.properties;
    if (typeof id === "string") {
      ids.add(id);
    }
    if (node.tagName === "a" && typeof href === "string") {
      const line = node.position?.start.line;
      links.push(line === undefined ? { url: href } : { url: href, line });
    }
  });
  return { title: data.title, links, ids };
}

export async function compile(source: string, opts: Options): Promise<Output> {
  const { tree, file, data } = await parse(source, opts);
  const processor = unified()
    .use(rehypeAutolinkHeadings, {
      behavior: "append",
      properties: {
        ariaHidden: "true",
        tabIndex: -1,
        "data-pagefind-ignore": "true",
      },
      content: {
        type: "text",
        value: "🔗",
      },
      test(node) {
        return node.tagName !== "h1";
      },
    })
    .use(rehypeMermaid, {
      strategy: "img-svg",
    })
    .use(rehypeShiki, {
      defaultColor: false,
      defaultLanguage: "text",
      tabindex: false,
      themes: {
        light: opts.codeLightTheme,
        dark: opts.codeDarkTheme,
      },
      transformers: [
        transformerNotationDiff({
          matchAlgorithm: "v3",
        }),
        transformerNotationHighlight(),
        transformerRenderIndentGuides(),
        transformerMetaHighlight(),
        transformerCustom({
          minLines: opts.minLineNumberLines,
        }),
      ],
    })
    .use(rehypeEscape)
    .use(rehypeStringify, {
      allowDangerousHtml: true,
    });
  const markup = processor.stringify(await processor.run(tree, file), file);
  return {
    svelteComponents: data.svelteComponents,
    title: data.title,
    markup,
    frontmatter: data.frontmatter,
    toc: data.toc,
  };
}

async function parse(
  source: string,
  opts: AnalyzeOptions,
): Promise<{ tree: Root; file: VFile; data: Data }> {
  const data: Data = {
    svelteComponents: new Set<string>(),
    title: "",
    toc: [],
    frontmatter: {},
  };
  const file = new VFile({
    cwd: opts.root,
    path: opts.filename,
    value: source,
    data,
  });
  matter(file, { strip: true });
  const processor = unified()
    .use(remarkParse)
    .use(remarkGfm)
    .use(remarkDirective)
    .use(remarkDisableTextDirective)
    .use(remarkAdmonition)
    .use(remarkTabs)
    .use(remarkCodeEmbed, {
      dir: opts.codeEmbedDir,
    })
    .use(remarkTemplateVariables, {
      variables: opts.variables,
    })
    .use(remarkDocsLinks)
    .use(remarkRehype, {
      allowDangerousHtml: true,
    })
    .use(rehypeSlug)
    .use(rehypeToc, {
      maxTocDepth: opts.maxTocDepth,
    });
  const tree = await processor.run(processor.parse(file), file);
  return { tree, file, data };
}
