// Build the GitHub Pages site from website/ into website/_site/.
// Pages follow @hugocxl/design, whose stylesheet and scripts are copied from the
// package into design/, with Stroke icons from @hugocxl/icons and vectors from
// @hugocxl/vectors inlined at build time. The changelog page and the version
// come from CHANGELOG.md. Search and assistant files (meta tags, JSON-LD,
// sitemap.xml, llms.txt, a Markdown copy of each page) are generated from the
// same pages, so they cannot drift from what the site says.
import { cpSync, mkdirSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import { dirname, join } from "node:path";
import { JSDOM } from "jsdom";

const out = "_site";
const read = (path) => readFileSync(path, "utf8");
const escape = (text) =>
  String(text).replace(/[&<>"]/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" })[c]);

const design = join(dirname(createRequire(import.meta.url).resolve("@hugocxl/design/package.json")), "dist");
const designFiles = ["design.css", "theme.js", "design.js"];

// ─── Artwork: Stroke icons and vectors, inlined per DESIGN.md ──────────
// The names come from {{icon NAME}} and {{vector NAME}} in the templates.
const templates = [
  ...readdirSync(".").filter((name) => name.endsWith(".html")),
  ...readdirSync("partials").map((name) => `partials/${name}`),
];
const artwork = { icon: new Map(), vector: new Map() };
for (const path of templates) {
  for (const [, kind, name] of read(path).matchAll(/\{\{(icon|vector) ([\w-]+)\}\}/g)) {
    if (artwork[kind].has(name)) continue;
    const module = kind === "icon" ? `@hugocxl/icons/js/stroke/${name}` : `@hugocxl/vectors/js/${name}`;
    artwork[kind].set(name, Object.values(await import(module))[0]);
  }
}
const inner = (svg) => svg.replace(/^[\s\S]*?<svg[^>]*>/, "").replace(/<\/svg>\s*$/, "").trim();
const icon = (name) =>
  `<svg class="ds-icon" data-icon="${name}" viewBox="0 0 16 16" fill="none" aria-hidden="true">${inner(artwork.icon.get(name)).replace(/\n\s*/g, "")}</svg>`;
const vector = (name) =>
  artwork.vector.get(name)
    .trim()
    .replace(/ xmlns="[^"]*"/, ` class="ds-vector" data-vector="${name}"`)
    .replace(/ color="[^"]*"/, "")
    .replace(/\n\s*/g, "");

