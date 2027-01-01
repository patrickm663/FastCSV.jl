# Benchmarks

`benchmark/bench_csv.jl` compares `FastCSV.jl` against `CSV.jl 1.3.0` (`Tables.jl 1.14.0`) and straightforward pure-Julia baselines on both a synthetic 100,000 × 8 numeric CSV (`14.456 MiB`) and a 100,000 × 4 mixed table (`id::Int64, cat::String, label::String, val::Float64`, `3.972 MiB`).

## Reproducing locally

Omit `--compile=min` when instantiating because `CSV.jl 1.3` uses `llvmcall` during precompilation:

```sh
julia --startup-file=no --project=benchmark -e 'using Pkg; Pkg.develop(path="."); Pkg.instantiate()'
julia --startup-file=no --project=benchmark benchmark/bench_csv.jl --write
```

## Measured results (v0.4.0)

Measured on Android Termux (`aarch64`, Julia 1.13.6, `threads = 2`, Zig 0.17.1, portable `aarch64-linux-gnu.2.28` build; `benchmark/results.csv`; `max_abs_diff = 0.0e+00` everywhere):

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

### Mixed-type table (100,000 × 4, 3.972 MiB)

| Operation | Implementation | Median time | Allocated |
|---|---|---:|---:|
| Table read | `zig_fast_csv_table` (`read_table` → `Vector{String}`) | 62.217 ms | 12.098 MiB |
| Table read | `csv_jl_file` (`CSV.File`, lazy `InlineStrings`/`PooledArrays`) | **23.411 ms** | **7.550 MiB** |
| Table write | **`zig_fast_csv_write_table` (`write_table`)** | **34.770 ms** | **2.941 MiB** |
| Table write | `csv_jl_write_table` (`CSV.write`) | 39.745 ms | 4.566 MiB |

## Takeaways

- On **numeric reads**, `FastCSV.jl` beats `CSV.jl 1.3.0` at 1 thread (`93.8` vs `106.4 ms`), uses **2.8×–5.0× less allocation**, and starts **2.27× faster** cold.
- On **numeric writes**, `FastCSV.write_matrix` allocates only **0.003 MiB** vs `64.739 MiB` for `CSV.write`.
- On **mixed tables**, `FastCSV.write_table` beats `CSV.write` on both speed (`34.8` vs `39.7 ms`) and allocation (`2.94` vs `4.57 MiB`). `CSV.File` reads mixed strings faster because it uses lazy `InlineStrings`/`PooledArrays`, whereas `FastCSV.read_table` eagerly materialises plain `Vector{String}` columns.
