```@meta
CurrentModule = FastCSV
```

# FastCSV.jl

`FastCSV.jl` is a zero-dependency, SIMD-accelerated streaming CSV loader, writer, out-of-core chunk reader, and mixed-column table reader/writer for Julia, backed by a compact native Zig shared library (`native/fast_csv.zig`).

It supports `Float64`, `Float32`, `Int64`, and UTF-8 `String` (single-line RFC 4180 quoting) with only Julia standard libraries (`Downloads`, `Libdl`, `SHA`) in `Project.toml`.

## Key features

- **Stdlib-only runtime dependencies:** `Downloads`, `Libdl`, and `SHA` only.
- **Prebuilt cross-compiled releases:** Automatically downloads SHA-256-verified release binaries when Zig is not installed locally (Linux `x86_64`/`aarch64`, macOS `arm64`/`x86_64`, Windows `x86_64`).
- **Mixed-type tables & strings:** [`read_table`](@ref) and [`write_table`](@ref) auto-infer `Int64`, `Float64`, and UTF-8 `String`, handle single-line RFC 4180 quoting, and return `NamedTuple` column tables with zero `Tables.jl` dependency.
- **Out-of-core streaming:** [`eachchunk`](@ref) streams multi-gigabyte numeric CSVs in fixed-size column-major batches via [`CSVChunks`](@ref).
- **SIMD + `mmap` + multithreading:** Fast newline scanning, zero-copy reads on POSIX hosts, 32-row cache tiling, and lock-free multi-threaded numeric parsing (`threads = 1..8`).

## Documentation map

- [User Guide](guide.md) — build/prebuilt configuration, `read_table`/`write_table`, `eachchunk`, typed reads, column selection, and error codes.
- [Benchmarks](benchmarks.md) — reproducible 100,000-row numeric and mixed-table comparisons against `CSV.jl 1.3.0`.
- [Internals & C ABI](internals.md) — SIMD/mmap tiling, packed-string table ABI, chunk reader state, and `native/fast_csv.h`.
- [API Reference](api.md) — complete docstrings for all exported functions and types.
