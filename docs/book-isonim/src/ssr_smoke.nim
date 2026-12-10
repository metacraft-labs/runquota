## runquota/docs/book-isonim -- thin SSR entry.
##
## Calls the framework's own `renderRoute` with this site's `content/` dir and
## its own `DocsConfig`, passing NO explicit manifest -- letting the
## framework's default (`buildManifestFromContent`) auto-discover the route
## table from `content/`.
##
## This entry is not named `ssr.nim` because the framework's render module is:
## Nim resolves an import from the importing file's own directory first, so
## `import ssr` from a file called `src/ssr.nim` would name itself. With the
## names distinct, the framework module resolves through the `--path` entries
## of `config.nims` (and the generated `nim.cfg`), like every other framework
## import of the book, so the `RUNQUOTA_DOCS_*` variables the book's flake
## shell sets decide the one isonim-docs tree that is compiled.

when defined(js):
  {.error: "ssr_smoke.nim is a C-target (server-side) entry point".}

import ssr as frameworkSsr
import ./docs_config

proc renderRoute*(path: string; contentDir = "content"): tuple[status: int, html: string] =
  frameworkSsr.renderRoute(path, contentDir, cfg = bookDocsConfig())

when isMainModule:
  let (status, html) = renderRoute("/")
  echo "SSR smoke: GET / -> ", status, " (", html.len, " bytes)"
