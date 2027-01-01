# Benchmarks

`benchmark/bench_csv.jl` compares `FastCSV.read_matrix` against a straightforward pure-Julia loader built on `readlines`, `split`, and `parse(Float64, ...)` on a synthetic 100,000 × 8 numeric CSV file.

Each loader runs once to warm up, then five timed iterations are executed with `@timed`. The script reports median wall-clock time, median total allocated bytes (converted to MiB), and the maximum absolute difference between the two resulting matrices.

## Reproducing locally

```sh
julia --startup-file=no --project=. benchmark/bench_csv.jl --write
```

Passing `--write` refreshes `benchmark/results.csv` with your machine's measured values.

## Measured results

Measured on Android Termux (`aarch64`, Julia 1.13.6, Zig 0.17.1, default portable `aarch64-linux-gnu.2.28` build) on a synthetic 100,000 × 8 numeric CSV file (14.456 MiB, saved in `benchmark/results.csv`):

| Loader | Median time | Allocated | Max abs diff |
|---|---:|---:|---:|
| **`zig_fast_csv` (`FastCSV.read_matrix`)** | **199.114 ms (2.49× faster)** | **6.110 MiB (18.0× less)** | `0.0e+00` |
| `julia_split_parse` (pure Julia) | 496.021 ms | 110.175 MiB | `0.0e+00` |

Most of the 6.110 MiB allocated by `FastCSV.read_matrix` is the returned `100,000 × 8` `Matrix{Float64}` itself (6.104 MiB). Set `ENV["FASTCSV_ZIG_MCPU"] = "cortex_a76"` (or your host CPU name) before calling `build!(; force = true)` to enable core-specific vectorisation.
