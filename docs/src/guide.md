# User Guide

## Building the native library

`FastCSV.jl` compiles `native/fast_csv.zig` using Zig (0.15 or newer) into `deps/usr/lib/libfast_csv.<dlext>` during `Pkg.build("FastCSV")`. The build script checks `ENV["ZIG"]`, `PATH`, and `~/.zvm/bin/zig` in that order.

```julia
using FastCSV

is_built() || build!()
library_path()
```

To force a rebuild—for example, after upgrading Zig or modifying `native/fast_csv.zig`—pass `force=true`:

```julia
build!(; force = true)
```

On Termux (`aarch64` Android with glibc), `deps/build.jl` automatically adds `-target aarch64-linux-gnu.2.28` so the resulting shared library matches official glibc Julia binaries instead of Android bionic. Set `ENV["FASTCSV_ZIG_MCPU"]` (for instance, `cortex_a76`) if you wish to tune code generation for a specific ARM core. On Linux, macOS, and Windows hosts, Zig compiles natively for the host target.

### Overriding the library path

[`library_path`](@ref) checks the following locations in order:

1. `ENV["FASTCSV_LIB_PATH"]` (when set and non-empty).
2. `ENV["JULIA_TERMUX_FAST_CSV_SO"]` (legacy Termux override, when set and non-empty).
3. The package-local build artefact at `deps/usr/lib/libfast_csv.<dlext>`.
4. `~/.local/lib/libtermux_fast_csv.<dlext>`, only when it exists and the package-local artefact does not.

## Reading numeric tables

[`read_matrix`](@ref) performs a fast shape-counting pass followed by a single exact allocation and streaming fill:

```julia
using FastCSV

mat, names = read_matrix("results.csv")
mat_semi, names_semi = read_matrix("eu.csv"; delim = ';')
mat_raw, default_names = read_matrix("matrix.tsv"; delim = '\t', header = false)
```

If you only need dimensions before deciding how to process a file, call [`csv_shape`](@ref) directly:

```julia
nrows, ncols = csv_shape("large.csv")
```

When named column vectors are more convenient than matrix indexing, [`read_columns`](@ref) returns a `Dict{String, Vector{Float64}}`:

```julia
cols = read_columns("results.csv")
t = cols["time"]
```

## Parsing rules and edge cases

- **Whitespace and line endings:** Both LF (`\n`) and CRLF (`\r\n`) endings are accepted. Leading and trailing spaces or tabs around tokens are stripped, and blank lines are skipped.
- **UTF-8 BOM:** An optional leading UTF-8 byte order mark (`0xEF 0xBB 0xBF`) on the first line is stripped automatically before column counting and header decoding.
- **Headers:** When `header=true` (the default), the first non-blank line defines column names. Matching surrounding double quotes (`"..."`) are removed and doubled quotes (`""`) are unescaped. When `header=false`, synthetic names `["col1", ..., "colN"]` are generated.
- **Missing values:** Empty fields and the tokens `NA`, `NaN`, and `nan` are decoded as IEEE 754 `NaN`.
- **Scientific notation and infinities:** Signed numbers, exponents (`e`/`E`), `Inf`, and `-Inf` are decoded via `std.fmt.parseFloat(f64, ...)`.
- **Quoted numeric cells and embedded delimiters:** `FastCSV.jl` intentionally targets unquoted rectangular numeric files so it can stream with zero heap allocation. Use `CSV.jl` when you need general RFC 4180 quoted strings or mixed column types.

## Error handling

Non-ASCII delimiters raise an `ArgumentError` in Julia before entering native code. Parser and I/O errors throw [`FastCSVError`](@ref) with concrete fields `code::Int32`, `path::String`, and `message::String`:

| Code | Meaning |
|---:|---|
| `-1` | Failed to open or read file (I/O error) |
| `-2` | Empty file or no numeric data rows |
| `-3` | Ragged row or shape mismatch |
| `-4` | Failed to parse numeric field as `Float64` |
| `-5` | Line exceeded the 64 KiB streaming line buffer |