// ─── Changelog ──────────────────────────────────────────────────────────
// A Markdown link becomes a link only to the web, to mail or to a relative
// path; any other scheme (javascript:, data:, vbscript: …) stays plain text.
const safeHref = (href) => /^(https?:\/\/|mailto:)/i.test(href) || !/^[^/?#]*:/.test(href);
const inline = (text) =>
  escape(text)
    .replace(/`([^`]+)`/g, "<code>$1</code>")
    .replace(/\*\*([^*]+)\*\*/g, "<strong>$1</strong>")
    .replace(/\[([^\]]+)\]\(([^)\s]+)\)/g, (match, label, href) => (safeHref(href) ? `<a href="${href}">${label}</a>` : match));

const versions = [];
for (const line of read("../CHANGELOG.md").split("\n")) {
  const version = line.match(/^## (\d+\.\d+\.\d+) - (\d{4}-\d{2}-\d{2})$/);
  if (version) versions.push({ number: version[1], date: version[2], groups: [] });
  else if (!versions.length) continue;
  else if (line.startsWith("### ")) versions.at(-1).groups.push({ name: line.slice(4).trim(), entries: [] });
  else if (line.startsWith("- ")) versions.at(-1).groups.at(-1).entries.push(line.slice(2).trim());
  else if (/^\s+\S/.test(line)) {
    const entries = versions.at(-1).groups.at(-1).entries;
    entries[entries.length - 1] += ` ${line.trim()}`;
  }
}
if (!versions.length) throw new Error("No versions in CHANGELOG.md");

const longDate = (iso, month = "long") =>
  new Date(`${iso}T00:00:00Z`).toLocaleDateString("en-GB", { day: "numeric", month, year: "numeric", timeZone: "UTC" });
// Versions are h2: the list follows the page's h1 with no section heading between.
const changelog = [
  '      <ol class="ds-index">',
  ...versions.map(({ number, date, groups }) => {
    const text = groups
      .filter((group) => group.entries.length)
      .map((group) => `<p><strong>${escape(group.name)}.</strong> ${group.entries.map(inline).join(" ")}</p>`)
      .join("");
    return `        <li id="v${number}"><span class="ds-label"><time datetime="${date}">${longDate(date, "short")}</time></span><div><h2>${number}</h2>${text}</div></li>`;
  }),
  "      </ol>",
].join("\n");

const latest = versions[0];
const values = {
  version: latest.number,
  date: latest.date,
  "date-long": longDate(latest.date),
  changelog,
};

// ─── Pages ──────────────────────────────────────────────────────────────
// Each page's {{head …}} line holds its title, description and canonical path.
const origin = "https://hugocxl.github.io/tab/";
const repository = "https://github.com/hugocxl/tab";
const pageNames = ["index.html", "docs.html", "changelog.html", "404.html"];
const pages = pageNames.map((name) => {
  const template = read(name);
  const head = Object.fromEntries([...template.match(/\{\{head ([^}]*)\}\}/)[1].matchAll(/(\w+)="([^"]*)"/g)].map((m) => [m[1], m[2]]));
  return { name, template, ...head, url: origin + head.canonical, indexed: head.index !== "no" };
});
const indexed = pages.filter((page) => page.indexed);
const home = pages[0];

// ─── Search and social tags ─────────────────────────────────────────────
const social = {
  image: `${origin}assets/og.png`,
  alt: "Tab: terminals, agents, simulators and browsers, side by side in one native workspace",
};
const hugo = {
  "@type": "Person",
  "@id": "https://hugocxl.com/#person",
  name: "Hugo Corta",
  url: "https://hugocxl.com",
  sameAs: ["https://github.com/hugocxl", "https://x.com/hugocxl", "https://linkedin.com/in/hugocxl", "https://www.npmjs.com/~hugocxl"],
};
const website = {
  "@type": "WebSite",
  "@id": `${origin}#website`,
  name: "Tab",
  url: origin,
  description: home.description,
  inLanguage: "en",
  publisher: { "@id": hugo["@id"] },
};
// Every fact here restates the home page and the docs: free, open source, MIT,
// Apple silicon, macOS 27 or later, and the four panes.
const app = {
  "@type": "SoftwareApplication",
  "@id": `${origin}#app`,
  name: "Tab",
  description: home.description,
  url: origin,
  image: social.image,
  screenshot: `${origin}assets/pictures/hero-light-2000.webp`,
  applicationCategory: "DeveloperApplication",
  operatingSystem: "macOS 27 or later",
  processorRequirements: "Apple silicon",
  softwareVersion: latest.number,
  dateModified: latest.date,
  downloadUrl: `${repository}/releases/latest`,
  releaseNotes: `${origin}changelog.html`,
  softwareHelp: { "@type": "CreativeWork", url: `${origin}docs.html` },
  license: `${repository}/blob/main/LICENSE`,
  isAccessibleForFree: true,
  offers: { "@type": "Offer", price: "0", priceCurrency: "USD" },
  featureList: [...home.template.matchAll(/<li>\{\{icon [\w-]+\}\}<h3>([^<]+)<\/h3>/g)].map((m) => `${m[1]} panes`),
  author: { "@id": hugo["@id"] },
  sameAs: [repository],
};
const crumbs = (page) => ({
  "@type": "BreadcrumbList",
  itemListElement: [
    { "@type": "ListItem", position: 1, name: "Tab", item: origin },
    { "@type": "ListItem", position: 2, name: page.name === "docs.html" ? "Docs" : "Changelog", item: page.url },
  ],
});
function structured(page) {
  const about = { "@id": app["@id"] };
  const part = { "@id": website["@id"] };
  const common = { headline: page.title, name: page.title, description: page.description, url: page.url, inLanguage: "en", dateModified: latest.date, isPartOf: part, about };
  const graph =
    page.name === "index.html" ? [website, app, hugo]
    : page.name === "docs.html" ? [
        { "@type": "TechArticle", ...common, mainEntityOfPage: page.url, image: social.image, author: { "@id": hugo["@id"] }, publisher: { "@id": hugo["@id"] } },
        crumbs(page), website, hugo,
      ]
    : [{ "@type": "WebPage", ...common }, crumbs(page), website, hugo];
  if (page.name !== "index.html") graph.splice(-2, 0, { "@type": "SoftwareApplication", "@id": app["@id"], name: app.name, url: app.url });
  return JSON.stringify({ "@context": "https://schema.org", "@graph": graph }).replace(/</g, "\\u003c");
}
function seo(page) {
  // The 404 page is served at any depth, so its links resolve from the site's root.
  if (!page.indexed) return ['  <base href="/tab/">', '  <meta name="robots" content="noindex">'].join("\n");
  return [
    `  <link rel="canonical" href="${escape(page.url)}">`,
    '  <link rel="sitemap" type="application/xml" href="sitemap.xml">',
    `  <link rel="alternate" type="text/markdown" href="${escape(page.name)}.md">`,
    '  <meta property="og:type" content="website">',
    '  <meta property="og:site_name" content="Tab">',
    '  <meta property="og:locale" content="en_US">',
    `  <meta property="og:title" content="${escape(page.title)}">`,
    `  <meta property="og:description" content="${escape(page.description)}">`,
    `  <meta property="og:url" content="${escape(page.url)}">`,
    `  <meta property="og:image" content="${escape(social.image)}">`,
    '  <meta property="og:image:type" content="image/png">',
    '  <meta property="og:image:width" content="1200">',
    '  <meta property="og:image:height" content="630">',
    `  <meta property="og:image:alt" content="${escape(social.alt)}">`,
    '  <meta name="twitter:card" content="summary_large_image">',
    '  <meta name="twitter:site" content="@hugocxl">',
    '  <meta name="twitter:creator" content="@hugocxl">',
    `  <meta name="twitter:title" content="${escape(page.title)}">`,
    `  <meta name="twitter:description" content="${escape(page.description)}">`,
    `  <meta name="twitter:image" content="${escape(social.image)}">`,
    `  <meta name="twitter:image:alt" content="${escape(social.alt)}">`,
    `  <script type="application/ld+json">${structured(page)}</script>`,
  ].join("\n");
}

