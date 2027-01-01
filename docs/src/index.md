```@meta
CurrentModule = FastCSV
```

# FastCSV.jl

`FastCSV.jl` is a zero-dependency streaming numeric CSV loader for Julia, backed by a compact native Zig shared library (`native/fast_csv.zig`).

Rather than importing `CSV.jl` and `DataFrames.jl` for straightforward rectangular numeric tables, `FastCSV.jl` exposes a minimal, deterministic API that streams delimited rows straight into a pre-allocated, column-major `Matrix{Float64}`. That design keeps both time-to-first-read and garbage-collector pressure low, which is particularly valuable on memory-constrained mobile devices such as Android Termux as well as in automated CI scripts and scientific computing workflows.

## Key features

- **Zero external runtime dependencies:** `Project.toml` depends only on the `Libdl` standard library.
- **Direct column-major parsing:** Values are written directly into `Matrix{Float64}` memory without allocating intermediate `Vector{SubString}` arrays or row tuples.
- **Portable native build:** `native/fast_csv.zig` uses standard ISO C89 `FILE` I/O (`fopen`, `fread`, `ferror`, `fclose`) and compiles cleanly across Linux, Termux glibc, macOS, and Windows via `Pkg.build("FastCSV")`.
- **Strict, predictable errors:** Every I/O, shape, formatting, numeric parse, and line-length error maps to a typed [`FastCSVError`](@ref) with an explicit integer status code.
- **Exact IEEE 754 decoding:** Numeric parsing delegates to `std.fmt.parseFloat(f64, ...)`, matching `Base.parse(Float64, ...)` bit-for-bit across tested inputs.

## Quick start

```julia
using Pkg
Pkg.develop(path = "/path/to/FastCSV.jl")
Pkg.build("FastCSV")

using FastCSV

mat, names = read_matrix("measurements.csv")
cols = read_columns("measurements.csv")
nrows, ncols = csv_shape("measurements.csv")
```

## Documentation map

- [User Guide](guide.md) — delimiters, headers, missing values, error handling, and build configuration.
- [Benchmarks](benchmarks.md) — reproducible 100,000 × 8 numeric CSV comparison against pure Julia.
- [Internals & C ABI](internals.md) — architecture, streaming buffer limits, and `native/fast_csv.h`.
- [API Reference](api.md) — complete docstrings for all exported functions and types.
