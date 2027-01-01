# Benchmarks

`benchmark/bench_csv.jl` compares `FastCSV.read_matrix` and `FastCSV.write_matrix` against `CSV.jl` (`CSV.File` + `Tables.matrix`, and `CSV.write`) and straightforward pure-Julia baselines (`readlines` + `split` + `parse`, and an `open` + `print` loop) on a synthetic 100,000 × 8 numeric CSV file.

`CSV` and `Tables` live exclusively in the isolated `benchmark/Project.toml` environment so the root package keeps zero external runtime dependencies.

Each warm benchmark runs once to warm up, then five timed iterations are executed with `@timed`. Cold time-to-first-read (`cold_ttfr`) measures the median wall-clock duration of three fresh Julia subprocesses reading the 100,000 × 8 file (including package load and first call).

## Reproducing locally

Omit `--compile=min` when instantiating because `CSV.jl 1.3` uses `llvmcall` during precompilation:

```sh
julia --startup-file=no --project=benchmark -e 'using Pkg; Pkg.develop(path="."); Pkg.instantiate()'
julia --startup-file=no --project=benchmark benchmark/bench_csv.jl --write
```

Passing `--write` refreshes `benchmark/results.csv` with your machine's measured values.

## Measured results

Measured on Android Termux (`aarch64`, Julia 1.13.6, `threads = 2`, Zig 0.17.1, default portable `aarch64-linux-gnu.2.28` build, `CSV.jl 1.3.0`, `Tables.jl 1.14.0`) on a synthetic 100,000 × 8 numeric CSV file (14.456 MiB, saved in `benchmark/results.csv`; `max_abs_diff = 0.0e+00` for every row):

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

## Takeaways

Warm throughput is neck-and-neck with `CSV.jl 1.3.0` (slightly faster at 1 thread, tied at 2 threads, slightly behind on 2-column selection and writing). `FastCSV.jl` stands out on memory efficiency (**2.8×–5.0× less allocation on reads**, and **0.003 MiB vs 64.739 MiB on writes**), cold start (**2.44× faster time-to-first-read**), and footprint (only `Libdl` in `Project.toml`).

Almost all of the 6.109 MiB allocated by full-width `FastCSV.read_matrix` calls is the returned `100,000 × 8` `Matrix{Float64}` itself (6.104 MiB); selecting 2 columns shrinks the allocation to 1.531 MiB. Set `ENV["FASTCSV_ZIG_MCPU"] = "cortex_a76"` (or your host CPU name) before calling `build!(; force = true)` to enable core-specific vectorisation.
