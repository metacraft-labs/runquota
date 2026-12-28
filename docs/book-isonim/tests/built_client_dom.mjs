// Drive the BUILT book client (public/assets/app.*.js) in a headless browser.
//
// The site is served under /runquota, matching GitHub project Pages. The
// assertions are about the program the build wrote: search result hrefs,
// the address Enter opens, the phone menu at 400 px, and the copy button.
//
// Usage: node tests/built_client_dom.mjs <public-dir> <chrome-path>

import http from "node:http";
import fs from "node:fs";
import path from "node:path";
import { createRequire } from "node:module";

const publicDir = path.resolve(process.argv[2] || "public");
const chromePath = process.argv[3];
const prefix = "/runquota";
const searchQuery = "observation";

function fail(message) {
  console.error("FAIL: " + message);
  process.exitCode = 1;
}

function mime(file) {
  if (file.endsWith(".html")) return "text/html; charset=utf-8";
  if (file.endsWith(".js")) return "text/javascript; charset=utf-8";
  if (file.endsWith(".css")) return "text/css; charset=utf-8";
  if (file.endsWith(".json")) return "application/json; charset=utf-8";
  if (file.endsWith(".svg")) return "image/svg+xml";
  if (file.endsWith(".woff2")) return "font/woff2";
  return "application/octet-stream";
}

function serveSite(root) {
  const server = http.createServer((req, res) => {
    const url = new URL(req.url, "http://127.0.0.1");
    let rel = decodeURIComponent(url.pathname);
    if (rel === prefix || rel === prefix + "/") rel = "/index.html";
    else if (rel.startsWith(prefix + "/")) rel = rel.slice(prefix.length);
    else {
      res.writeHead(404);
      res.end("not under prefix");
      return;
    }
    if (rel.endsWith("/")) rel += "index.html";
    const file = path.normalize(path.join(root, rel));
    if (!file.startsWith(root)) {
      res.writeHead(403);
      res.end("forbidden");
      return;
    }
    fs.readFile(file, (err, data) => {
      if (err) {
        const asIndex = path.join(file, "index.html");
        fs.readFile(asIndex, (err2, data2) => {
          if (err2) {
            res.writeHead(404);
            res.end("missing");
            return;
          }
          res.writeHead(200, { "content-type": "text/html; charset=utf-8" });
          res.end(data2);
        });
        return;
      }
      res.writeHead(200, { "content-type": mime(file) });
      res.end(data);
    });
  });
  return new Promise((resolve) => {
    server.listen(0, "127.0.0.1", () => {
      const { port } = server.address();
      resolve({ server, origin: "http://127.0.0.1:" + port });
    });
  });
}

async function loadPuppeteer() {
  const require = createRequire(import.meta.url);
  const candidates = [
    "puppeteer-core",
    path.resolve("build/node-tools/node_modules/puppeteer-core"),
  ];
  for (const candidate of candidates) {
    try {
      return require(candidate);
    } catch {
      // try the next location
    }
  }
  throw new Error(
    "puppeteer-core is not installed; the test recipe installs it under build/node-tools",
  );
}

function underPrefix(url) {
  try {
    const parsed = new URL(url, "http://127.0.0.1");
    return parsed.pathname === prefix || parsed.pathname.startsWith(prefix + "/");
  } catch {
    return typeof url === "string" && (url === prefix || url.startsWith(prefix + "/"));
  }
}

const puppeteer = await loadPuppeteer();
if (!chromePath) {
  throw new Error("chrome path is required");
}
if (!fs.existsSync(path.join(publicDir, "index.html"))) {
  throw new Error("built site is missing: " + publicDir);
}

const { server, origin } = await serveSite(publicDir);
// Every request to the browser has a time limit, and requests still open when
// the browser's connection closes are rejected (puppeteer rejects them on the
// close; protocolTimeout bounds the ones that never answer). A whole-run limit
// ends the job if anything else hangs, so a dead browser cannot hold it.
const requestLimitMs = 30000;
function abort(message) {
  console.error("FAIL: " + message);
  process.exit(1);
}
let closing = false;
const runLimit = setTimeout(() => abort("the browser check did not finish within 180 s"), 180000);
runLimit.unref();
const browser = await puppeteer.launch({
  executablePath: chromePath,
  headless: "new",
  args: ["--no-sandbox", "--disable-gpu", "--disable-dev-shm-usage"],
  protocolTimeout: requestLimitMs,
});
browser.on("disconnected", () => {
  if (!closing) abort("the browser connection closed before the check finished");
});