// ─── Pictures ───────────────────────────────────────────────────────────
// {{picture NAME WxH widths="…" sizes="…" alt="…" [eager]}}: a figure with the picture's light
// and dark files from assets/pictures/ (scripts/pictures.sh), each shown in its own theme by
// data-theme-only. Only the light one may load with the page; the hidden one waits its turn.
const picture = (_, name, width, height, widths, sizes, alt, eager) => {
  const img = (theme) => {
    const files = widths.split(" ").map((w) => `assets/pictures/${name}-${theme}-${w}.webp ${w}w`);
    const loading = eager && theme === "light" ? 'fetchpriority="high"' : 'loading="lazy"';
    return `<img data-theme-only="${theme}" src="${escape(files.at(-1).split(" ")[0])}" srcset="${escape(files.join(", "))}" sizes="${escape(sizes)}" width="${width}" height="${height}" alt="${escape(alt)}" ${loading}>`;
  };
  return `<figure>${img("light")}${img("dark")}</figure>`;
};

// ─── Templates ──────────────────────────────────────────────────────────
const partial = (name) => read(`partials/${name}.html`).replace(/\n$/, "");
function render(page) {
  // The masthead marks the current page's nav item.
  const masthead = partial("masthead").replace(`<a href="${page.name}">`, `<a href="${page.name}" aria-current="page">`);
  const html = page.template
    .replace(/\{\{head [^}]*\}\}/, () =>
      partial("head").replace(/\{\{(\w+)\}\}/g, (_, key) => (key === "seo" ? seo(page) : escape(page[key] ?? ""))),
    )
    .replace("{{masthead}}", masthead)
    .replace("{{footer}}", partial("footer"))
    .replace(/\{\{picture ([\w-]+) (\d+)x(\d+) widths="([^"]*)" sizes="([^"]*)" alt="([^"]*)"( eager)?\}\}/g, picture)
    .replace(/\{\{icon ([\w-]+)\}\}/g, (_, name) => icon(name))
    .replace(/\{\{vector ([\w-]+)\}\}/g, (_, name) => vector(name))
    .replace(/\{\{([\w-]+)\}\}/g, (match, key) => (key in values ? values[key] : match));
  const unknown = html.match(/\{\{[^}]*\}\}/);
  if (unknown) throw new Error(`Unknown template value ${unknown[0]}`);
  return html;
}

