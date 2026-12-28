## Drive the BUILT book client in a headless browser.
##
## `just test` builds the site under `/runquota` first. This suite serves that
## `public/` tree and loads the hashed `assets/app.*.js` the pages name, so it
## fails when the shipped program writes a search link without the prefix,
## ignores the phone menu, or leaves a copy button unwired.
##
## Needs Node.js and a Chrome/Chromium binary (the book's flake shell provides
## both on Linux). The driver is `tests/built_client_dom.mjs`.

import std/[os, osproc, unittest]

proc bookDir(): string =
  currentSourcePath().parentDir.parentDir

proc findChrome(): string =
  for key in ["CHROME_PATH", "PLAYWRIGHT_CHROMIUM_EXECUTABLE", "CHROMIUM_PATH"]:
    let value = getEnv(key)
    if value.len > 0 and fileExists(value):
      return value
  for name in ["chromium", "chromium-browser", "google-chrome",
               "google-chrome-stable", "chrome"]:
    let found = findExe(name)
    if found.len > 0:
      return found
  ""

proc ensurePuppeteer(book: string) =
  let marker = book / "build" / "node-tools" / "node_modules" / "puppeteer-core"
  if dirExists(marker):
    return
  createDir(book / "build" / "node-tools")
  let cmd = "npm install --prefix " & quoteShell(book / "build" / "node-tools") &
    " puppeteer-core@24"
  let (output, code) = execCmdEx(cmd)
  if code != 0:
    checkpoint output
    raise newException(IOError, "npm install puppeteer-core failed")

suite "RunQuota book built client under /runquota":
  test "search links, Enter, the phone menu and copy use the built program":
    let book = bookDir()
    let publicDir = book / "public"
    check fileExists(publicDir / "index.html")
    let chrome = findChrome()
    check chrome.len > 0
    check findExe("node").len > 0
    ensurePuppeteer(book)
    let driver = book / "tests" / "built_client_dom.mjs"
    let cmd = "node " & quoteShell(driver) & " " & quoteShell(publicDir) & " " &
      quoteShell(chrome)
    let (output, code) = execCmdEx(cmd, workingDir = book)
    checkpoint output
    check code == 0
