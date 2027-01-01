# FastCSV.jl

A zero-dependency, SIMD-accelerated streaming numeric CSV loader and writer for Julia, backed by a compact native Zig shared library (`native/fast_csv.zig`, 82 KiB).

`FastCSV.jl` uses `@Vector(16, u8)` byte scanning, zero-copy POSIX `mmap` with optional multithreaded chunk parsing, and ISO C89 `FILE` fallback (including Windows) to read and write rectangular numeric CSV/TSV files straight to/from column-major `Matrix{Float64}`, `Matrix{Float32}`, or `Matrix{Int64}` arrays without loading `CSV.jl` or `DataFrames.jl`.

## Installation and build

`FastCSV.jl` requires **Julia 1.10+** and **Zig 0.15+** to build its native shared library (verified with Zig 0.17.1 on Julia 1.13.6).

```julia
using Pkg
Pkg.add(url = "https://github.com/patrickm663/FastCSV.jl")
Pkg.build("FastCSV")
```

To force a rebuild at runtime, call `FastCSV.build!(; force = true)`.

On Termux (`aarch64` Android with glibc), `deps/build.jl` automatically passes `-target aarch64-linux-gnu.2.28` so the compiled library links against glibc rather than Android bionic. Set `FASTCSV_ZIG_MCPU` (for example, `cortex_a76`) to optimise for a specific ARM core.

## Quick start

```julia
using FastCSV

# Read header and numeric data directly into a Matrix{Float64}
mat, names = read_matrix("measurements.csv")

# Multithreaded mmap read with Float32 output and column selection
sub, sub_names = read_matrix("measurements.csv"; T = Float32, cols = [1, 4], threads = 2)
ids, _ = read_matrix("ids.tsv"; delim = '\t', header = false, T = Int64)

# Inspect dimensions without allocating the matrix
nrows, ncols = csv_shape("measurements.csv")

# Return column-name dictionary
cols = read_columns("measurements.csv"; cols = ["time", "signal"])

# Write matrix with a 64 KiB buffered native writer
write_matrix("out.csv", mat; header = names)
```

## Features and limits

- **Zero external runtime dependencies** (`Libdl` stdlib only).
- **SIMD + `mmap` + multithreading:** `@Vector(16, u8)` delimiter/newline scanning, zero-copy POSIX `mmap` with ISO C89 `FILE` fallback (including Windows), and lock-free multithreaded parsing (`threads = 1..8`) on mapped files > 256 KiB.
- **Typed columns & selection:** Supports `Float64`, `Float32`, and `Int64`, plus selecting, reordering, or repeating columns by index or header name (unselected columns skip numeric parsing).
- **Buffered writer (`write_matrix`):** Handles `Float64` (`NaN`, `Inf`, `-Inf`), `Float32`, `Int64`, custom delimiters, quoted headers, and non-contiguous views/transposes.
- **Handles common edge cases:** CRLF line endings, blank lines, leading/trailing whitespace, optional UTF-8 BOM, quote-aware headers (including embedded delimiters and `""` escapes), scientific notation, and missing tokens (`NA`, `NaN`, `nan`, empty fields → `NaN` for floats).
- **Typed errors:** Throws `FastCSVError` with explicit status codes (`-1` I/O, `-2` empty/no data rows, `-3` ragged row, invalid column index, or shape mismatch, `-4` numeric parse failure, `-5` line exceeds 64 KiB). Non-ASCII delimiters or invalid `cols`/`threads` raise `ArgumentError`.
- **Scope:** Designed for unquoted numeric data cells. Use `CSV.jl` for quoted numeric fields, embedded delimiters in data rows, or heterogeneous column types.

## Benchmarks

Measured on Android Termux (`aarch64`, Julia 1.13.6, `threads = 2`, Zig 0.17.1, portable `aarch64-linux-gnu.2.28` build, `CSV.jl 1.3.0`, `Tables.jl 1.14.0`) on a synthetic 100,000 × 8 numeric CSV (14.456 MiB, [benchmark/results.csv](benchmark/results.csv); `max_abs_diff = 0.0e+00` for all loaders):

| Operation | Implementation | Median time | Allocated |
|---|---|---:|---:|
| Read (8 cols, 1t) | **`zig_fast_csv_t1` (`FastCSV`)** | **92.293 ms** | **6.109 MiB** |
| Read (8 cols, 1t) | `csv_jl_t1` (`CSV.jl 1.3.0`) | 100.945 ms | 17.380 MiB |
| Read (8 cols, 1t) | `julia_split_parse` (pure Julia) | 381.121 ms | 110.175 MiB |
| Read (8 cols, 2t) | `zig_fast_csv_t2` (`FastCSV`) | 70.726 ms | **6.109 MiB** |
| Read (8 cols, 2t) | `csv_jl_t2` (`CSV.jl 1.3.0`) | 70.339 ms | 17.386 MiB |
| Read (2 cols, 1t) | `zig_fast_csv_cols2` (`cols=[1,8]`) | 53.570 ms | **1.531 MiB** |
| Read (2 cols, 1t) | `csv_jl_cols2` (`select=[1,8]`) | **40.759 ms** | 7.632 MiB |
| Write (8 cols) | `zig_fast_csv_write` (`write_matrix`) | 116.825 ms | **0.003 MiB** |
| Write (8 cols) | `csv_jl_write` (`CSV.write`) | **102.926 ms** | 64.739 MiB |
| Write (8 cols) | `julia_print_loop` (pure Julia) | 449.617 ms | 329.591 MiB |
| Cold TTFR (8 cols, 2t) | **`zig_fast_csv` (`FastCSV`)** | **1028.1 ms (2.44× faster)** | — |
| Cold TTFR (8 cols, 2t) | `csv_jl` (`CSV.jl 1.3.0`) | 2510.1 ms | — |

Warm throughput is neck-and-neck with `CSV.jl 1.3.0` (slightly faster at 1 thread, tied at 2 threads, slightly behind on 2-column select and write), while `FastCSV.jl` uses **2.8×–5.0× less allocation on reads**, **0.003 MiB vs 64.7 MiB on writes**, **2.44× faster cold time-to-first-read**, and **zero external runtime dependencies**.

Reproduce with the isolated benchmark environment (omit `--compile=min` because `CSV.jl 1.3` uses `llvmcall` during precompilation):

```sh
julia --startup-file=no --project=benchmark -e 'using Pkg; Pkg.develop(path="."); Pkg.instantiate()'
julia --startup-file=no --project=benchmark benchmark/bench_csv.jl --write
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
