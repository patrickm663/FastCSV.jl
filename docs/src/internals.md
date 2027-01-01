# Internals & C ABI

`FastCSV.jl` separates portable numeric parsing (`native/fast_csv.zig`) from Julia memory ownership and error reporting (`src/FastCSV.jl`).

## Two-pass streaming design

1. **Shape pass (`fast_csv_shape`):** Streams the file in 64 KiB stack chunks, counts non-blank rows and delimiter-separated columns, verifies that every data row matches the expected column count, and skips an optional header row and leading UTF-8 BOM.
2. **Fill pass (`fast_csv_read_f64`):** Julia allocates a single uninitialised `Matrix{Float64}(undef, nrows, ncols)` and passes its pointer to Zig. Values are parsed token by token and written straight into column-major order (`col * nrows + row`), avoiding intermediate row buffers, strings, or heap allocations inside Zig.

A fixed 64 KiB stack line buffer handles lines that span chunk boundaries. Any line exceeding 65,536 bytes returns status code `-5` cleanly rather than allocating unbounded memory.

## C ABI contract

The public C header is maintained at `native/fast_csv.h`:

```c
int32_t fast_csv_shape(
    const char *path,
    uint8_t delim,
    int32_t has_header,
    int64_t *out_rows,
    int64_t *out_cols
);

int32_t fast_csv_read_f64(
    const char *path,
    uint8_t delim,
    int32_t has_header,
    double *out_buf,
    int64_t nrows,
    int64_t ncols,
    int32_t col_major
);
```

Setting `col_major` to `0` writes row-major order (`row * ncols + col`), allowing C, Python, or Rust callers to reuse the same shared library directly.

## Portability notes

The parser uses strictly ISO C89 `FILE`, `fopen(path, "rb")`, `fread`, `ferror`, and `fclose` declarations rather than POSIX `open`/`read`/`close` or platform-specific Zig standard-library filesystem APIs. This keeps the code resilient across Zig minor versions (0.15–0.17+) and portable across Linux, Termux glibc, macOS, and Windows.
