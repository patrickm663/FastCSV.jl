# FastCSV.jl

A zero-dependency streaming numeric CSV loader for Julia, backed by a compact native Zig shared library (`native/fast_csv.zig`).

`FastCSV.jl` parses rectangular numeric CSV/TSV files straight into a pre-allocated, column-major `Matrix{Float64}` without loading `CSV.jl` or `DataFrames.jl`. It keeps both time-to-first-read and GC allocation overhead small on mobile environments such as Android Termux as well as on Linux, macOS, and Windows.

## Installation and build

`FastCSV.jl` requires **Julia 1.10+** and **Zig 0.15+** to build its native shared library (verified with Zig 0.17.1 on Julia 1.13.6).

```julia
using Pkg
Pkg.develop(path = "/path/to/FastCSV.jl")
Pkg.build("FastCSV")
```

To force a rebuild at runtime, call `FastCSV.build!(; force = true)`.

On Termux (`aarch64` Android with glibc), `deps/build.jl` automatically passes `-target aarch64-linux-gnu.2.28` so the compiled library links against glibc rather than Android bionic. Set `FASTCSV_ZIG_MCPU` (for example, `cortex_a76`) to optimise for a specific ARM core.

## Quick start

```julia
using FastCSV

# Read header and numeric data directly into a Matrix{Float64}
mat, names = read_matrix("measurements.csv")

# Custom delimiter and headerless files
mat_tsv, col_names = read_matrix("table.tsv"; delim = '\t', header = false)

# Inspect dimensions without allocating the matrix
nrows, ncols = csv_shape("measurements.csv")

# Return column-name dictionary
cols = read_columns("measurements.csv")
```

## Features and limits

- **Zero external runtime dependencies** (`Libdl` stdlib only).
- **Portable ISO C89 streaming I/O** (`fopen`/`fread`/`ferror`/`fclose`) with a 64 KiB line buffer.
- **Handles common edge cases:** CRLF line endings, blank lines, leading/trailing whitespace, optional UTF-8 BOM, quoted header names, scientific notation, `Inf`/`-Inf`, and missing tokens (`NA`, `NaN`, `nan`, empty fields → `NaN`).
- **Typed errors:** Throws `FastCSVError` with explicit status codes (`-1` I/O, `-2` empty/no data rows, `-3` ragged row or shape mismatch, `-4` numeric parse failure, `-5` line exceeds 64 KiB). Non-ASCII delimiters raise `ArgumentError`.
- **Scope:** Designed for unquoted numeric matrices. Use `CSV.jl` for quoted numeric fields, embedded delimiters, or heterogeneous column types.

## Benchmarks

Measured on Android Termux (`aarch64`, Julia 1.13.6, Zig 0.17.1, portable `aarch64-linux-gnu.2.28` build) on a synthetic 100,000 × 8 numeric CSV (14.456 MiB, [benchmark/results.csv](benchmark/results.csv)):

| Loader | Median time | Allocated | Max abs diff |
|---|---:|---:|---:|
| **`zig_fast_csv` (`FastCSV.read_matrix`)** | **199.114 ms (2.49× faster)** | **6.110 MiB (18.0× less)** | `0.0e+00` |
| `julia_split_parse` (pure Julia) | 496.021 ms | 110.175 MiB | `0.0e+00` |

Reproduce with:

```sh
julia --startup-file=no --project=. benchmark/bench_csv.jl --write
```

## Development

```sh
# Build native library
./deps/build.sh

# Run full test suite (ReTestItems + Aqua)
julia --startup-file=no --project=. -e 'using Pkg; Pkg.test()'

# Build Documenter.jl documentation locally
julia --startup-file=no --project=docs docs/make.jl
```

## Licence

Released under the [MIT License](LICENSE).
