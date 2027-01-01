```@meta
CurrentModule = FastCSV
```

# FastCSV.jl

`FastCSV.jl` is a zero-dependency, SIMD-accelerated streaming numeric CSV loader, writer, and out-of-core chunk reader for Julia, backed by a compact native Zig shared library (`native/fast_csv.zig`).

Rather than importing `CSV.jl` and `DataFrames.jl` for rectangular numeric tables, `FastCSV.jl` uses `@Vector(16, u8)` newline scanning, zero-copy POSIX `mmap` with optional multithreaded chunk parsing, 32-row column-major cache tiling, and ISO C89 `FILE` fallback (including Windows) to work directly with `Matrix{Float64}`, `Matrix{Float32}`, and `Matrix{Int64}` arrays.

## Key features

- **Stdlib-only runtime dependencies:** `Project.toml` depends only on `Downloads`, `Libdl`, and `SHA`.
- **Prebuilt cross-compiled releases:** Automatically downloads SHA-256-verified release binaries when Zig is not installed locally (Linux `x86_64`/`aarch64`, macOS `arm64`/`x86_64`, Windows `x86_64`).
- **Out-of-core streaming:** [`eachchunk`](@ref) streams multi-gigabyte CSVs in fixed-size column-major batches via [`CSVChunks`](@ref).
- **SIMD + `mmap` + multithreading:** Fast newline scanning, zero-copy reads on POSIX hosts, 32-row cache tiling, and lock-free multi-threaded parsing (`threads = 1..8`).
- **Typed reads, column selection, and fast writer:** Supports `Float64`, `Float32`, `Int64`, column subsets/reordering, and [`write_matrix`](@ref) (`0.003 MiB` allocated for 100k × 8 floats).

## Documentation map

- [User Guide](guide.md) — build/prebuilt configuration, `eachchunk`, typed reads, column selection, writing, and error codes.
- [Benchmarks](benchmarks.md) — reproducible 100,000 × 8 numeric CSV comparison against `CSV.jl 1.3.0` and pure Julia.
- [Internals & C ABI](internals.md) — SIMD/mmap tiling, chunk reader state, and `native/fast_csv.h`.
- [API Reference](api.md) — complete docstrings for all exported functions and types.