try {
  const context = browser.defaultBrowserContext();
  await context.overridePermissions(origin, [
    "clipboard-read",
    "clipboard-write",
    "clipboard-sanitized-write",
  ]);

  const page = await browser.newPage();
  page.setDefaultTimeout(requestLimitMs);
  page.setDefaultNavigationTimeout(requestLimitMs);
  await page.setViewport({ width: 400, height: 800 });
  await page.goto(origin + prefix + "/", { waitUntil: "networkidle0" });

  // --- search result links stay under /runquota ---
  await page.click("#docs-search-input");
  await page.type("#docs-search-input", searchQuery);
  await page.waitForSelector("#docs-search-results-wrapper a", { timeout: 5000 });
  const hrefs = await page.$$eval("#docs-search-results-wrapper a", (as) =>
    as.map((a) => a.getAttribute("href") || ""),
  );
  if (hrefs.length === 0) {
    fail("search for '" + searchQuery + "' produced no result links");
  }
  for (const href of hrefs) {
    if (!underPrefix(href)) {
      fail(
        "search result link is not under " +
          prefix +
          "/: " +
          href +
          " (all hrefs: " +
          hrefs.join(", ") +
          ")",
      );
    }
  }
  console.log("search result hrefs: " + hrefs.join(", "));

  // --- Enter opens the SELECTED result's address, under /runquota ---
  // The search marks the result under its cursor `aria-selected="true"`;
  // Enter must open exactly that one. A navigation that times out fails.
  const selectedHrefs = await page.$$eval(
    '#docs-search-results-wrapper [aria-selected="true"] a',
    (as) => as.map((a) => a.getAttribute("href") || ""),
  );
  if (selectedHrefs.length !== 1) {
    fail("expected exactly one selected search result, found " + selectedHrefs.length);
  } else {
    const expected = new URL(selectedHrefs[0], page.url()).pathname;
    if (!underPrefix(expected)) {
      fail("the selected result is not under " + prefix + "/: " + expected);
    }
    await Promise.all([
      page.waitForNavigation({ waitUntil: "networkidle0", timeout: 5000 }),
      page.keyboard.press("Enter"),
    ]);
    const opened = new URL(page.url()).pathname;
    if (opened !== expected) {
      fail("Enter opened " + opened + ", not the selected result " + expected);
    } else {
      console.log("Enter opened the selected result: " + opened);
    }
  }

  // --- phone menu at 400 px ---
  await page.goto(origin + prefix + "/", { waitUntil: "networkidle0" });
  const drawerState = async () =>
    page.evaluate(() => {
      const toggle = document.querySelector(".docs-nav-drawer-toggle");
      const body = document.querySelector(".docs-nav-drawer-body");
      return {
        expanded: toggle ? toggle.getAttribute("aria-expanded") : null,
        open: body ? body.getAttribute("data-open") : null,
      };
    });
  const before = await drawerState();
  if (before.expanded !== "false" || before.open !== "false") {
    fail("menu did not start closed: " + JSON.stringify(before));
  }
  // Click the element itself: at 400 px the toggle's layout box can extend
  // below the viewport, so a centre-point mouse click would miss it.
  await page.$eval(".docs-nav-drawer-toggle", (el) => el.click());
  const openedDrawer = await drawerState();
  if (openedDrawer.expanded !== "true" || openedDrawer.open !== "true") {
    fail("menu did not open at 400 px: " + JSON.stringify(openedDrawer));
  } else {
    await page.$eval(".docs-nav-drawer-toggle", (el) => el.click());
    const closedDrawer = await drawerState();
    if (closedDrawer.expanded !== "false" || closedDrawer.open !== "false") {
      fail("menu did not close at 400 px: " + JSON.stringify(closedDrawer));
    } else {
      console.log("menu opened and closed at 400 px");
    }
  }

  // --- copy button writes the code block to the clipboard ---
  await page.goto(origin + prefix + "/getting_started/", { waitUntil: "networkidle0" });
  const copy = await page.$(".docs-md-code-copy");
  if (!copy) {
    fail("getting_started has no .docs-md-code-copy button");
  } else {
    const expected = await page.$eval(".docs-md-code-block", (block) => {
      const code = block.querySelector("pre code") || block.querySelector("code");
      return code ? code.textContent : "";
    });
    await copy.click();
    const wrote = await page.evaluate(async () => {
      try {
        return await navigator.clipboard.readText();
      } catch (e) {
        return "CLIPBOARD_READ_FAILED: " + e;
      }
    });
    if (wrote !== expected) {
      fail(
        "copy button wrote " +
          JSON.stringify(wrote) +
          " instead of the code block " +
          JSON.stringify(expected),
      );
    } else {
      console.log("copy button wrote the code block to the clipboard");
    }
  }

  // --- behaviours the site already had: theme toggle and sidebar collapse ---
  await page.setViewport({ width: 1280, height: 800 });
  await page.goto(origin + prefix + "/", { waitUntil: "networkidle0" });
  const themeBefore = await page.$eval("#docs-theme-toggle", (el) =>
    el.getAttribute("data-theme"),
  );
  await page.click("#docs-theme-toggle");
  const themeAfter = await page.evaluate(() => ({
    button: document.getElementById("docs-theme-toggle").getAttribute("data-theme"),
    page: document.documentElement.getAttribute("data-theme"),
  }));
  if (!themeAfter.button || themeAfter.button === themeBefore || themeAfter.page !== themeAfter.button) {
    fail(
      "theme toggle did not switch: before=" +
        themeBefore +
        " after=" +
        JSON.stringify(themeAfter),
    );
  } else {
    console.log("theme toggle switched to " + themeAfter.button);
  }

  const section = await page.$(".docs-nav-section-title");
  if (!section) {
    fail("sidebar section title is missing");
  } else {
    const expandedBefore = await page.$eval(".docs-nav-section-title", (el) =>
      el.getAttribute("aria-expanded"),
    );
    await section.click();
    const expandedAfter = await page.$eval(".docs-nav-section-title", (el) =>
      el.getAttribute("aria-expanded"),
    );
    if (expandedAfter === expandedBefore) {
      fail("sidebar section title did not toggle collapse");
    } else {
      console.log("sidebar section collapse toggled");
    }
  }
} finally {
  closing = true;
  await browser.close();
  server.close();
}

if (process.exitCode) {
  process.exit(process.exitCode);
}
