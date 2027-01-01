```@meta
CurrentModule = FastCSV
```

# FastCSV.jl

`FastCSV.jl` is a zero-dependency, SIMD-accelerated streaming numeric CSV loader and writer for Julia, backed by a compact native Zig shared library (`native/fast_csv.zig`).

Rather than importing `CSV.jl` and `DataFrames.jl` for rectangular numeric tables, `FastCSV.jl` uses `@Vector(16, u8)` byte scanning, zero-copy POSIX `mmap` with optional multithreaded chunk parsing, and ISO C89 `FILE` fallback (including Windows) to read and write column-major `Matrix{Float64}`, `Matrix{Float32}`, and `Matrix{Int64}` arrays directly.

## Key features

- **Zero external runtime dependencies:** `Project.toml` depends only on the `Libdl` standard library.
- **SIMD + `mmap` + multithreading:** Fast delimiter/newline scanning, zero-copy reads on POSIX hosts, and lock-free multi-threaded parsing (`threads = 1..8`) on mapped files larger than 256 KiB.
- **Typed reads and column selection:** Supports `Float64`, `Float32`, and `Int64`, plus selecting, reordering, or repeating columns by index or header name while skipping numeric parsing for unselected columns.
- **Fast buffered writer:** [`write_matrix`](@ref) streams formatted rows through a 64 KiB stack buffer with minimal Julia allocation (`0.003 MiB` for 100k × 8 floats).
- **Strict, predictable errors:** Every I/O, shape, formatting, numeric parse, and line-length error maps to a typed [`FastCSVError`](@ref) with an explicit integer status code.

## Quick start

```julia
using Pkg
Pkg.add(url = "https://github.com/patrickm663/FastCSV.jl")
Pkg.build("FastCSV")

using FastCSV

mat, names = read_matrix("measurements.csv"; threads = 2)
sub, _ = read_matrix("measurements.csv"; T = Float32, cols = [1, 4])
cols = read_columns("measurements.csv"; cols = ["time", "signal"])
write_matrix("out.csv", mat; header = names)
```

## Documentation map

- [User Guide](guide.md) — build configuration, typed reads, column selection, multithreading, writing, and error codes.
- [Benchmarks](benchmarks.md) — reproducible 100,000 × 8 numeric CSV read/write comparisons against pure Julia.
- [Internals & C ABI](internals.md) — SIMD/mmap architecture, buffer limits, and `native/fast_csv.h`.
- [API Reference](api.md) — complete docstrings for all exported functions and types.
