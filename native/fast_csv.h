#ifndef FAST_CSV_H
#define FAST_CSV_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/*
 * Status codes returned by FastCSV functions:
 *   0  Success
 *  -1  Failed to open, read, or write file (I/O error)
 *  -2  Empty file or no numeric data rows
 *  -3  Ragged row, invalid column index, or shape mismatch
 *  -4  Failed to parse numeric field as requested type
 *  -5  Line exceeded the 65536-byte streaming line buffer
 */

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

int32_t fast_csv_read_f64_ex(
    const char *path,
    uint8_t delim,
    int32_t has_header,
    double *out_buf,
    int64_t nrows,
    int64_t file_ncols,
    int32_t col_major,
    const int64_t *sel_cols,
    int64_t n_sel,
    int32_t threads
);

int32_t fast_csv_read_f32_ex(
    const char *path,
    uint8_t delim,
    int32_t has_header,
    float *out_buf,
    int64_t nrows,
    int64_t file_ncols,
    int32_t col_major,
    const int64_t *sel_cols,
    int64_t n_sel,
    int32_t threads
);

int32_t fast_csv_read_i64_ex(
    const char *path,
    uint8_t delim,
    int32_t has_header,
    int64_t *out_buf,
    int64_t nrows,
    int64_t file_ncols,
    int32_t col_major,
    const int64_t *sel_cols,
    int64_t n_sel,
    int32_t threads
);

int32_t fast_csv_write_f64(
    const char *path,
    uint8_t delim,
    const char *header_line,
    const double *buf,
    int64_t nrows,
    int64_t ncols,
    int32_t col_major
);

int32_t fast_csv_write_f32(
    const char *path,
    uint8_t delim,
    const char *header_line,
    const float *buf,
    int64_t nrows,
    int64_t ncols,
    int32_t col_major
);

int32_t fast_csv_write_i64(
    const char *path,
    uint8_t delim,
    const char *header_line,
    const int64_t *buf,
    int64_t nrows,
    int64_t ncols,
    int32_t col_major
);

/* Out-of-core chunked streaming reader API */

void *fast_csv_chunk_open(
    const char *path,
    uint8_t delim,
    int32_t has_header,
    int64_t *out_file_ncols,
    int32_t *out_rc
);

int32_t fast_csv_chunk_read_f64(
    void *handle,
    double *out_buf,
    int64_t max_rows,
    int32_t col_major,
    const int64_t *sel_cols,
    int64_t n_sel,
    int64_t *out_rows_read
);

int32_t fast_csv_chunk_read_f32(
    void *handle,
    float *out_buf,
    int64_t max_rows,
    int32_t col_major,
    const int64_t *sel_cols,
    int64_t n_sel,
    int64_t *out_rows_read
);

int32_t fast_csv_chunk_read_i64(
    void *handle,
    int64_t *out_buf,
    int64_t max_rows,
    int32_t col_major,
    const int64_t *sel_cols,
    int64_t n_sel,
    int64_t *out_rows_read
);

void fast_csv_chunk_close(void *handle);

/*
 * Mixed-column / string table API (single-line RFC 4180 quoting).
 * Column type codes:
 *   0  Auto-infer (inspect only)
 *   1  Float64
 *   2  Float32
 *   3  Int64
 *   4  String (UTF-8 packed bytes + (nrows + 1) Int64 offsets)
 */

int32_t fast_csv_table_inspect(
    const char *path,
    uint8_t delim,
    int32_t has_header,
    const int32_t *req_types,
    int64_t *out_nrows,
    int64_t *out_ncols,
    int32_t *out_types,
    int64_t max_cols,
    int64_t *out_str_bytes
);

int32_t fast_csv_table_read(
    const char *path,
    uint8_t delim,
    int32_t has_header,
    int64_t nrows,
    int64_t file_ncols,
    const int64_t *sel_cols,
    int64_t n_sel,
    const int32_t *col_types,
    void *const *num_bufs,
    uint8_t *const *str_bytes_bufs,
    int64_t *const *str_offsets_bufs
);

int32_t fast_csv_table_write(
    const char *path,
    uint8_t delim,
    const char *header_line,
    int64_t nrows,
    int64_t ncols,
    const int32_t *col_types,
    const void *const *num_bufs,
    const uint8_t *const *str_bytes_bufs,
    const int64_t *const *str_offsets_bufs
);

#ifdef __cplusplus
}
#endif

#endif /* FAST_CSV_H */
