#ifndef FAST_CSV_H
#define FAST_CSV_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/*
 * Status codes returned by fast_csv_shape and fast_csv_read_f64:
 *   0  Success
 *  -1  Failed to open or read file (I/O error)
 *  -2  Empty file or no numeric data rows
 *  -3  Ragged row or shape mismatch against nrows/ncols
 *  -4  Failed to parse numeric field as IEEE 754 Float64
 *  -5  Line exceeded the 65536-byte streaming line buffer
 */

/**
 * Inspect a delimited numeric text file and write its data shape.
 *
 * Blank lines and an optional leading UTF-8 BOM are ignored. When
 * has_header is non-zero, the first non-blank line defines the column
 * count and is excluded from *out_rows.
 */
int32_t fast_csv_shape(
    const char *path,
    uint8_t delim,
    int32_t has_header,
    int64_t *out_rows,
    int64_t *out_cols
);

/**
 * Parse a delimited numeric file directly into a pre-allocated Float64 buffer.
 *
 * Empty fields and the tokens "NA", "NaN", and "nan" are decoded as NaN.
 * When col_major is non-zero, elements are written at col * nrows + row
 * (matching Julia's column-major Matrix{Float64}); otherwise row * ncols + col.
 */
int32_t fast_csv_read_f64(
    const char *path,
    uint8_t delim,
    int32_t has_header,
    double *out_buf,
    int64_t nrows,
    int64_t ncols,
    int32_t col_major
);

#ifdef __cplusplus
}
#endif

#endif /* FAST_CSV_H */
