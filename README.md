# FastCSV.jl

A zero-dependency, SIMD-accelerated streaming CSV loader, writer, out-of-core chunk reader, and mixed-column table reader/writer for Julia, backed by a compact native Zig shared library (`native/fast_csv.zig`, 106 KiB).

`FastCSV.jl` uses `@Vector(16, u8)` newline scanning, zero-copy POSIX `mmap` with optional multithreaded chunk parsing, 32-row column-major cache tiling, and ISO C89 `FILE` fallback (including Windows). It supports `Float64`, `Float32`, `Int64`, and UTF-8 `String` (single-line RFC 4180 quoting) with only Julia standard libraries (`Downloads`, `Libdl`, `SHA`) in `Project.toml`.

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

# Numeric matrix fast path
mat, names = read_matrix("measurements.csv")
sub, _ = read_matrix("measurements.csv"; T = Float32, cols = [1, 4], threads = 2)
ids, _ = read_matrix("ids.tsv"; delim = '\t', header = false, T = Int64)

# Mixed-type table (auto-infers Int64, Float64, String; RFC 4180 quotes)
tbl = read_table("records.csv")
sub_tbl = read_table("records.csv"; cols = ["id", "name"], types = Dict("id" => Int64))
write_table("out_records.csv", tbl)

# String matrix / columns
smat, snames = read_matrix("records.csv"; T = String)

# Out-of-core streaming for huge numeric files on limited RAM
total = eachchunk("huge.csv"; chunk_rows = 50_000) do chunks
    acc = 0.0
    for (batch, _) in chunks
        acc += sum(batch)
    end
    acc
end

# Write numeric matrix with a 64 KiB buffered native writer
write_matrix("out.csv", mat; header = names)
```

## Features and limits

- **Stdlib-only runtime dependencies:** `Downloads`, `Libdl`, and `SHA` only.
- **Mixed tables & UTF-8 strings (`read_table`, `write_table`, `T = String`):** Auto-infers `Int64`, `Float64`, and `String`, handles late type promotion, preserves leading/trailing whitespace when quoted, escapes `""`, disambiguates duplicate headers, and returns a `NamedTuple` of typed vectors (`Tables.jl`-compatible column table with zero `Tables.jl` dependency).
- **Out-of-core chunking (`eachchunk`):** Fixed-memory numeric streaming iterator with deterministic `close` / do-block cleanup.
- **SIMD + `mmap` + multithreading:** `@Vector(16, u8)` newline scanning, zero-copy POSIX `mmap` with ISO C89 `FILE` fallback (including Windows), 32-row column-major cache tiling, and lock-free multithreaded numeric parsing (`threads = 1..8`) on mapped files > 256 KiB.
- **Scope:** Single-line RFC 4180 quoting (embedded newlines inside quoted fields are not supported).

## Benchmarks

Measured on Android Termux (`aarch64`, Julia 1.13.6, `threads = 2`, Zig 0.17.1, portable `aarch64-linux-gnu.2.28` build, `CSV.jl 1.3.0`, `Tables.jl 1.14.0`; [benchmark/results.csv](benchmark/results.csv); `max_abs_diff = 0.0e+00` everywhere):

### Numeric CSV (100,000 × 8, 14.456 MiB)

| Operation | Implementation | Median time | Allocated |
|---|---|---:|---:|
| Read (8 cols, 1t) | **`zig_fast_csv_t1` (`FastCSV`)** | **93.798 ms** | **6.109 MiB** |
| Read (8 cols, 1t) | `csv_jl_t1` (`CSV.jl 1.3.0`) | 106.385 ms | 17.380 MiB |
| Read (8 cols, 1t) | `julia_split_parse` (pure Julia) | 433.722 ms | 110.175 MiB |
| Read (8 cols, 2t) | `zig_fast_csv_t2` (`FastCSV`) | 69.142 ms | **6.109 MiB** |
| Read (8 cols, 2t) | `csv_jl_t2` (`CSV.jl 1.3.0`) | **59.119 ms** | 17.386 MiB |
| Read (2 cols, 1t) | `zig_fast_csv_cols2` (`cols=[1,8]`) | 56.820 ms | **1.531 MiB** |
| Read (2 cols, 1t) | `csv_jl_cols2` (`select=[1,8]`) | **42.634 ms** | 7.632 MiB |
| Write (8 cols) | `zig_fast_csv_write` (`write_matrix`) | 122.505 ms | **0.003 MiB** |
| Write (8 cols) | `csv_jl_write` (`CSV.write`) | **104.995 ms** | 64.739 MiB |
| Write (8 cols) | `julia_print_loop` (pure Julia) | 470.906 ms | 329.591 MiB |
| Cold TTFR (8 cols, 2t) | **`zig_fast_csv` (`FastCSV`)** | **1534.7 ms (2.27× faster)** | — |
| Cold TTFR (8 cols, 2t) | `csv_jl` (`CSV.jl 1.3.0`) | 3489.2 ms | — |

### Mixed-type table (100,000 × 4: `Int64, String, String, Float64`, 3.972 MiB)

| Operation | Implementation | Median time | Allocated |
|---|---|---:|---:|
| Table read | `zig_fast_csv_table` (`read_table` → `Vector{String}`) | 62.217 ms | 12.098 MiB |
| Table read | `csv_jl_file` (`CSV.File`, lazy `InlineStrings`/`PooledArrays`) | **23.411 ms** | **7.550 MiB** |
| Table write | **`zig_fast_csv_write_table` (`write_table`)** | **34.770 ms** | **2.941 MiB** |
| Table write | `csv_jl_write_table` (`CSV.write`) | 39.745 ms | 4.566 MiB |

`FastCSV.write_table` beats `CSV.write` on both speed and allocation. On mixed-table reads, `FastCSV.read_table` eagerly materialises plain `Vector{String}` columns in Julia, whereas `CSV.File` keeps compact lazy `InlineStrings`/`PooledArrays` representations.

Reproduce with:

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
