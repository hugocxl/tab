// Check the built site in website/_site/: links, anchors, assets and the
// @hugocxl/design page contract (ds-* markup, recipe order, accent budget, one
// filled button per row, icons from @hugocxl/icons only, plain layout only), and what
// search engines and assistants read (head tags, JSON-LD, sitemap.xml, llms.txt, the
// Markdown copies). The design files, icons and vectors are checked against the
// @hugocxl packages in node_modules.
import { existsSync, readdirSync, readFileSync } from "node:fs";
import assert from "node:assert/strict";
import { createRequire } from "node:module";
import { dirname, join } from "node:path";
import { JSDOM } from "jsdom";

const site = "_site";
const pages = { "index.html": "home", "docs.html": "docs", "changelog.html": "changelog", "404.html": "notfound" };
const docs = new Map(
  Object.keys(pages).map((name) => [name, new JSDOM(readFileSync(`${site}/${name}`, "utf8")).window.document]),
);
const local = (href) => !/^(https?:|mailto:)/.test(href);
// Browsers ignore leading whitespace and control characters before a scheme.
const scriptable = (href) => /^(javascript|data|vbscript):/i.test(href.replace(/^[\u0000-\u0020]+/, "").replace(/[\t\n\r]/g, ""));
let links = 0;

for (const [name, doc] of docs) {
  for (const link of doc.querySelectorAll("a[href], area[href]")) {
    assert.ok(!scriptable(link.getAttribute("href")), `${name}: link to a script or data URL: ${link.getAttribute("href")}`);
  }
  // Every page carries the same strict Content-Security-Policy and referrer policy.
  assert.equal(
    doc.querySelector('head meta[http-equiv="Content-Security-Policy"]')?.getAttribute("content"),
    "default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self'; object-src 'none'; base-uri 'self'; form-action 'none';",
    `${name}: Content-Security-Policy`,
  );
  assert.equal(doc.querySelector('head meta[name="referrer"]')?.getAttribute("content"), "strict-origin-when-cross-origin", `${name}: referrer policy`);
  // The policy allows no inline or third-party scripts, styles or images.
  for (const script of doc.querySelectorAll("script")) {
    const src = script.getAttribute("src");
    assert.ok(script.type === "application/ld+json" || (src && local(src)), `${name}: inline or third-party script`);
  }
  for (const img of doc.querySelectorAll("img[src]")) assert.ok(local(img.getAttribute("src")), `${name}: third-party image`);
  for (const a of doc.querySelectorAll("a[href]")) {
    const href = a.getAttribute("href");
    if (!local(href)) continue;
    links++;
    const [path, hash] = href.split("#");
    const target = !path || path === "./" ? (path ? "index.html" : name) : path;
    assert.ok(existsSync(`${site}/${target}`), `${name}: missing ${href}`);
    if (hash) assert.ok(docs.get(target)?.getElementById(hash), `${name}: missing anchor ${href}`);
  }
  const sources = [...doc.querySelectorAll("[srcset]")].flatMap((el) => el.getAttribute("srcset").split(",").map((source) => source.trim().split(/\s+/)[0]));
  for (const element of doc.querySelectorAll("[src], link[href]")) {
    sources.push((element.getAttribute("src") || element.getAttribute("href")).split(/[?#]/)[0]);
  }
  for (const path of sources) {
    if (local(path)) assert.ok(existsSync(`${site}/${path}`), `${name}: missing asset ${path}`);
  }
  const ids = [...doc.querySelectorAll("[id]")].map((el) => el.id);
  assert.equal(new Set(ids).size, ids.length, `${name}: duplicate id`);
}

// Every page is a plain-layout design system page with the shared masthead and footer.
const linkList = (root) => [...root.querySelectorAll("a")].map((a) => `${a.textContent.trim()} ${a.getAttribute("href")}`);
const glyphs = /[←-⇿⌀-⏿■-➿⤀-⥿⬀-⯿\u{1F300}-\u{1FAFF}]/u;
for (const name of Object.keys(pages)) {
  const doc = docs.get(name);
  const body = doc.body;
  assert.ok(body.classList.contains("ds"), `${name}: body.ds`);
  assert.equal(body.dataset.layout, "plain", `${name}: plain layout`);
  assert.deepEqual(
    [...doc.querySelectorAll("head link[rel=stylesheet]")].map((link) => link.getAttribute("href")),
    ["design/design.css"],
    `${name}: design.css is the only stylesheet`,
  );
  assert.ok(doc.querySelector('head script[src="design/theme.js"]:not([type])'), `${name}: theme.js`);
  assert.ok(doc.querySelector('head script[type=module][src="design/design.js"]'), `${name}: design.js`);
  assert.ok(!doc.querySelector('[style], style, script[src*="sounds"], link[href*="font"]'), `${name}: no inline styles, fonts or sounds`);
  assert.equal(body.firstElementChild.className, "ds-masthead", `${name}: masthead first`);
  assert.equal(body.lastElementChild.className, "ds-footer", `${name}: footer last`);
  // Masthead: wordmark, a nav of at most three icon items, one page link, the theme button.
  const masthead = doc.querySelector(".ds-masthead");
  assert.deepEqual(
    [...masthead.children].map((el) => el.matches(".ds-wordmark") ? "wordmark" : el.tagName === "NAV" ? "nav" : el.matches(".ds-theme") ? "theme" : el.tagName.toLowerCase()),
    ["wordmark", "nav", "a", "theme"],
    `${name}: masthead order`,
  );
  assert.deepEqual(linkList(masthead), [
    "Tab ./",
    "Docs docs.html",
    "Changelog changelog.html",
    "GitHub https://github.com/hugocxl/tab",
  ]);
  const items = [...masthead.querySelectorAll(":scope > nav[aria-label] > a")];
  assert.ok(items.length <= 3, `${name}: at most three nav items`);
  for (const item of items) {
    assert.ok(item.firstElementChild?.matches("svg.ds-icon"), `${name}: nav item "${item.textContent.trim()}" starts with an icon`);
  }
  const current = [...masthead.querySelectorAll('nav a[aria-current="page"]')].map((a) => a.getAttribute("href"));
  assert.deepEqual(current, items.some((item) => item.getAttribute("href") === name) ? [name] : [], `${name}: current nav item`);
  assert.ok(
    !doc.querySelector(".ds-subnav, .ds-statement, .ds-sound, .ds-menu, .ds-pager, .ds-form, .ds-input, .ds-note, .ds-dot"),
    `${name}: no components removed from the design system`,
  );
  const theme = masthead.querySelector(":scope > button.ds-theme[data-ds-theme][aria-label]");
  assert.ok(theme?.querySelector('svg.ds-icon[data-icon="contrast"]'), `${name}: theme button`);
  assert.deepEqual(
    [...doc.querySelectorAll(".ds-footer > ul")].map((ul) => ul.textContent.trim()),
    ["© 2026 Hugo Corta", "GitHubnpm"],
    `${name}: footer`,
  );
  assert.deepEqual(linkList(doc.querySelector(".ds-footer")), [
    "GitHub https://github.com/hugocxl",
    "npm https://www.npmjs.com/~hugocxl",
  ]);
  assert.ok(doc.querySelectorAll(".ds-accent").length <= 2, `${name}: accent budget`);
  for (const actions of doc.querySelectorAll(".ds-actions")) {
    assert.ok(actions.querySelectorAll(".ds-button").length <= 1, `${name}: one filled button per row`);
  }
  // The home page is a grid of cards; docs and changelog are one prose column.
  const layout = pages[name] === "home" ? "main > div.ds-bento" : "main > article.ds-column.ds-opening";
  assert.equal(doc.querySelectorAll(layout).length, 1, `${name}: ${layout}`);
  assert.equal(doc.querySelector("main").children.length, 1, `${name}: one block in main`);
  assert.equal(doc.querySelectorAll("main").length, 1, `${name}: one main`);

  // Artwork: Stroke icons and vectors only, no glyphs standing in for icons.
  for (const svg of doc.querySelectorAll("svg")) {
    const icon = svg.matches('.ds-icon[data-icon][viewBox="0 0 16 16"][aria-hidden="true"]');
    const vector = svg.matches('.ds-vector[data-vector][role="img"]') && svg.querySelector(":scope > title") && svg.closest(".ds-media, .ds-grid, .ds-points");
    assert.ok(icon || vector, `${name}: svg that is neither an icon nor a vector`);
    assert.ok(!svg.closest(".ds-accent, h1, h2, h3"), `${name}: artwork in a heading or accent`);
    assert.ok(!svg.hasAttribute("color") && !svg.hasAttribute("xmlns"), `${name}: unprocessed svg`);
  }
  for (const element of doc.querySelectorAll("a, button, .ds-label, h1, h2, h3")) {
    assert.doesNotMatch(element.textContent, glyphs, `${name}: symbol character in "${element.textContent.trim()}"`);
  }
  for (const img of doc.querySelectorAll("img")) {
    // The app icon beside a headline is decorative (empty alt); pictures describe themselves.
    const icon = img.matches(":is(.ds-tile, .ds-cta) > img[src='assets/favicon.svg']");
    assert.ok(icon ? img.getAttribute("alt") === "" : img.getAttribute("alt"), `${name}: image alt`);
    assert.ok(icon || img.closest("figure.ds-wide > .ds-media, .ds-tile > figure"), `${name}: image outside a figure`);
  }
  for (const figure of doc.querySelectorAll("figure.ds-wide")) {
    assert.match(figure.querySelector("figcaption.ds-caption > .ds-label")?.textContent ?? "", /^Fig\. \d{2} \/ \S/, `${name}: caption`);
  }
  for (const table of doc.querySelectorAll("table")) {
    assert.ok(table.classList.contains("ds-table") && table.parentElement.matches(".ds-table-scroll[tabindex]"), `${name}: table`);
  }
  for (const pre of doc.querySelectorAll("pre")) {
    assert.ok(pre.matches(".ds-code > pre[tabindex]") && pre.nextElementSibling?.matches("button[type=button]"), `${name}: code`);
  }
}

// design/ holds the package's stylesheet and scripts, copied verbatim, and nothing else.
const design = join(dirname(createRequire(import.meta.url).resolve("@hugocxl/design/package.json")), "dist");
const designFiles = ["design.css", "design.js", "theme.js"];
assert.deepEqual(readdirSync(`${site}/design`).sort(), designFiles, "design/ files");
for (const file of designFiles) {
  assert.ok(readFileSync(`${site}/design/${file}`).equals(readFileSync(join(design, file))), `design/${file} matches @hugocxl/design`);
}
assert.ok(!existsSync(`${site}/system`) && !existsSync(`${site}/site.css`), "no old design system files");

// Every icon and vector is the package's artwork, inlined per DESIGN.md.
const body = (svg) => svg.replace(/^[\s\S]*?<svg[^>]*>/, "").replace(/<\/svg>\s*$/, "").replace(/\n\s*/g, "").trim();
let artwork = 0;
for (const [name, doc] of docs) {
  for (const svg of doc.querySelectorAll("svg.ds-icon[data-icon], svg.ds-vector[data-vector]")) {
    const icon = svg.classList.contains("ds-icon");
    const id = icon ? svg.dataset.icon : svg.dataset.vector;
    const module = icon ? `@hugocxl/icons/js/stroke/${id}` : `@hugocxl/vectors/js/${id}`;
    const source = Object.values(await import(module))[0];
    const host = new JSDOM(`<svg>${body(source)}</svg>`).window.document.body.firstElementChild;
    assert.equal(svg.innerHTML, host.innerHTML, `${name}: ${icon ? "icon" : "vector"} ${id} matches ${module}`);
    if (!icon) assert.equal(svg.getAttribute("viewBox"), source.match(/viewBox="([^"]*)"/)[1], `${name}: vector ${id} viewBox`);
    artwork++;
  }
}

// Recipe order per page (DESIGN.md › Page recipes).
const kind = (el) =>
  el.matches(".ds-hero") ? "hero"
  : el.matches(".ds-title") ? "title"
  : el.matches(".ds-meta") ? "meta"
  : el.matches(".ds-section") ? "section"
  : el.matches("figure.ds-wide") ? "figure-wide"
  : el.matches(".ds-grid") ? "figure-grid"
  : el.matches(".ds-index") ? "index"
  : el.matches(".ds-button") ? "button"
  : `?${el.tagName}`;
const recipes = {
  docs: /^title( meta)? section( section| figure-wide)*$/,
  changelog: /^title( section)? index$/,
  notfound: /^title section$/,
};
for (const [name, recipe] of Object.entries(pages)) {
  if (recipe === "home") continue;
  const doc = docs.get(name);
  const sequence = [...doc.querySelector("main > article").children].map(kind).join(" ");
  assert.match(sequence, recipes[recipe], `${name} (${recipe}) order: ${sequence}`);
  const lead = doc.querySelector("main > article > .ds-section");
  if (!lead) continue;
  assert.ok(!lead.querySelector(":scope > h2"), `${name}: lead section has no heading`);
  for (const section of [...doc.querySelectorAll("main > article > .ds-section")].slice(1)) {
    assert.ok(section.querySelector(":scope > h2"), `${name}: section without heading`);
  }
}

// Home (DESIGN.md › App page): a hero tile with the app icon, a two-tone display
// headline, a muted lead, the download button beside a soft pill to the docs and a
// platform label, beside the screen; text sections between rows of tiles; the closing row last.
const home = docs.get("index.html");
const bento = home.querySelector("main > .ds-bento");
const blocks = [...bento.children].map((el) =>
  el.matches(".ds-tile[data-kind=hero]") ? "hero" : el.matches(".ds-tile") ? "tile" : el.matches(".ds-section") ? "section" : el.matches(".ds-cta") ? "cta" : `?${el.tagName}`,
).join(" ");
assert.match(blocks, /^hero( tile)+( section( tile)+)+ section cta$/, `home order: ${blocks}`);
const hero = bento.querySelector(":scope > .ds-tile[data-kind=hero]");
assert.deepEqual(
  [...hero.children].map((el) => el.tagName.toLowerCase() + (el.className ? `.${el.className}` : "")),
  ["img", "h1", "p", "p.ds-actions", "p"],
  "hero markup",
);
assert.equal(hero.querySelectorAll("h1 > .ds-muted").length, 1, "two-tone headline");
assert.ok(home.querySelectorAll(".ds-accent").length <= 1, "home accent budget");
assert.equal(hero.querySelector(".ds-actions > .ds-button").getAttribute("href"), "https://github.com/hugocxl/tab/releases/latest");
assert.ok(hero.querySelector('.ds-actions > a.ds-more[href="docs.html"] > svg.ds-icon[data-icon="arrow-right"]:last-child'), "hero secondary button");
assert.ok(bento.querySelectorAll(".ds-tile[data-tone=aurora], .ds-tile[data-tone=meadow], .ds-tile[data-tone=peach]").length <= 2, "pastel tones are scarce");
// Pictures are scarce: the screen beside the hero (the Mac, then the iPhone), and after that a
// picture only beside the words it illustrates, never two rows of cards that are all pictures.
// Each has a file per theme, shown by data-theme-only, and only the hero's light one loads eagerly.
const pictureTiles = [...bento.querySelectorAll(":scope > .ds-tile:has(> figure:only-child)")];
const wordTiles = bento.querySelectorAll(":scope > .ds-tile:not(:has(> figure))");
assert.ok(pictureTiles.length <= 4 && pictureTiles.length < wordTiles.length, "pictures are scarce");
assert.deepEqual(pictureTiles.slice(0, 2), [hero.nextElementSibling, hero.nextElementSibling.nextElementSibling], "the screen follows the hero");
for (const tile of pictureTiles.slice(2)) {
  const neighbours = [tile.previousElementSibling, tile.nextElementSibling];
  assert.ok(neighbours.some((el) => el?.matches(".ds-tile:not(:has(> figure))")), "picture beside its words");
  assert.ok(!neighbours.some((el) => pictureTiles.includes(el)), "no two pictures side by side after the hero");
}
for (const figure of bento.querySelectorAll(".ds-tile > figure")) {
  assert.deepEqual([...figure.children].map((img) => img.dataset.themeOnly), ["light", "dark"], "picture per theme");
  const [light, dark] = figure.children;
  assert.equal(light.alt, dark.alt, "one description per picture");
  assert.equal(dark.getAttribute("loading"), "lazy", "the dark picture waits");
  assert.ok(light.getAttribute("loading") === "lazy" || pictureTiles.indexOf(figure.parentElement) < 2, "pictures under the hero load lazily");
  for (const img of figure.children) assert.ok(img.getAttribute("width") && img.getAttribute("height") && img.getAttribute("sizes"), "picture size");
}
assert.equal(bento.querySelectorAll(".ds-tile[data-tone=ink]").length, 1, "one ink card");
// The picture shared before the redesign keeps its address.
assert.ok(existsSync(`${site}/assets/tab-window.png`), "assets/tab-window.png still ships");
assert.equal(bento.querySelector(":scope > .ds-cta .ds-button")?.getAttribute("href"), "https://github.com/hugocxl/tab/releases/latest", "closing row downloads");

// Changelog: one row per version in CHANGELOG.md, newest first.
const changelog = readFileSync("../CHANGELOG.md", "utf8");
const versions = [...changelog.matchAll(/^## (\d+\.\d+\.\d+) - /gm)].map((m) => m[1]);
const rows = [...docs.get("changelog.html").querySelectorAll(".ds-index > li h2")].map((h) => h.textContent);
assert.deepEqual(rows, versions, "changelog rows");
assert.match(home.querySelector("main").textContent, new RegExp(`Version ${versions[0].replaceAll(".", "\\.")}`));

// ─── Search engines and assistants ──────────────────────────────────────
const origin = "https://hugocxl.github.io/tab/";
const built = (path) => {
  assert.ok(path.startsWith(origin), `${path} is outside the site`);
  const file = path.slice(origin.length).split("#")[0] || "index.html";
  assert.ok(existsSync(`${site}/${file}`), `missing ${path}`);
  return file;
};
const indexed = Object.keys(pages).filter((name) => name !== "404.html");
const seen = { title: new Set(), description: new Set() };
for (const [name, doc] of docs) {
  const meta = (key) => doc.querySelector(`meta[name="${key}"], meta[property="${key}"]`)?.getAttribute("content");
  assert.equal(doc.documentElement.lang, "en", `${name}: lang`);
  assert.equal(doc.querySelectorAll("h1").length, 1, `${name}: one h1`);
  if (!indexed.includes(name)) {
    // The 404 page is served at any depth: its links resolve from the site's root, and it stays out of the index.
    assert.equal(doc.querySelector("base")?.getAttribute("href"), "/tab/", `${name}: base`);
    assert.equal(meta("robots"), "noindex", `${name}: noindex`);
    assert.ok(!doc.querySelector('link[rel=canonical], script[type="application/ld+json"]'), `${name}: no canonical or structured data`);
    continue;
  }
  assert.ok(!meta("robots") && !doc.querySelector("base"), `${name}: indexable`);
  const url = origin + (name === "index.html" ? "" : name);
  const title = doc.title;
  const description = meta("description");
  assert.ok(title.length >= 30 && title.length <= 60, `${name}: title is ${title.length} characters`);
  assert.ok(description.length >= 120 && description.length <= 160, `${name}: description is ${description.length} characters`);
  for (const [key, value] of [["title", title], ["description", description]]) {
    assert.ok(!seen[key].has(value), `${name}: ${key} repeats another page's`);
    seen[key].add(value);
    assert.equal(meta(`og:${key}`), value, `${name}: og:${key}`);
    assert.equal(meta(`twitter:${key}`), value, `${name}: twitter:${key}`);
  }
  assert.equal(doc.querySelector("link[rel=canonical]").getAttribute("href"), url, `${name}: canonical`);
  assert.equal(meta("og:url"), url, `${name}: og:url`);
  assert.equal(meta("twitter:card"), "summary_large_image", `${name}: twitter card`);
  for (const key of ["og:type", "og:site_name", "og:locale", "og:image:alt", "twitter:site", "twitter:creator", "twitter:image:alt", "theme-color"]) {
    assert.ok(meta(key), `${name}: ${key}`);
  }
  // The social image is a real 1200x630 PNG in the build.
  const image = readFileSync(`${site}/${built(meta("og:image"))}`);
  assert.equal(meta("twitter:image"), meta("og:image"), `${name}: twitter:image`);
  assert.deepEqual([image.readUInt32BE(16), image.readUInt32BE(20)], [1200, 630], `${name}: social image size`);
  assert.deepEqual([meta("og:image:width"), meta("og:image:height")], ["1200", "630"], `${name}: og:image size`);
  assert.equal(doc.querySelector('link[rel=alternate][type="text/markdown"]').getAttribute("href"), `${name}.md`, `${name}: Markdown copy`);
  assert.ok(readFileSync(`${site}/${name}.md`, "utf8").startsWith("# "), `${name}.md starts with a heading`);

  // Structured data: one JSON-LD graph whose references resolve and whose addresses exist.
  const blocks = doc.querySelectorAll('script[type="application/ld+json"]');
  assert.equal(blocks.length, 1, `${name}: one JSON-LD block`);
  const data = JSON.parse(blocks[0].textContent);
  assert.equal(data["@context"], "https://schema.org", `${name}: JSON-LD context`);
  const graph = data["@graph"];
  const ids = new Set(graph.map((node) => node["@id"]).filter(Boolean));
  const types = graph.map((node) => node["@type"]);
  const expected = { home: ["WebSite", "SoftwareApplication", "Person"], docs: ["TechArticle", "BreadcrumbList"], changelog: ["WebPage", "BreadcrumbList"] }[pages[name]];
  for (const type of expected) assert.ok(types.includes(type), `${name}: JSON-LD ${type}`);
  assert.equal(graph.find((node) => node["@type"] === "Person")["@id"], "https://hugocxl.com/#person", `${name}: Person @id`);
  (function walk(node) {
    if (Array.isArray(node)) return node.forEach(walk);
    if (!node || typeof node !== "object") return;
    const keys = Object.keys(node);
    if (keys.length === 1 && keys[0] === "@id") assert.ok(ids.has(node["@id"]), `${name}: JSON-LD reference ${node["@id"]}`);
    for (const [key, value] of Object.entries(node)) {
      if (typeof value === "string" && value.startsWith(origin) && key !== "@id") built(value);
      walk(value);
    }
  })(graph);
  if (pages[name] === "home") {
    const app = graph.find((node) => node["@type"] === "SoftwareApplication");
    assert.equal(app.softwareVersion, versions[0], "JSON-LD version");
    for (const key of ["name", "description", "applicationCategory", "operatingSystem", "offers", "downloadUrl", "license", "author"]) assert.ok(app[key], `JSON-LD SoftwareApplication ${key}`);
    assert.deepEqual(app.featureList, [...home.querySelectorAll(".ds-points h3")].map((h) => `${h.textContent} panes`), "JSON-LD features are the page's panes");
  } else {
    const crumbs = graph.find((node) => node["@type"] === "BreadcrumbList").itemListElement;
    assert.deepEqual(crumbs.map((crumb) => crumb.item), [origin, url], `${name}: breadcrumbs`);
  }
}

// sitemap.xml lists every indexable page, dated by the latest version.
const sitemap = readFileSync(`${site}/sitemap.xml`, "utf8");
const latestDate = changelog.match(/^## \d+\.\d+\.\d+ - (\d{4}-\d{2}-\d{2})$/m)[1];
assert.deepEqual(
  [...sitemap.matchAll(/<url><loc>([^<]+)<\/loc><lastmod>([^<]+)<\/lastmod><\/url>/g)].map((m) => `${m[1]} ${m[2]}`),
  indexed.map((name) => `${origin}${name === "index.html" ? "" : name} ${latestDate}`),
  "sitemap.xml",
);

// llms.txt (llmstxt.org): a title, a summary, then sections of links that all resolve.
const llms = readFileSync(`${site}/llms.txt`, "utf8");
assert.match(llms, /^# Tab\n\n> \S.*\n\n/, "llms.txt title and summary");
const llmsLinks = [...llms.matchAll(/^- \[[^\]]+\]\(([^)]+)\): \S/gm)].map((m) => m[1]);
assert.equal(llmsLinks.length, llms.split("\n").filter((line) => line.startsWith("- ")).length, "llms.txt link lines");
for (const link of llmsLinks.filter((link) => link.startsWith(origin))) {
  const hash = link.split("#")[1];
  const file = built(link);
  if (hash) assert.ok(docs.get(file)?.getElementById(hash), `llms.txt: missing anchor ${link}`);
}
for (const id of [...docs.get("docs.html").querySelectorAll("section.ds-section[id]")].map((section) => section.id)) {
  assert.ok(llmsLinks.includes(`${origin}docs.html#${id}`), `llms.txt: docs section ${id}`);
}
const full = readFileSync(`${site}/llms-full.txt`, "utf8");
for (const name of indexed) assert.ok(full.includes(readFileSync(`${site}/${name}.md`, "utf8").trimEnd()), `llms-full.txt holds ${name}.md`);
JSON.parse(readFileSync(`${site}/site.webmanifest`, "utf8")).icons.forEach((icon) => assert.ok(existsSync(`${site}/${icon.src}`), `manifest icon ${icon.src}`));

// Headings never skip a level, on any page.
for (const [name, doc] of docs) {
  let level = 0;
  for (const heading of doc.querySelectorAll("h1, h2, h3, h4, h5, h6")) {
    const next = Number(heading.tagName[1]);
    assert.ok(next <= level + 1, `${name}: h${next} "${heading.textContent.trim().slice(0, 40)}" follows h${level}`);
    level = next;
  }
}

console.log(`Site verified: ${docs.size} pages, ${links} local links, ${artwork} inlined icons and vectors, ${designFiles.length} design files, ${versions.length} changelog versions.`);
