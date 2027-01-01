# AGENTS.md

Instructions for coding agents working in `FastCSV.jl`.

## Design invariants

- **Zero external runtime dependencies:** `[deps]` in `Project.toml` must stay strictly stdlib-only (`Libdl`). Do not add `CSV.jl`, `DataFrames.jl`, or binary JLL packages without explicit user approval.
- **Portable C ABI & Zig build:** Keep `native/fast_csv.zig` using ISO C `FILE`/`fopen`/`fread`/`ferror`/`fclose` so it compiles across Linux, Termux glibc, macOS, and Windows. Keep `native/fast_csv.h` in sync with the exported symbols and error codes.
- **Clean repository:** Never commit compiled libraries (`deps/usr/`, `*.so`, `*.dylib`, `*.dll`), `Manifest.toml`, `docs/build/`, or `logs/`.

## Build, test, and docs commands

On Termux, hold `termux-wake-lock` / `termux-wake-unlock` around Julia runs and redirect verbose output to `logs/`.

```sh
# Build native shared library (uses Zig from ZIG, PATH, or ~/.zvm/bin/zig)
julia --startup-file=no --compile=min --project=. -e 'using Pkg; Pkg.build()'

# Cold test suite (ReTestItems + Aqua)
julia --startup-file=no --project=. -e 'using Pkg; Pkg.test()'

# Reproducible benchmark (isolated benchmark/Project.toml with CSV.jl)
julia --startup-file=no --project=benchmark -e 'using Pkg; Pkg.develop(path="."); Pkg.instantiate()'
julia --startup-file=no --project=benchmark benchmark/bench_csv.jl --write

# Local Documenter build (remotes disabled outside CI)
julia --startup-file=no --project=docs docs/make.jl
```

## Commits & style

- Use British/South African English in documentation and prose (`normalised`, `optimisation`, `behaviour`, `licence`), preserving exact code identifiers.
- Follow `clean-commits` (`Type(scope): subject`, body lines wrapped at 72 characters).
