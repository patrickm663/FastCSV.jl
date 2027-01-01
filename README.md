# FastCSV.jl

A zero-dependency, SIMD-accelerated streaming numeric CSV loader, writer, and out-of-core chunk reader for Julia, backed by a compact native Zig shared library (`native/fast_csv.zig`).

`FastCSV.jl` uses `@Vector(16, u8)` newline scanning, zero-copy POSIX `mmap` with optional multithreaded chunk parsing, 32-row column-major cache tiling, and ISO C89 `FILE` fallback (including Windows). It supports `Float64`, `Float32`, and `Int64` arrays with only Julia standard libraries (`Downloads`, `Libdl`, `SHA`) in `Project.toml`.

## Installation and build

```julia
using Pkg
Pkg.add(url = "https://github.com/patrickm663/FastCSV.jl")
Pkg.build("FastCSV")
```

- When **Zig 0.15+** is installed locally, `deps/build.jl` compiles `native/fast_csv.zig` directly (automatically passing `-target aarch64-linux-gnu.2.28` on Termux glibc; set `FASTCSV_ZIG_MCPU=cortex_a76` to tune for a specific ARM core).
- When Zig is **not** installed locally, `deps/build.jl` downloads the SHA-256-verified prebuilt cross-compiled binary from GitHub Releases (Linux `x86_64`/`aarch64`, macOS `arm64`/`x86_64`, Windows `x86_64`). Call `build!(; force = true, from_source = true)` or `download_prebuilt!()` to override.

## Quick start

```julia
using FastCSV

# Full read into a column-major Matrix{Float64}
mat, names = read_matrix("measurements.csv")

# Multithreaded mmap read with Float32 output and column selection
sub, sub_names = read_matrix("measurements.csv"; T = Float32, cols = [1, 4], threads = 2)
ids, _ = read_matrix("ids.tsv"; delim = '\t', header = false, T = Int64)

# Out-of-core streaming for huge files on limited RAM
total = eachchunk("huge.csv"; chunk_rows = 50_000) do chunks
    acc = 0.0
    for (batch, _) in chunks
        acc += sum(batch)
    end
    acc
end

# Inspect dimensions without allocating the matrix
nrows, ncols = csv_shape("measurements.csv")

# Return column-name dictionary
cols = read_columns("measurements.csv"; cols = ["time", "signal"])

# Write matrix with a 64 KiB buffered native writer
write_matrix("out.csv", mat; header = names)
```

## Features and limits

- **Stdlib-only runtime dependencies:** `Downloads`, `Libdl`, and `SHA` only.
- **Out-of-core chunking (`eachchunk`):** Fixed-memory streaming iterator with deterministic `close` / do-block cleanup.
- **SIMD + `mmap` + multithreading:** `@Vector(16, u8)` newline scanning, zero-copy POSIX `mmap` with ISO C89 `FILE` fallback (including Windows), 32-row column-major cache tiling, and lock-free multithreaded parsing (`threads = 1..8`) on mapped files > 256 KiB.
- **Typed columns & selection:** Supports `Float64`, `Float32`, and `Int64`, plus selecting, reordering, or repeating columns by index or header name (unselected columns skip numeric parsing).
- **Buffered writer (`write_matrix`):** Handles `Float64` (`NaN`, `Inf`, `-Inf`), `Float32`, `Int64`, custom delimiters, quoted headers, and non-contiguous views/transposes.
- **Scope:** Designed for unquoted numeric data cells. Use `CSV.jl` for quoted numeric fields, embedded delimiters in data rows, or heterogeneous column types.

## Benchmarks

Measured on Android Termux (`aarch64`, Julia 1.13.6, `threads = 2`, Zig 0.17.1, portable `aarch64-linux-gnu.2.28` build, `CSV.jl 1.3.0`, `Tables.jl 1.14.0`) on a synthetic 100,000 × 8 numeric CSV (14.456 MiB, [benchmark/results.csv](benchmark/results.csv); `max_abs_diff = 0.0e+00` for all loaders):

| Operation | Implementation | Median time | Allocated |
|---|---|---:|---:|
| Read (8 cols, 1t) | `zig_fast_csv_t1` (`FastCSV`) | 124.755 ms | **6.109 MiB** |
| Read (8 cols, 1t) | `csv_jl_t1` (`CSV.jl 1.3.0`) | **102.989 ms** | 17.380 MiB |
| Read (8 cols, 1t) | `julia_split_parse` (pure Julia) | 383.300 ms | 110.175 MiB |
| Read (8 cols, 2t) | `zig_fast_csv_t2` (`FastCSV`) | 101.665 ms | **6.109 MiB** |
| Read (8 cols, 2t) | `csv_jl_t2` (`CSV.jl 1.3.0`) | **74.652 ms** | 17.386 MiB |
| Read (2 cols, 1t) | `zig_fast_csv_cols2` (`cols=[1,8]`) | 67.599 ms | **1.531 MiB** |
| Read (2 cols, 1t) | `csv_jl_cols2` (`select=[1,8]`) | **45.405 ms** | 7.632 MiB |
| Write (8 cols) | `zig_fast_csv_write` (`write_matrix`) | 131.534 ms | **0.003 MiB** |
| Write (8 cols) | `csv_jl_write` (`CSV.write`) | **116.815 ms** | 64.739 MiB |
| Write (8 cols) | `julia_print_loop` (pure Julia) | 382.070 ms | 329.591 MiB |
| Cold TTFR (8 cols, 2t) | **`zig_fast_csv` (`FastCSV`)** | **1548.6 ms (2.81× faster)** | — |
| Cold TTFR (8 cols, 2t) | `csv_jl` (`CSV.jl 1.3.0`) | 4344.2 ms | — |

On warm reads, `CSV.jl 1.3.0` is slightly faster on this host (especially at 2 threads and 2-column select), while `FastCSV.jl` uses **2.8×–5.0× less allocation on reads**, **0.003 MiB vs 64.7 MiB on writes**, **2.81× faster cold time-to-first-read** (with `Downloads` and `SHA` loaded lazily only during `download_prebuilt!`), out-of-core `eachchunk` streaming, and zero third-party runtime dependencies.

Reproduce with the isolated benchmark environment (omit `--compile=min` because `CSV.jl 1.3` uses `llvmcall` during precompilation):

```sh
julia --startup-file=no --project=benchmark -e 'using Pkg; Pkg.develop(path="."); Pkg.instantiate()'
julia --startup-file=no --project=benchmark benchmark/bench_csv.jl --write
```

## Development

```sh
./deps/build.sh
julia --startup-file=no --project=. -e 'using Pkg; Pkg.test()'
julia --startup-file=no --project=docs docs/make.jl
```

## Licence

Released under the [MIT License](LICENSE).
