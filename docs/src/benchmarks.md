# Benchmarks

`benchmark/bench_csv.jl` compares `FastCSV.read_matrix` and `FastCSV.write_matrix` against straightforward pure-Julia baselines (`readlines` + `split` + `parse`, and an `open` + `print` loop) on a synthetic 100,000 × 8 numeric CSV file.

Each implementation runs once to warm up, then five timed iterations are executed with `@timed`. The script reports median wall-clock time, median total allocated bytes (converted to MiB), and the maximum absolute difference against the reference result.

## Reproducing locally

```sh
julia --startup-file=no --project=. benchmark/bench_csv.jl --write
```

Passing `--write` refreshes `benchmark/results.csv` with your machine's measured values.

## Measured results

Measured on Android Termux (`aarch64`, Julia 1.13.6, Zig 0.17.1, default portable `aarch64-linux-gnu.2.28` build) on a synthetic 100,000 × 8 numeric CSV file (14.456 MiB, saved in `benchmark/results.csv`):

| Operation | Implementation | Median time | Allocated | Max abs diff |
|---|---|---:|---:|---:|
| Read (8 cols) | `zig_fast_csv_t1` (`threads=1`) | 156.599 ms (2.3× faster) | 6.109 MiB (18.0× less) | `0.0e+00` |
| Read (8 cols) | **`zig_fast_csv_t2` (`threads=2`)** | **74.917 ms (4.9× faster)** | **6.109 MiB (18.0× less)** | `0.0e+00` |
| Read (2 cols) | **`zig_fast_csv_cols2` (`cols=[1,8]`)** | **53.351 ms (6.9× faster)** | **1.531 MiB (72.0× less)** | `0.0e+00` |
| Read (8 cols) | `julia_split_parse` (pure Julia) | 365.760 ms | 110.175 MiB | `0.0e+00` |
| Write (8 cols) | **`zig_fast_csv_write` (`write_matrix`)** | **115.526 ms (4.2× faster)** | **0.003 MiB** | `0.0e+00` |
| Write (8 cols) | `julia_print_loop` (pure Julia) | 483.514 ms | 329.591 MiB | `0.0e+00` |

Almost all of the 6.109 MiB allocated by full-width reads is the returned `100,000 × 8` `Matrix{Float64}` itself (6.104 MiB); selecting 2 columns shrinks the allocation to 1.531 MiB. The native writer allocates only 0.003 MiB (3 KiB) compared with 329.591 MiB for the pure-Julia `print` loop.

Set `ENV["FASTCSV_ZIG_MCPU"] = "cortex_a76"` (or your host CPU name) before calling `build!(; force = true)` to enable core-specific vectorisation.
