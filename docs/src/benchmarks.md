# Benchmarks

`benchmark/bench_csv.jl` compares `FastCSV.read_matrix` and `FastCSV.write_matrix` against `CSV.jl` (`CSV.File` + `Tables.matrix`, and `CSV.write`) and straightforward pure-Julia baselines on a synthetic 100,000 × 8 numeric CSV file.

`CSV` and `Tables` live exclusively in the isolated `benchmark/Project.toml` environment so the root package keeps zero third-party runtime dependencies.

## Reproducing locally

Omit `--compile=min` when instantiating because `CSV.jl 1.3` uses `llvmcall` during precompilation:

```sh
julia --startup-file=no --project=benchmark -e 'using Pkg; Pkg.develop(path="."); Pkg.instantiate()'
julia --startup-file=no --project=benchmark benchmark/bench_csv.jl --write
```

## Measured results (v0.3.0)

Measured on Android Termux (`aarch64`, Julia 1.13.6, `threads = 2`, Zig 0.17.1, portable `aarch64-linux-gnu.2.28` build, `CSV.jl 1.3.0`, `Tables.jl 1.14.0`) on a synthetic 100,000 × 8 numeric CSV (14.456 MiB, saved in `benchmark/results.csv`; `max_abs_diff = 0.0e+00` for every row):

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

## Takeaways

On warm reads, `CSV.jl 1.3.0` is slightly faster on this host (notably at 2 threads and 2-column selection). `FastCSV.jl` v0.3 stands out on memory efficiency (**2.8×–5.0× less allocation on reads**, **0.003 MiB vs 64.739 MiB on writes**), cold start (**2.81× faster time-to-first-read**, with `Downloads` and `SHA` loaded lazily inside `download_prebuilt!`), out-of-core [`eachchunk`](@ref) streaming, and zero third-party runtime dependencies.
