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

[`read_matrix`](@ref) performs a SIMD shape-counting pass followed by a single exact allocation and streaming or `mmap`-backed fill:

```julia
using FastCSV

mat, names = read_matrix("results.csv")
mat_semi, names_semi = read_matrix("eu.csv"; delim = ';')
mat_raw, default_names = read_matrix("matrix.tsv"; delim = '\t', header = false)
```

### Typed reads, column selection, and multithreading

Pass `T` (`Float64`, `Float32`, or `Int64`), `cols` (1-based indices or header names), and `threads` (`1..8` on POSIX `mmap` files larger than 256 KiB):

```julia
f32, _ = read_matrix("wide.csv"; T = Float32, cols = [1, 8], threads = 2)
ids, _ = read_matrix("wide.csv"; T = Int64, cols = ["id", "flag"])
cols = read_columns("wide.csv"; cols = ["time", "signal"], threads = 2)
```

Unselected columns are skipped without numeric parsing, so files containing non-numeric columns can still be read cleanly when only numeric columns are selected.

## Mixed-type tables and strings (`read_table`, `write_table`)

For CSV files mixing integers, floats, and UTF-8 strings (including single-line RFC 4180 quoted fields, embedded delimiters, `""` escapes, and preserved whitespace inside quotes), use [`read_table`](@ref) and [`write_table`](@ref):

```julia
tbl = read_table("records.csv")                         # auto-inferred NamedTuple
sub = read_table("records.csv"; cols = ["id", "name"], types = Dict("id" => Int64))
write_table("out_records.csv", tbl)

# All-string matrix or column dictionary
smat, snames = read_matrix("records.csv"; T = String)
scols = read_columns("records.csv"; T = String, cols = ["name"])
```

Type inference promotes cleanly in one native pass (`Int64` → `Float64` → `String`, with all-empty columns resolving to `Float64` filled with `NaN`). Duplicate header names are disambiguated (`name`, `name_2`, ...). `write_table` automatically quotes strings containing the delimiter, quotes, line breaks, or leading/trailing spaces so round-trips remain lossless.

## Out-of-core streaming (`eachchunk`)

For files larger than available RAM, [`eachchunk`](@ref) streams fixed-size column-major batches without mapping or allocating the whole file:

```julia
total = eachchunk("huge.csv"; chunk_rows = 50_000, cols = [1, 4]) do chunks
    acc = 0.0
    for (batch, names) in chunks
        acc += sum(batch)
    end
    acc
end
```

The final batch is automatically sliced to the remaining row count. Always prefer the do-block form (or call `close(chunks)`) so the underlying file descriptor is released deterministically.

## Writing numeric tables

[`write_matrix`](@ref) streams `Float64`, `Float32`, or `Int64` matrices through a 64 KiB native buffer:

```julia
write_matrix("out.csv", mat; header = names)
write_matrix("transposed.tsv", mat'; delim = '\t')
```

Non-finite floating-point values are written as `NaN`, `Inf`, and `-Inf` so they round-trip cleanly through [`read_matrix`](@ref). Header names containing the delimiter, quotes, or line breaks are RFC 4180 quoted automatically. Non-contiguous views and transposes are copied to a contiguous column-major buffer before calling native code.

## Parsing rules and edge cases

- **Whitespace and line endings:** Both LF (`\n`) and CRLF (`\r\n`) endings are accepted. Leading and trailing spaces or tabs around tokens are stripped, and blank lines are skipped.
- **UTF-8 BOM:** An optional leading UTF-8 byte order mark (`0xEF 0xBB 0xBF`) on the first line is stripped automatically before column counting and header decoding.
- **Headers:** When `header=true` (the default), the first non-blank line defines column names with quote-aware splitting (embedded delimiters and `""` escapes are handled). When `header=false`, synthetic names `["col1", ..., "colN"]` are generated.
- **Missing values:** For floating-point types, empty fields and the tokens `NA`, `NaN`, and `nan` are decoded as IEEE 754 `NaN`. For `Int64`, empty or non-integer tokens raise `FastCSVError(-4)`.
- **Scientific notation and infinities:** Signed numbers, exponents (`e`/`E`), `Inf`, and `-Inf` are decoded via `std.fmt.parseFloat(T, ...)`.
- **Quoted data cells:** `FastCSV.jl` targets unquoted rectangular numeric data cells so it can scan and parse with zero heap allocation. Use `CSV.jl` for quoted numeric cells or mixed column types.

## Error handling

Non-ASCII delimiters and invalid `cols`, `threads`, or `header` lengths raise `ArgumentError` before entering native code. Parser and I/O errors throw [`FastCSVError`](@ref) with concrete fields `code::Int32`, `path::String`, and `message::String`:

| Code | Meaning |
|---:|---|
| `-1` | Failed to open, read, or write file (I/O error) |
| `-2` | Empty file or no numeric data rows |
| `-3` | Ragged row, invalid column index, or shape mismatch |
| `-4` | Failed to parse numeric field as requested type |
| `-5` | Line exceeded the 64 KiB streaming line buffer |