// ─── Markdown copies for assistants ─────────────────────────────────────
// Each page's <main> as Markdown, at the page's address plus ".md" (llmstxt.org).
const squash = (text) => text.replace(/\s+/g, " ");
function inlineMarkdown(node) {
  let text = "";
  for (const child of node.childNodes) {
    if (child.nodeType === 3) text += squash(child.textContent);
    else if (child.nodeType !== 1 || child.matches("svg, button, img[data-theme-only=dark]")) continue;
    else if (child.matches("code")) text += `\`${child.textContent}\``;
    else if (child.matches("strong, h3")) text += `**${inlineMarkdown(child).trim()}**${child.matches("h3") ? ": " : ""}`;
    else if (child.matches("a[href]")) text += `[${inlineMarkdown(child).trim()}](${new URL(child.getAttribute("href"), origin)})`;
    else if (child.matches("img")) text += child.alt ? `![${child.alt}](${new URL(child.getAttribute("src"), origin)})` : "";
    else text += inlineMarkdown(child);
  }
  return text;
}
function blockMarkdown(node) {
  const blocks = [];
  for (const child of node.children) {
    const heading = child.tagName.match(/^H([1-3])$/);
    if (heading) blocks.push(`${"#".repeat(heading[1])} ${inlineMarkdown(child).trim()}`);
    else if (child.matches("p.ds-actions, ul.ds-meta")) blocks.push([...child.children].map((el) => inlineMarkdown(el.matches("a") ? { childNodes: [el] } : el).trim()).join(" · "));
    else if (child.matches("p, figcaption")) blocks.push(inlineMarkdown(child).trim());
    else if (child.matches("ul, ol")) {
      blocks.push([...child.children].map((li, index) => `${child.matches("ol") ? `${index + 1}.` : "-"} ${inlineMarkdown(li).trim()}`).join("\n"));
    } else if (child.matches(".ds-code")) blocks.push(`\`\`\`\n${child.querySelector("pre").textContent.trimEnd()}\n\`\`\``);
    else if (child.matches(".ds-table-scroll")) {
      const rows = [...child.querySelectorAll("tr")].map((row) => `| ${[...row.children].map((cell) => inlineMarkdown(cell).trim()).join(" | ")} |`);
      rows.splice(1, 0, `|${" --- |".repeat(child.querySelector("tr").children.length)}`);
      blocks.push(rows.join("\n"));
    } else if (child.matches("img")) blocks.push(inlineMarkdown({ childNodes: [child] }));
    // Eyebrow labels and inlined artwork say nothing on their own.
    else if (!child.matches("svg, button, span.ds-label")) blocks.push(blockMarkdown(child));
  }
  return blocks.filter(Boolean).join("\n\n");
}
const dom = (html) => new JSDOM(html).window.document;
const pageMarkdown = (page, html) =>
  page.name === "changelog.html"
    ? read("../CHANGELOG.md").replace(/^# .*\n/, "# Tab changelog\n").trimEnd()
    : blockMarkdown(dom(html).querySelector("main"));

// ─── llms.txt: the site's index for assistants (llmstxt.org) ────────────
// A docs section is described by its lead sentence, or by its steps when it opens with a list.
function lead(section) {
  const first = [...section.children].find((el) => el.matches("p, ol, ul"));
  if (first.matches("ol, ul")) return [...first.children].map((li) => squash(li.textContent).trim()).join(" ");
  const sentence = first.cloneNode(true);
  sentence.querySelector(".ds-muted")?.remove();
  return squash(sentence.textContent).trim();
}
function llms(docs) {
  const [, docsPage, changelogPage] = pages;
  const sections = [...docs.querySelectorAll("main section.ds-section[id]")];
  return `# Tab

> ${home.description}

Tab is made by Hugo Corta and is MIT licensed. It runs on Apple silicon Macs with macOS 27 or later. Agent panes use the Claude Code or Codex command line tool already installed on the Mac; agent provider accounts and fees are separate. The current version is ${latest.number}, released on ${longDate(latest.date)}.

## Docs

- [Docs](${docsPage.url}.md): ${docsPage.description}
${sections.map((section) => `- [${squash(section.querySelector("h2").textContent).trim()}](${docsPage.url}#${section.id}): ${lead(section)}`).join("\n")}

## Website

- [Home](${home.url}index.html.md): What Tab is, its panes, tabs, agents, remote Macs, background server and iPhone and iPad client
- [Changelog](${changelogPage.url}.md): ${changelogPage.description}

## Source

- [GitHub repository](${repository}): Source code of the Mac app, the tabd server, the tab command and the iPhone and iPad app
- [Latest release](${repository}/releases/latest): The disk image to download for macOS
- [License](${repository}/blob/main/LICENSE): MIT

## Optional

- [Full text](${origin}llms-full.txt): The home page, the docs and the whole changelog in one file
- [AGENTS.md](${repository}/blob/main/AGENTS.md): Architecture and contribution rules
- [Third-party notices](${repository}/blob/main/THIRD_PARTY_NOTICES.md): Licenses of the code and artwork Tab includes
`;
}

// ─── Write the site ─────────────────────────────────────────────────────
rmSync(out, { recursive: true, force: true });
mkdirSync(out, { recursive: true });
mkdirSync(`${out}/design`);
for (const file of designFiles) cpSync(join(design, file), `${out}/design/${file}`);
cpSync("assets", `${out}/assets`, { recursive: true, filter: (path) => !path.endsWith(".DS_Store") });
const markdown = [];
let docs;
for (const page of pages) {
  const html = render(page);
  writeFileSync(`${out}/${page.name}`, html);
  if (!page.indexed) continue;
  if (page.name === "docs.html") docs = dom(html);
  markdown.push(pageMarkdown(page, html));
  writeFileSync(`${out}/${page.name}.md`, `${markdown.at(-1)}\n`);
}
writeFileSync(`${out}/llms.txt`, llms(docs));
writeFileSync(
  `${out}/llms-full.txt`,
  `# Tab\n\n> ${home.description}\n\n${indexed.map((page, index) => `Source: ${page.url}\n\n${markdown[index]}`).join("\n\n---\n\n")}\n`,
);
// Every page shows the current version, so each one changes with a release.
writeFileSync(
  `${out}/sitemap.xml`,
  `<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n${indexed
    .map((page) => `  <url><loc>${page.url}</loc><lastmod>${latest.date}</lastmod></url>`)
    .join("\n")}\n</urlset>\n`,
);
writeFileSync(
  `${out}/site.webmanifest`,
  `${JSON.stringify(
    {
      name: "Tab",
      short_name: "Tab",
      description: home.description,
      start_url: "./",
      scope: "./",
      display: "browser",
      background_color: "#0e0e0e",
      theme_color: "#0e0e0e",
      icons: [
        { src: "assets/icon-192.png", sizes: "192x192", type: "image/png" },
        { src: "assets/icon-512.png", sizes: "512x512", type: "image/png" },
        { src: "assets/favicon.svg", sizes: "any", type: "image/svg+xml" },
      ],
    },
    null,
    2,
  )}\n`,
);
writeFileSync(`${out}/.nojekyll`, "");
console.log(`Built site for Tab ${latest.number} with ${versions.length} changelog versions.`);
