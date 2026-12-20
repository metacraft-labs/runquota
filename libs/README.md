# RunQuota Libraries

Libraries expose reusable Nim APIs. Application entry points compose libraries
and must stay thin.

## Library dependencies

Consumers do not always put every library on their `--path`. A consumer that
needs only part of RunQuota lists the libraries it uses and the ones those
reach, by hand. A new import from one library into another therefore breaks
that consumer with `cannot open file`, even though every build in this
repository still passes: the root `config.nims` puts all of `libs/` on the
path.

[`library-dependencies.txt`](./library-dependencies.txt) declares each
library's **path set**: every other RunQuota library, and every third-party
package, that must be on `--path` to compile any module of that library on
Linux, macOS or Windows. One row per library in `libraries.txt`:

```
<library> [<runquota library> ...] [| <third-party package> ...]
```

A row is the full set, not the direct imports, because that is what a
consumer copies. Rows are closed: if a row names a library, it also names
everything in that library's row.

`tests/unit/t_library_dependency_closure.nim` enforces it. For every library
and for `--os:linux`, `--os:macosx` and `--os:windows`, it type-checks every
module under the library's `src/` with `nim check --skipParentCfg
--skipProjCfg --skipUserCfg` and only the declared path set on `--path`. An
import that reaches outside fails the test with the library, the platform and
the module that could not be opened.

When you add an import of another library:

- Prefer not to. If the imported module is pure (it needs only the standard
  library), consider moving it into the lower library instead, and leave a
  re-export at the old path.
- Otherwise add the library, and its own path set, to the row, and to every
  row that names the library you changed. The diff of `library-dependencies.txt`
  then shows every consumer path list that needs the same change.
- `runquota_process` must stay within `runquota_process`, `runquota_core`,
  `runquota_host`, `runquota_host_linux`, `runquota_host_macos` and
  `runquota_host_windows`: downstream consumers list exactly these to compile
  the process helpers. The test fails if its row grows beyond them.
