# Offline Go module proxy for mu300-ims-go

This directory holds the five module versions pinned by
`optional/mu300-ims-go/go.mod` and `go.sum`. Each `@v/` directory contains the
original Go module archive (`.zip`), module definition (`.mod`) and version
metadata (`.info`) from the Go module cache. The metadata identifies the
upstream repository, revision and tag. All source files, license texts and
copyright notices remain inside the unmodified archives.

| Upstream | Version | License in archive |
| --- | --- | --- |
| [damonto/ims-go](https://github.com/damonto/ims-go) | v0.1.7 | GPLv3, `LICENSE`, plus notices below |
| [damonto/ts43-go](https://github.com/damonto/ts43-go) | v0.1.6 | GPLv3, `LICENSE` |
| [damonto/wwan-go](https://github.com/damonto/wwan-go) | v0.0.1 | MIT, © 2026 Damon, `LICENSE` |
| [golang.org/x/sys](https://go.googlesource.com/sys) | v0.50.0 | BSD-3-Clause, The Go Authors, `LICENSE` and `PATENTS` |
| [golang.org/x/text](https://go.googlesource.com/text) | v0.44.0 | BSD-3-Clause, The Go Authors, `LICENSE` and `PATENTS` |

The ims-go archive also includes gVisor code under Apache-2.0
(`ipsec/transport/netstack/LICENSE`) and portions of OpenCORE AMR and VisualOn
AMR-WB under Apache-2.0 (`ims/voice/codec/amr/LICENSE-APACHE-2.0` and
`ims/voice/codec/amr/NOTICE.md`). Preserve these notices with redistributions.

From `optional/mu300-ims-go/`, run `python build.py --test` for host tests or
`python build.py` to rebuild the bundled Linux ARM64 binary. The script selects this
directory as the sole Go module proxy. The Go toolchain is installed separately.
Only the build host needs this directory.

When updating dependencies, copy only the matching `.zip`, `.mod` and `.info`
files from `GOMODCACHE/cache/download/<module>/@v/`, update the table and run
both commands with a fresh empty `GOMODCACHE`. Go verifies the module content
and definitions against `go.sum` as it fills the cache.
