// Check the built site in website/_site/: links, anchors, assets and the design system's
// page contract (DS markup, recipe order, accent budget, one filled button,
// icons from @hugocxl/icons only, plain layout only). The design system, icons
// and vectors are checked against the @hugocxl packages in node_modules.
import { existsSync, readdirSync, readFileSync } from "node:fs";
import assert from "node:assert/strict";
import { createRequire } from "node:module";
import { dirname, join, relative } from "node:path";
import { JSDOM } from "jsdom";

const site = "_site";
const pages = { "index.html": "home", "docs.html": "docs", "changelog.html": "changelog" };
const docs = new Map(
  Object.keys(pages).map((name) => [name, new JSDOM(readFileSync(`${site}/${name}`, "utf8")).window.document]),
);
const local = (href) => !/^(https?:|mailto:|data:)/.test(href);
let links = 0;

for (const [name, doc] of docs) {
  for (const a of doc.querySelectorAll("a[href]")) {
    const href = a.getAttribute("href");
    if (!local(href)) continue;
    links++;
    const [path, hash] = href.split("#");
    const target = !path || path === "./" ? (path ? "index.html" : name) : path;
    assert.ok(existsSync(`${site}/${target}`), `${name}: missing ${href}`);
    if (hash) assert.ok(docs.get(target)?.getElementById(hash), `${name}: missing anchor ${href}`);
  }
  for (const element of doc.querySelectorAll("[src], link[href]")) {
    const path = (element.getAttribute("src") || element.getAttribute("href")).split(/[?#]/)[0];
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
  assert.ok(!doc.querySelector('[data-layout="field"], [src*="gray-folds"]'), `${name}: no field layout`);
  assert.ok(doc.querySelector('head link[rel=stylesheet][href="system/ds.css"]'), `${name}: ds.css`);
  assert.ok(doc.querySelector('head script[src="system/theme.js"]:not([type])'), `${name}: theme.js`);
  assert.ok(doc.querySelector('head script[type=module][src="system/ds.js"]'), `${name}: ds.js`);
  assert.equal(body.firstElementChild.className, "ds-masthead", `${name}: masthead first`);
  assert.equal(body.lastElementChild.className, "ds-footer", `${name}: footer last`);
  // Masthead (0.3): wordmark, a nav of at most three icon items, one page link, the theme button.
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
  const items = [...masthead.querySelectorAll(":scope > nav[aria-label] > a, :scope > nav[aria-label] > details.ds-menu")];
  assert.ok(items.length <= 3, `${name}: at most three nav items`);
  for (const item of masthead.querySelectorAll(":scope > nav > a, :scope > nav > details.ds-menu > summary")) {
    assert.ok(item.firstElementChild?.matches("svg.ds-icon"), `${name}: nav item "${item.textContent.trim()}" starts with an icon`);
  }
  const current = [...masthead.querySelectorAll('nav a[aria-current="page"]')].map((a) => a.getAttribute("href"));
  assert.deepEqual(current, name === "index.html" ? [] : [name], `${name}: current nav item`);
  assert.ok(!doc.querySelector(".ds-subnav, .ds-statement"), `${name}: no 0.2 components`);
  const sounds = doc.querySelector('script[src="system/sounds.js"]');
  assert.equal(Boolean(masthead.querySelector(".ds-sound")), Boolean(sounds), `${name}: sound switch only with sounds.js`);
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
  assert.ok(doc.querySelectorAll(".ds-accent, .ds-dot").length <= 2, `${name}: accent budget`);
  assert.ok(doc.querySelectorAll(".ds-button").length <= 1, `${name}: one filled button`);
  assert.equal(doc.querySelectorAll("main > article.ds-column.ds-opening").length, 1, `${name}: one column`);
  assert.equal(doc.querySelectorAll("main").length, 1, `${name}: one main`);

  // Artwork: Stroke icons and vectors only, no glyphs standing in for icons.
  for (const svg of doc.querySelectorAll("svg")) {
    const icon = svg.matches('.ds-icon[data-icon][viewBox="0 0 16 16"][aria-hidden="true"]');
    const vector = svg.matches('.ds-vector[data-vector][role="img"]') && svg.querySelector(":scope > title") && svg.closest(".ds-media, .ds-grid");
    assert.ok(icon || vector, `${name}: svg that is neither an icon nor a vector`);
    assert.ok(!svg.closest(".ds-accent, h1, h2, h3"), `${name}: artwork in a heading or accent`);
    assert.ok(!svg.hasAttribute("color") && !svg.hasAttribute("xmlns"), `${name}: unprocessed svg`);
  }
  for (const element of doc.querySelectorAll("a, button, .ds-label, h1, h2, h3")) {
    assert.doesNotMatch(element.textContent, glyphs, `${name}: symbol character in "${element.textContent.trim()}"`);
  }
  for (const img of doc.querySelectorAll("img")) {
    assert.ok(img.getAttribute("alt"), `${name}: image without alt`);
    assert.ok(img.closest("figure.ds-wide > .ds-media"), `${name}: image outside figure-wide`);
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

// The design system is the package's system/ folder, copied verbatim.
const system = join(dirname(createRequire(import.meta.url).resolve("@hugocxl/design-system/package.json")), "system");
const files = (dir) =>
  readdirSync(dir, { recursive: true, withFileTypes: true })
    .filter((entry) => entry.isFile() && entry.name !== ".DS_Store")
    .map((entry) => relative(dir, join(entry.parentPath, entry.name)))
    .sort();
const systemFiles = files(system);
assert.deepEqual(files(`${site}/system`), systemFiles, "system/ files match @hugocxl/design-system");
for (const file of systemFiles) {
  assert.ok(readFileSync(`${site}/system/${file}`).equals(readFileSync(join(system, file))), `system/${file} matches the package`);
}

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
  home: /^hero (figure-wide|figure-grid)( section| figure-wide| figure-grid)*$/,
  docs: /^title( meta)? section( section| figure-wide)*$/,
  changelog: /^title( section)? index$/,
};
for (const [name, recipe] of Object.entries(pages)) {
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

// Home: the hero opens with an eyebrow, one accent phrase in the headline, a
// subhead and the download button beside a secondary button with its arrow.
const home = docs.get("index.html");
const hero = home.querySelector(".ds-hero");
assert.deepEqual([...hero.children].map((el) => el.tagName.toLowerCase() + (el.className ? `.${el.className}` : "")), ["p.ds-eyebrow", "h1", "p", "p.ds-actions"], "hero markup");
assert.equal(home.querySelectorAll(".ds-hero h1 .ds-accent").length, 1);
assert.equal(home.querySelectorAll(".ds-accent, .ds-dot").length, 1, "home accent budget");
assert.equal(hero.querySelector(".ds-actions > .ds-button").getAttribute("href"), "https://github.com/hugocxl/tab/releases/latest");
assert.ok(hero.querySelector('.ds-actions > a.ds-more[href="docs.html"] > svg.ds-icon[data-icon="arrow-right"]:last-child'), "hero secondary button");

// Changelog: one row per version in CHANGELOG.md, newest first.
const changelog = readFileSync("../CHANGELOG.md", "utf8");
const versions = [...changelog.matchAll(/^## (\d+\.\d+\.\d+) - /gm)].map((m) => m[1]);
const rows = [...docs.get("changelog.html").querySelectorAll(".ds-index > li h3")].map((h) => h.textContent);
assert.deepEqual(rows, versions, "changelog rows");
assert.match(home.querySelector("main").textContent, new RegExp(`Version ${versions[0].replaceAll(".", "\\.")}`));

// Site CSS stays inside the design system's tokens.
const css = readFileSync("site.css", "utf8").replace(/\/\*[\s\S]*?\*\//g, "");
assert.doesNotMatch(css, /#[0-9a-f]{3,8}\b|rgba?\(|hsla?\(|oklch\(/i, "site.css: literal color");
assert.doesNotMatch(css, /box-shadow|text-shadow|gradient|font-family|font-weight|font-size|border-radius:\s*\d|\d+px/i, "site.css: off-token style");
assert.doesNotMatch(css, /mono|Menlo|Monaco|Consolas|Courier/i, "site.css: no monospace");
for (const [, property] of css.matchAll(/var\((--[\w-]+)/g)) assert.match(property, /^--ds-/, `site.css: ${property}`);

console.log(`Site verified: ${docs.size} pages, ${links} local links, ${artwork} inlined icons and vectors, ${systemFiles.length} design system files, ${versions.length} changelog versions.`);
