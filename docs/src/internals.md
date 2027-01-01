# Internals & C ABI

`FastCSV.jl` separates portable SIMD numeric parsing and buffered writing (`native/fast_csv.zig`) from Julia memory ownership and error reporting (`src/FastCSV.jl`).

## SIMD scanning, `mmap`, and multithreading

- **Byte scanning:** `findByteSimd` inspects 16 bytes at a time using Zig `@Vector(16, u8)` (lowering to NEON on `aarch64` and SSE2/AVX2 on `x86_64`), with a scalar tail for remaining bytes.
- **Zero-copy POSIX `mmap`:** On Linux, Termux glibc, and macOS, files are mapped read-only via `open` + `lseek(..., SEEK_END)` + `mmap(PROT_READ, MAP_PRIVATE)`. If `lseek` or `mmap` fails (or on Windows), the library falls back seamlessly to ISO C89 `fopen`/`fread`/`ferror`/`fclose` streaming.
- **Lock-free chunk parallelism:** When `threads > 1` on a mapped file larger than 256 KiB, the data slice is split strictly on newline boundaries into up to 8 disjoint chunks. A parallel count pass computes exact row offsets; a parallel parse pass then writes directly into disjoint row ranges of the column-major output buffer with zero mutexes and zero heap allocations.
- **Line buffer limit:** Lines exceeding 65,536 bytes return `-5` consistently on both the `mmap` and `FILE` fallback paths.

## C ABI contract

The public C header is maintained at `native/fast_csv.h`:

- `fast_csv_shape` — inspect `(nrows, ncols)` with quote-aware header counting.
- `fast_csv_read_f64` — backwards-compatible v0.1 full-matrix `Float64` reader.
- `fast_csv_read_f64_ex`, `fast_csv_read_f32_ex`, `fast_csv_read_i64_ex` — extended readers accepting optional 0-based `sel_cols` (`n_sel == 0` reads all columns) and `threads`.
- `fast_csv_write_f64`, `fast_csv_write_f32`, `fast_csv_write_i64` — 64 KiB buffered streaming writers with 32-row column-major cache tiling and optional `header_line`.
- `fast_csv_chunk_open`, `fast_csv_chunk_read_f64`, `fast_csv_chunk_read_f32`, `fast_csv_chunk_read_i64`, `fast_csv_chunk_close` — out-of-core streaming chunk reader API using a heap-allocated `ChunkReader` with pending first-line preservation for headerless files.
- `fast_csv_table_inspect`, `fast_csv_table_read`, `fast_csv_table_write` — mixed-column / UTF-8 string table API using single-line RFC 4180 quoting (`0 = auto`, `1 = Float64`, `2 = Float32`, `3 = Int64`, `4 = String`). String columns pack unescaped UTF-8 bytes contiguously with `nrows + 1` `Int64` byte offsets, keeping native code free of Julia object allocations.
