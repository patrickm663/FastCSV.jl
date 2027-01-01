// Portable SIMD-accelerated streaming numeric CSV loader, writer, and chunk
// reader for Julia. Uses @Vector(16, u8) newline scanning, zero-copy POSIX
// mmap with lock-free multithreading, 32-row column-major cache tiling, and
// ISO C89 FILE fallback (including Windows).

const std = @import("std");
const builtin = @import("builtin");

const CHUNK_SIZE: usize = 65536;
const MAX_LINE: usize = 65536;
const WRITE_BUF_SIZE: usize = 65536;
const MT_MIN_BYTES: usize = 262144;
const MAX_THREADS: usize = 8;
const TILE_ROWS: usize = 32;
const MAX_TILE_COLS: usize = 32;

const FILE = opaque {};
extern "c" fn fopen(path: [*:0]const u8, mode: [*:0]const u8) ?*FILE;
extern "c" fn fread(ptr: [*]u8, size: usize, nmemb: usize, stream: *FILE) usize;
extern "c" fn fwrite(ptr: [*]const u8, size: usize, nmemb: usize, stream: *FILE) usize;
extern "c" fn ferror(stream: *FILE) c_int;
extern "c" fn fclose(stream: *FILE) c_int;
extern "c" fn malloc(size: usize) ?*anyopaque;
extern "c" fn free(ptr: ?*anyopaque) void;

const is_posix = builtin.os.tag != .windows;
extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
extern "c" fn close(fd: c_int) c_int;
extern "c" fn lseek(fd: c_int, offset: i64, whence: c_int) i64;
extern "c" fn mmap(addr: ?*anyopaque, len: usize, prot: c_int, flags: c_int, fd: c_int, off: i64) *anyopaque;
extern "c" fn munmap(addr: *anyopaque, len: usize) c_int;

const SEEK_END: c_int = 2;
const PROT_READ: c_int = 1;
const MAP_PRIVATE: c_int = 2;

const Vec16 = @Vector(16, u8);

inline fn findByteSimd(haystack: []const u8, needle: u8) ?usize {
    const needles: Vec16 = @splat(needle);
    var i: usize = 0;
    while (i + 16 <= haystack.len) : (i += 16) {
        const chunk: Vec16 = haystack[i..][0..16].*;
        const mask: u16 = @bitCast(chunk == needles);
        if (mask != 0) {
            return i + @ctz(mask);
        }
    }
    while (i < haystack.len) : (i += 1) {
        if (haystack[i] == needle) return i;
    }
    return null;
}

inline fn findByteScalar(haystack: []const u8, needle: u8) ?usize {
    for (haystack, 0..) |ch, i| {
        if (ch == needle) return i;
    }
    return null;
}

inline fn trimField(s: []const u8) []const u8 {
    var start: usize = 0;
    var end: usize = s.len;
    while (start < end and (s[start] == ' ' or s[start] == '\t' or s[start] == '\r')) : (start += 1) {}
    while (end > start and (s[end - 1] == ' ' or s[end - 1] == '\t' or s[end - 1] == '\r')) : (end -= 1) {}
    return s[start..end];
}

inline fn stripUtf8Bom(s: []const u8) []const u8 {
    if (s.len >= 3 and s[0] == 0xEF and s[1] == 0xBB and s[2] == 0xBF) {
        return s[3..];
    }
    return s;
}

inline fn isLineBlank(s: []const u8) bool {
    return trimField(s).len == 0;
}

fn countColsSimd(line: []const u8, delim: u8) i64 {
    var cols: i64 = 1;
    var rest = line;
    while (findByteSimd(rest, delim)) |pos| {
        cols += 1;
        rest = rest[pos + 1 ..];
    }
    return cols;
}

fn countHeaderCols(line: []const u8, delim: u8) i64 {
    var cols: i64 = 1;
    var in_quotes = false;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        const ch = line[i];
        if (ch == '"') {
            if (in_quotes and i + 1 < line.len and line[i + 1] == '"') {
                i += 1;
            } else {
                in_quotes = !in_quotes;
            }
        } else if (!in_quotes and ch == delim) {
            cols += 1;
        }
    }
    return cols;
}

inline fn parseTypedToken(comptime T: type, raw: []const u8) !T {
    const tok = trimField(raw);
    if (T == f64 or T == f32) {
        if (tok.len > 0) {
            const c0 = tok[0];
            if ((c0 >= '0' and c0 <= '9') or c0 == '-' or c0 == '+') {
                return std.fmt.parseFloat(T, tok);
            }
            if (std.mem.eql(u8, tok, "NA") or
                std.mem.eql(u8, tok, "NaN") or
                std.mem.eql(u8, tok, "nan"))
            {
                return std.math.nan(T);
            }
            return std.fmt.parseFloat(T, tok);
        }
        return std.math.nan(T);
    } else if (T == i64) {
        if (tok.len == 0) return error.InvalidInteger;
        return std.fmt.parseInt(i64, tok, 10);
    } else {
        @compileError("unsupported CSV value type");
    }
}

const MappedFile = struct {
    ptr: *anyopaque,
    len: usize,

    fn slice(self: MappedFile) []const u8 {
        const bytes: [*]const u8 = @ptrCast(self.ptr);
        return bytes[0..self.len];
    }

    fn deinit(self: MappedFile) void {
        if (is_posix) {
            _ = munmap(self.ptr, self.len);
        }
    }
};

fn tryMmapFile(path: [*:0]const u8) ?MappedFile {
    if (!is_posix) return null;
    const fd = open(path, 0);
    if (fd < 0) return null;
    defer _ = close(fd);

    const end_pos = lseek(fd, 0, SEEK_END);
    if (end_pos <= 0) return null;
    const len: usize = @intCast(end_pos);
    const mapped = mmap(null, len, PROT_READ, MAP_PRIVATE, fd, 0);
    if (@intFromPtr(mapped) == std.math.maxInt(usize)) return null;
    return MappedFile{ .ptr = mapped, .len = len };
}

fn forEachLineSlice(
    data: []const u8,
    ctx: anytype,
    comptime callback: fn (@TypeOf(ctx), []const u8) i32,
) i32 {
    var pos: usize = 0;
    while (pos < data.len) {
        const rest = data[pos..];
        if (findByteSimd(rest, '\n')) |rel| {
            if (rel > MAX_LINE) return -5;
            const rc = callback(ctx, rest[0..rel]);
            if (rc != 0) return rc;
            pos += rel + 1;
        } else {
            if (rest.len > MAX_LINE) return -5;
            const rc = callback(ctx, rest);
            if (rc != 0) return rc;
            break;
        }
    }
    return 0;
}

fn dispatchLine(
    first_line: *bool,
    raw: []const u8,
    ctx: anytype,
    comptime callback: fn (@TypeOf(ctx), []const u8) i32,
) i32 {
    if (first_line.*) {
        first_line.* = false;
        return callback(ctx, stripUtf8Bom(raw));
    }
    return callback(ctx, raw);
}

fn forEachLineFile(
    path: [*:0]const u8,
    ctx: anytype,
    comptime callback: fn (@TypeOf(ctx), []const u8) i32,
) i32 {
    const fp = fopen(path, "rb") orelse return -1;
    defer _ = fclose(fp);

    var chunk: [CHUNK_SIZE]u8 = undefined;
    var line_buf: [MAX_LINE]u8 = undefined;
    var line_len: usize = 0;
    var first_line: bool = true;

    while (true) {
        const n = fread(&chunk, 1, chunk.len, fp);
        if (n == 0) {
            if (ferror(fp) != 0) return -1;
            break;
        }

        var start: usize = 0;
        while (start < n) {
            if (findByteSimd(chunk[start..n], '\n')) |rel| {
                const seg = chunk[start .. start + rel];
                if (line_len == 0) {
                    const rc = dispatchLine(&first_line, seg, ctx, callback);
                    if (rc != 0) return rc;
                } else {
                    if (line_len + seg.len > line_buf.len) return -5;
                    @memcpy(line_buf[line_len .. line_len + seg.len], seg);
                    const rc = dispatchLine(&first_line, line_buf[0 .. line_len + seg.len], ctx, callback);
                    if (rc != 0) return rc;
                    line_len = 0;
                }
                start += rel + 1;
            } else {
                const rem = chunk[start..n];
                if (line_len + rem.len > line_buf.len) return -5;
                @memcpy(line_buf[line_len .. line_len + rem.len], rem);
                line_len += rem.len;
                break;
            }
        }
    }

    if (line_len > 0) {
        const rc = dispatchLine(&first_line, line_buf[0..line_len], ctx, callback);
        if (rc != 0) return rc;
    }
    return 0;
}

const ShapeCtx = struct {
    delim: u8,
    skip_header: bool,
    saw_header: bool = false,
    rows: i64 = 0,
    cols: i64 = 0,
};

fn onShapeLine(ctx: *ShapeCtx, raw_line: []const u8) i32 {
    if (isLineBlank(raw_line)) return 0;
    const line = std.mem.trimEnd(u8, raw_line, "\r");
    if (ctx.skip_header and !ctx.saw_header) {
        ctx.saw_header = true;
        ctx.cols = countHeaderCols(line, ctx.delim);
        return 0;
    }
    const c = countColsSimd(line, ctx.delim);
    if (ctx.cols == 0) {
        ctx.cols = c;
    } else if (c != ctx.cols) {
        return -3;
    }
    ctx.rows += 1;
    return 0;
}

export fn fast_csv_shape(
    path: [*:0]const u8,
    delim: u8,
    has_header: i32,
    out_rows: *i64,
    out_cols: *i64,
) callconv(.c) i32 {
    var ctx = ShapeCtx{
        .delim = delim,
        .skip_header = has_header != 0,
    };
    const rc = if (tryMmapFile(path)) |mf| blk: {
        defer mf.deinit();
        break :blk forEachLineSlice(stripUtf8Bom(mf.slice()), &ctx, onShapeLine);
    } else forEachLineFile(path, &ctx, onShapeLine);

    if (rc != 0) return rc;
    if (ctx.rows == 0 or ctx.cols == 0) return -2;
    out_rows.* = ctx.rows;
    out_cols.* = ctx.cols;
    return 0;
}

fn validateSelection(file_ncols: usize, sel_cols: ?[*]const i64, n_sel: i64) i32 {
    if (n_sel < 0) return -3;
    if (n_sel == 0) return 0;
    const ptr = sel_cols orelse return -3;
    const count: usize = @intCast(n_sel);
    var j: usize = 0;
    while (j < count) : (j += 1) {
        if (ptr[j] < 0 or @as(usize, @intCast(ptr[j])) >= file_ncols) return -3;
    }
    return 0;
}

inline fn colIsSelected(col: usize, sel_cols: [*]const i64, n_sel: usize) bool {
    var j: usize = 0;
    while (j < n_sel) : (j += 1) {
        if (@as(usize, @intCast(sel_cols[j])) == col) return true;
    }
    return false;
}

fn parseDataLineDirect(
    comptime T: type,
    raw_line: []const u8,
    delim: u8,
    out_buf: [*]T,
    nrows: usize,
    file_ncols: usize,
    out_ncols: usize,
    col_major: bool,
    sel_cols: ?[*]const i64,
    n_sel: usize,
    row: usize,
) i32 {
    const line = std.mem.trimEnd(u8, raw_line, "\r");
    var col: usize = 0;
    var start: usize = 0;
    while (col < file_ncols) : (col += 1) {
        const end = if (findByteScalar(line[start..], delim)) |rel| start + rel else line.len;
        if (col + 1 < file_ncols and end == line.len) return -3;
        if (col + 1 == file_ncols and end != line.len) return -3;

        const tok = line[start..end];
        if (n_sel == 0) {
            const val = parseTypedToken(T, tok) catch return -4;
            const idx = if (col_major) col * nrows + row else row * out_ncols + col;
            out_buf[idx] = val;
        } else {
            const ptr = sel_cols.?;
            if (colIsSelected(col, ptr, n_sel)) {
                const val = parseTypedToken(T, tok) catch return -4;
                var j: usize = 0;
                while (j < n_sel) : (j += 1) {
                    if (@as(usize, @intCast(ptr[j])) == col) {
                        const idx = if (col_major) j * nrows + row else row * out_ncols + j;
                        out_buf[idx] = val;
                    }
                }
            }
        }
        start = if (end < line.len) end + 1 else line.len;
    }
    return 0;
}

fn parseDataLineIntoTile(
    comptime T: type,
    raw_line: []const u8,
    delim: u8,
    tile: *[MAX_TILE_COLS][TILE_ROWS]T,
    tile_row: usize,
    file_ncols: usize,
    sel_cols: ?[*]const i64,
    n_sel: usize,
) i32 {
    const line = std.mem.trimEnd(u8, raw_line, "\r");
    var col: usize = 0;
    var start: usize = 0;
    while (col < file_ncols) : (col += 1) {
        const end = if (findByteScalar(line[start..], delim)) |rel| start + rel else line.len;
        if (col + 1 < file_ncols and end == line.len) return -3;
        if (col + 1 == file_ncols and end != line.len) return -3;

        const tok = line[start..end];
        if (n_sel == 0) {
            tile[col][tile_row] = parseTypedToken(T, tok) catch return -4;
        } else {
            const ptr = sel_cols.?;
            if (colIsSelected(col, ptr, n_sel)) {
                const val = parseTypedToken(T, tok) catch return -4;
                var j: usize = 0;
                while (j < n_sel) : (j += 1) {
                    if (@as(usize, @intCast(ptr[j])) == col) {
                        tile[j][tile_row] = val;
                    }
                }
            }
        }
        start = if (end < line.len) end + 1 else line.len;
    }
    return 0;
}

fn ReadCtx(comptime T: type) type {
    return struct {
        delim: u8,
        skip_header: bool,
        saw_header: bool = false,
        out_buf: [*]T,
        nrows: usize,
        file_ncols: usize,
        out_ncols: usize,
        col_major: bool,
        sel_cols: ?[*]const i64,
        n_sel: usize,
        row: usize = 0,
        end_row: usize,
        use_tile: bool,
        tile: [MAX_TILE_COLS][TILE_ROWS]T = undefined,
        tile_start: usize = 0,
        tile_len: usize = 0,
        rc: i32 = 0,

        fn flushTile(self: *@This()) void {
            if (self.tile_len == 0) return;
            var c: usize = 0;
            while (c < self.out_ncols) : (c += 1) {
                const dst = self.out_buf[c * self.nrows + self.tile_start ..][0..self.tile_len];
                @memcpy(dst, self.tile[c][0..self.tile_len]);
            }
            self.tile_len = 0;
        }
    };
}

fn onReadLineTyped(comptime T: type, ctx: *ReadCtx(T), raw_line: []const u8) i32 {
    if (isLineBlank(raw_line)) return 0;
    if (ctx.skip_header and !ctx.saw_header) {
        ctx.saw_header = true;
        return 0;
    }
    if (ctx.row >= ctx.end_row or ctx.row >= ctx.nrows) return -3;

    if (ctx.use_tile) {
        if (ctx.tile_len == 0) ctx.tile_start = ctx.row;
        const rc = parseDataLineIntoTile(
            T,
            raw_line,
            ctx.delim,
            &ctx.tile,
            ctx.tile_len,
            ctx.file_ncols,
            ctx.sel_cols,
            ctx.n_sel,
        );
        if (rc != 0) return rc;
        ctx.tile_len += 1;
        ctx.row += 1;
        if (ctx.tile_len == TILE_ROWS) ctx.flushTile();
        return 0;
    }

    const rc = parseDataLineDirect(
        T,
        raw_line,
        ctx.delim,
        ctx.out_buf,
        ctx.nrows,
        ctx.file_ncols,
        ctx.out_ncols,
        ctx.col_major,
        ctx.sel_cols,
        ctx.n_sel,
        ctx.row,
    );
    if (rc != 0) return rc;
    ctx.row += 1;
    return 0;
}

fn skipHeaderOffset(data: []const u8, skip_header: bool) usize {
    if (!skip_header) return 0;
    var pos: usize = 0;
    while (pos < data.len) {
        const rest = data[pos..];
        const end = if (findByteSimd(rest, '\n')) |rel| pos + rel else data.len;
        const next_pos = if (end < data.len) end + 1 else data.len;
        if (!isLineBlank(data[pos..end])) return next_pos;
        pos = next_pos;
    }
    return data.len;
}

const CountCtx = struct {
    data: []const u8,
    rows: usize = 0,
};

fn countRowsWorker(ctx: *CountCtx) void {
    var rows: usize = 0;
    var pos: usize = 0;
    while (pos < ctx.data.len) {
        const rest = ctx.data[pos..];
        const end = if (findByteSimd(rest, '\n')) |rel| pos + rel else ctx.data.len;
        if (!isLineBlank(ctx.data[pos..end])) rows += 1;
        pos = if (end < ctx.data.len) end + 1 else ctx.data.len;
    }
    ctx.rows = rows;
}

fn ParseWorker(comptime T: type) type {
    return struct {
        data: []const u8,
        delim: u8,
        out_buf: [*]T,
        nrows: usize,
        file_ncols: usize,
        out_ncols: usize,
        col_major: bool,
        sel_cols: ?[*]const i64,
        n_sel: usize,
        start_row: usize,
        end_row: usize,
        rc: i32 = 0,

        fn run(self: *@This()) void {
            var ctx = ReadCtx(T){
                .delim = self.delim,
                .skip_header = false,
                .saw_header = true,
                .out_buf = self.out_buf,
                .nrows = self.nrows,
                .file_ncols = self.file_ncols,
                .out_ncols = self.out_ncols,
                .col_major = self.col_major,
                .sel_cols = self.sel_cols,
                .n_sel = self.n_sel,
                .row = self.start_row,
                .end_row = self.end_row,
                .use_tile = self.col_major and self.out_ncols <= MAX_TILE_COLS,
            };
            const cb = struct {
                fn call(c: *ReadCtx(T), line: []const u8) i32 {
                    return onReadLineTyped(T, c, line);
                }
            }.call;
            self.rc = forEachLineSlice(self.data, &ctx, cb);
            if (self.rc == 0) {
                ctx.flushTile();
                if (ctx.row != self.end_row) self.rc = -3;
            }
        }
    };
}

fn readTypedEx(
    comptime T: type,
    path: [*:0]const u8,
    delim: u8,
    has_header: i32,
    out_buf: [*]T,
    nrows_i: i64,
    file_ncols_i: i64,
    col_major_i: i32,
    sel_cols: ?[*]const i64,
    n_sel_i: i64,
    threads_i: i32,
) i32 {
    if (nrows_i <= 0 or file_ncols_i <= 0) return -3;
    const nrows: usize = @intCast(nrows_i);
    const file_ncols: usize = @intCast(file_ncols_i);
    const sel_rc = validateSelection(file_ncols, sel_cols, n_sel_i);
    if (sel_rc != 0) return sel_rc;
    const n_sel: usize = @intCast(n_sel_i);
    const out_ncols: usize = if (n_sel == 0) file_ncols else n_sel;
    const col_major = col_major_i != 0;
    const skip_header = has_header != 0;

    if (tryMmapFile(path)) |mf| {
        defer mf.deinit();
        const full = stripUtf8Bom(mf.slice());
        const data_start = skipHeaderOffset(full, skip_header);
        const data = full[data_start..];
        const nt_req: usize = @intCast(@min(@max(threads_i, 1), MAX_THREADS));

        if (nt_req > 1 and data.len >= MT_MIN_BYTES) {
            var bounds: [MAX_THREADS + 1]usize = @splat(0);
            var n_chunks: usize = 0;
            bounds[0] = 0;
            var k: usize = 1;
            while (k < nt_req) : (k += 1) {
                const target = (data.len * k) / nt_req;
                const prev = bounds[n_chunks];
                if (target <= prev) continue;
                if (target >= data.len) break;
                const next_nl = findByteSimd(data[target..], '\n') orelse break;
                const cut = target + next_nl + 1;
                if (cut > prev and cut < data.len) {
                    n_chunks += 1;
                    bounds[n_chunks] = cut;
                }
            }
            n_chunks += 1;
            bounds[n_chunks] = data.len;

            if (n_chunks > 1) {
                var count_ctxs: [MAX_THREADS]CountCtx = undefined;
                var c_threads: [MAX_THREADS - 1]?std.Thread = @splat(null);
                var i: usize = 0;
                while (i < n_chunks) : (i += 1) {
                    count_ctxs[i] = CountCtx{ .data = data[bounds[i]..bounds[i + 1]] };
                }
                i = 1;
                while (i < n_chunks) : (i += 1) {
                    c_threads[i - 1] = std.Thread.spawn(.{}, countRowsWorker, .{&count_ctxs[i]}) catch null;
                    if (c_threads[i - 1] == null) countRowsWorker(&count_ctxs[i]);
                }
                countRowsWorker(&count_ctxs[0]);
                i = 1;
                while (i < n_chunks) : (i += 1) {
                    if (c_threads[i - 1]) |th| th.join();
                }

                var offsets: [MAX_THREADS + 1]usize = @splat(0);
                var total_rows: usize = 0;
                i = 0;
                while (i < n_chunks) : (i += 1) {
                    offsets[i] = total_rows;
                    total_rows += count_ctxs[i].rows;
                }
                offsets[n_chunks] = total_rows;
                if (total_rows != nrows) return -3;

                var workers: [MAX_THREADS]ParseWorker(T) = undefined;
                var p_threads: [MAX_THREADS - 1]?std.Thread = @splat(null);
                i = 0;
                while (i < n_chunks) : (i += 1) {
                    workers[i] = ParseWorker(T){
                        .data = data[bounds[i]..bounds[i + 1]],
                        .delim = delim,
                        .out_buf = out_buf,
                        .nrows = nrows,
                        .file_ncols = file_ncols,
                        .out_ncols = out_ncols,
                        .col_major = col_major,
                        .sel_cols = sel_cols,
                        .n_sel = n_sel,
                        .start_row = offsets[i],
                        .end_row = offsets[i + 1],
                    };
                }
                i = 1;
                while (i < n_chunks) : (i += 1) {
                    p_threads[i - 1] = std.Thread.spawn(.{}, ParseWorker(T).run, .{&workers[i]}) catch null;
                    if (p_threads[i - 1] == null) workers[i].run();
                }
                workers[0].run();
                i = 1;
                while (i < n_chunks) : (i += 1) {
                    if (p_threads[i - 1]) |th| th.join();
                }
                i = 0;
                while (i < n_chunks) : (i += 1) {
                    if (workers[i].rc != 0) return workers[i].rc;
                }
                return 0;
            }
        }

        var w = ParseWorker(T){
            .data = data,
            .delim = delim,
            .out_buf = out_buf,
            .nrows = nrows,
            .file_ncols = file_ncols,
            .out_ncols = out_ncols,
            .col_major = col_major,
            .sel_cols = sel_cols,
            .n_sel = n_sel,
            .start_row = 0,
            .end_row = nrows,
        };
        w.run();
        return w.rc;
    }

    var ctx = ReadCtx(T){
        .delim = delim,
        .skip_header = skip_header,
        .out_buf = out_buf,
        .nrows = nrows,
        .file_ncols = file_ncols,
        .out_ncols = out_ncols,
        .col_major = col_major,
        .sel_cols = sel_cols,
        .n_sel = n_sel,
        .end_row = nrows,
        .use_tile = col_major and out_ncols <= MAX_TILE_COLS,
    };
    const cb = struct {
        fn call(c: *ReadCtx(T), line: []const u8) i32 {
            return onReadLineTyped(T, c, line);
        }
    }.call;
    const rc = forEachLineFile(path, &ctx, cb);
    if (rc != 0) return rc;
    ctx.flushTile();
    if (ctx.row != nrows) return -3;
    return 0;
}

export fn fast_csv_read_f64(
    path: [*:0]const u8,
    delim: u8,
    has_header: i32,
    out_buf: [*]f64,
    nrows: i64,
    ncols: i64,
    col_major: i32,
) callconv(.c) i32 {
    return readTypedEx(f64, path, delim, has_header, out_buf, nrows, ncols, col_major, null, 0, 1);
}

export fn fast_csv_read_f64_ex(
    path: [*:0]const u8,
    delim: u8,
    has_header: i32,
    out_buf: [*]f64,
    nrows: i64,
    file_ncols: i64,
    col_major: i32,
    sel_cols: ?[*]const i64,
    n_sel: i64,
    threads: i32,
) callconv(.c) i32 {
    return readTypedEx(f64, path, delim, has_header, out_buf, nrows, file_ncols, col_major, sel_cols, n_sel, threads);
}

export fn fast_csv_read_f32_ex(
    path: [*:0]const u8,
    delim: u8,
    has_header: i32,
    out_buf: [*]f32,
    nrows: i64,
    file_ncols: i64,
    col_major: i32,
    sel_cols: ?[*]const i64,
    n_sel: i64,
    threads: i32,
) callconv(.c) i32 {
    return readTypedEx(f32, path, delim, has_header, out_buf, nrows, file_ncols, col_major, sel_cols, n_sel, threads);
}

export fn fast_csv_read_i64_ex(
    path: [*:0]const u8,
    delim: u8,
    has_header: i32,
    out_buf: [*]i64,
    nrows: i64,
    file_ncols: i64,
    col_major: i32,
    sel_cols: ?[*]const i64,
    n_sel: i64,
    threads: i32,
) callconv(.c) i32 {
    return readTypedEx(i64, path, delim, has_header, out_buf, nrows, file_ncols, col_major, sel_cols, n_sel, threads);
}

// =========================================================================
// Buffered CSV writer with column-major cache tiling
// =========================================================================

const BufWriter = struct {
    fp: *FILE,
    buf: [WRITE_BUF_SIZE]u8 = undefined,
    len: usize = 0,

    fn flush(self: *BufWriter) i32 {
        if (self.len == 0) return 0;
        const written = fwrite(&self.buf, 1, self.len, self.fp);
        if (written != self.len) return -1;
        self.len = 0;
        return 0;
    }

    inline fn writeBytes(self: *BufWriter, bytes: []const u8) i32 {
        if (bytes.len > self.buf.len - self.len) {
            const rc = self.flush();
            if (rc != 0) return rc;
            if (bytes.len >= self.buf.len) {
                const written = fwrite(bytes.ptr, 1, bytes.len, self.fp);
                return if (written == bytes.len) 0 else -1;
            }
        }
        @memcpy(self.buf[self.len .. self.len + bytes.len], bytes);
        self.len += bytes.len;
        return 0;
    }

    inline fn writeByte(self: *BufWriter, b: u8) i32 {
        if (self.len == self.buf.len) {
            const rc = self.flush();
            if (rc != 0) return rc;
        }
        self.buf[self.len] = b;
        self.len += 1;
        return 0;
    }
};

inline fn formatValue(comptime T: type, val: T, tmp: []u8) []const u8 {
    if (T == f64 or T == f32) {
        if (std.math.isNan(val)) return "NaN";
        if (std.math.isInf(val)) return if (val < 0) "-Inf" else "Inf";
        return std.fmt.bufPrint(tmp, "{d}", .{val}) catch "NaN";
    } else if (T == i64) {
        return std.fmt.bufPrint(tmp, "{d}", .{val}) catch "0";
    } else {
        @compileError("unsupported CSV write type");
    }
}

fn writeTyped(
    comptime T: type,
    path: [*:0]const u8,
    delim: u8,
    header_line: ?[*:0]const u8,
    buf: [*]const T,
    nrows_i: i64,
    ncols_i: i64,
    col_major_i: i32,
) i32 {
    if (nrows_i < 0 or ncols_i <= 0) return -3;
    const fp = fopen(path, "wb") orelse return -1;
    var writer = BufWriter{ .fp = fp };

    if (header_line) |hdr_ptr| {
        const hdr = std.mem.span(hdr_ptr);
        if (writer.writeBytes(hdr) != 0 or writer.writeByte('\n') != 0) {
            _ = fclose(fp);
            return -1;
        }
    }

    const nrows: usize = @intCast(nrows_i);
    const ncols: usize = @intCast(ncols_i);
    const col_major = col_major_i != 0;
    var tmp: [64]u8 = undefined;

    if (col_major and ncols <= MAX_TILE_COLS) {
        var tile: [MAX_TILE_COLS][TILE_ROWS]T = undefined;
        var base_r: usize = 0;
        while (base_r < nrows) : (base_r += TILE_ROWS) {
            const take = @min(TILE_ROWS, nrows - base_r);
            var c: usize = 0;
            while (c < ncols) : (c += 1) {
                @memcpy(tile[c][0..take], buf[c * nrows + base_r ..][0..take]);
            }
            var tr: usize = 0;
            while (tr < take) : (tr += 1) {
                c = 0;
                while (c < ncols) : (c += 1) {
                    if (c > 0 and writer.writeByte(delim) != 0) {
                        _ = fclose(fp);
                        return -1;
                    }
                    const s = formatValue(T, tile[c][tr], &tmp);
                    if (writer.writeBytes(s) != 0) {
                        _ = fclose(fp);
                        return -1;
                    }
                }
                if (writer.writeByte('\n') != 0) {
                    _ = fclose(fp);
                    return -1;
                }
            }
        }
    } else {
        var r: usize = 0;
        while (r < nrows) : (r += 1) {
            var c: usize = 0;
            while (c < ncols) : (c += 1) {
                if (c > 0 and writer.writeByte(delim) != 0) {
                    _ = fclose(fp);
                    return -1;
                }
                const idx = if (col_major) c * nrows + r else r * ncols + c;
                const s = formatValue(T, buf[idx], &tmp);
                if (writer.writeBytes(s) != 0) {
                    _ = fclose(fp);
                    return -1;
                }
            }
            if (writer.writeByte('\n') != 0) {
                _ = fclose(fp);
                return -1;
            }
        }
    }

    if (writer.flush() != 0 or ferror(fp) != 0) {
        _ = fclose(fp);
        return -1;
    }
    if (fclose(fp) != 0) return -1;
    return 0;
}

export fn fast_csv_write_f64(
    path: [*:0]const u8,
    delim: u8,
    header_line: ?[*:0]const u8,
    buf: [*]const f64,
    nrows: i64,
    ncols: i64,
    col_major: i32,
) callconv(.c) i32 {
    return writeTyped(f64, path, delim, header_line, buf, nrows, ncols, col_major);
}

export fn fast_csv_write_f32(
    path: [*:0]const u8,
    delim: u8,
    header_line: ?[*:0]const u8,
    buf: [*]const f32,
    nrows: i64,
    ncols: i64,
    col_major: i32,
) callconv(.c) i32 {
    return writeTyped(f32, path, delim, header_line, buf, nrows, ncols, col_major);
}

export fn fast_csv_write_i64(
    path: [*:0]const u8,
    delim: u8,
    header_line: ?[*:0]const u8,
    buf: [*]const i64,
    nrows: i64,
    ncols: i64,
    col_major: i32,
) callconv(.c) i32 {
    return writeTyped(i64, path, delim, header_line, buf, nrows, ncols, col_major);
}

// =========================================================================
// Out-of-core chunked streaming reader
// =========================================================================

const ChunkReader = struct {
    fp: *FILE,
    delim: u8,
    file_ncols: usize,
    chunk: [CHUNK_SIZE]u8,
    chunk_pos: usize,
    chunk_len: usize,
    line_buf: [MAX_LINE]u8,
    first_line: bool,
    eof: bool,
    has_pending: bool,
    pending_len: usize,

    fn nextLine(self: *ChunkReader, out_rc: *i32) ?[]const u8 {
        out_rc.* = 0;
        if (self.has_pending) {
            self.has_pending = false;
            return self.line_buf[0..self.pending_len];
        }
        var line_len: usize = 0;
        while (true) {
            if (self.chunk_pos >= self.chunk_len) {
                if (self.eof) {
                    if (line_len > 0) {
                        var line: []const u8 = self.line_buf[0..line_len];
                        if (self.first_line) {
                            self.first_line = false;
                            line = stripUtf8Bom(line);
                        }
                        return line;
                    }
                    return null;
                }
                const n = fread(&self.chunk, 1, self.chunk.len, self.fp);
                if (n == 0) {
                    if (ferror(self.fp) != 0) {
                        out_rc.* = -1;
                        return null;
                    }
                    self.eof = true;
                    continue;
                }
                self.chunk_pos = 0;
                self.chunk_len = n;
            }

            const avail = self.chunk[self.chunk_pos..self.chunk_len];
            if (findByteSimd(avail, '\n')) |rel| {
                const seg = avail[0..rel];
                self.chunk_pos += rel + 1;
                if (line_len == 0) {
                    if (seg.len > MAX_LINE) {
                        out_rc.* = -5;
                        return null;
                    }
                    var line: []const u8 = seg;
                    if (self.first_line) {
                        self.first_line = false;
                        line = stripUtf8Bom(line);
                    }
                    return line;
                }
                if (line_len + seg.len > self.line_buf.len) {
                    out_rc.* = -5;
                    return null;
                }
                @memcpy(self.line_buf[line_len .. line_len + seg.len], seg);
                var line: []const u8 = self.line_buf[0 .. line_len + seg.len];
                if (self.first_line) {
                    self.first_line = false;
                    line = stripUtf8Bom(line);
                }
                return line;
            } else {
                if (line_len + avail.len > self.line_buf.len) {
                    out_rc.* = -5;
                    return null;
                }
                @memcpy(self.line_buf[line_len .. line_len + avail.len], avail);
                line_len += avail.len;
                self.chunk_pos = self.chunk_len;
            }
        }
    }
};

export fn fast_csv_chunk_open(
    path: [*:0]const u8,
    delim: u8,
    has_header: i32,
    out_file_ncols: *i64,
    out_rc: *i32,
) callconv(.c) ?*anyopaque {
    out_rc.* = 0;
    const fp = fopen(path, "rb") orelse {
        out_rc.* = -1;
        return null;
    };
    const raw_mem = malloc(@sizeOf(ChunkReader)) orelse {
        _ = fclose(fp);
        out_rc.* = -1;
        return null;
    };
    const reader: *ChunkReader = @ptrCast(@alignCast(raw_mem));
    reader.fp = fp;
    reader.delim = delim;
    reader.file_ncols = 0;
    reader.chunk_pos = 0;
    reader.chunk_len = 0;
    reader.first_line = true;
    reader.eof = false;
    reader.has_pending = false;
    reader.pending_len = 0;

    while (true) {
        var line_rc: i32 = 0;
        const maybe_line = reader.nextLine(&line_rc);
        if (line_rc != 0) {
            _ = fclose(fp);
            free(raw_mem);
            out_rc.* = line_rc;
            return null;
        }
        const raw_line = maybe_line orelse {
            _ = fclose(fp);
            free(raw_mem);
            out_rc.* = -2;
            return null;
        };
        if (isLineBlank(raw_line)) continue;
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (has_header != 0) {
            reader.file_ncols = @intCast(countHeaderCols(line, delim));
        } else {
            reader.file_ncols = @intCast(countColsSimd(line, delim));
            if (line.ptr != &reader.line_buf) {
                @memcpy(reader.line_buf[0..line.len], line);
            }
            reader.pending_len = line.len;
            reader.has_pending = true;
        }
        out_file_ncols.* = @intCast(reader.file_ncols);
        return raw_mem;
    }
}

fn chunkReadTyped(
    comptime T: type,
    handle: ?*anyopaque,
    out_buf: [*]T,
    max_rows_i: i64,
    col_major_i: i32,
    sel_cols: ?[*]const i64,
    n_sel_i: i64,
    out_rows_read: *i64,
) i32 {
    out_rows_read.* = 0;
    const raw = handle orelse return -1;
    if (max_rows_i <= 0) return -3;
    const reader: *ChunkReader = @ptrCast(@alignCast(raw));
    const max_rows: usize = @intCast(max_rows_i);
    const sel_rc = validateSelection(reader.file_ncols, sel_cols, n_sel_i);
    if (sel_rc != 0) return sel_rc;
    const n_sel: usize = @intCast(n_sel_i);
    const out_ncols: usize = if (n_sel == 0) reader.file_ncols else n_sel;
    const col_major = col_major_i != 0;
    const use_tile = col_major and out_ncols <= MAX_TILE_COLS;

    var tile: [MAX_TILE_COLS][TILE_ROWS]T = undefined;
    var tile_start: usize = 0;
    var tile_len: usize = 0;
    var rows_read: usize = 0;

    while (rows_read < max_rows) {
        var line_rc: i32 = 0;
        const maybe_line = reader.nextLine(&line_rc);
        if (line_rc != 0) return line_rc;
        const raw_line = maybe_line orelse break;
        if (isLineBlank(raw_line)) continue;

        if (use_tile) {
            if (tile_len == 0) tile_start = rows_read;
            const rc = parseDataLineIntoTile(
                T,
                raw_line,
                reader.delim,
                &tile,
                tile_len,
                reader.file_ncols,
                sel_cols,
                n_sel,
            );
            if (rc != 0) return rc;
            tile_len += 1;
            rows_read += 1;
            if (tile_len == TILE_ROWS) {
                var c: usize = 0;
                while (c < out_ncols) : (c += 1) {
                    const dst = out_buf[c * max_rows + tile_start ..][0..tile_len];
                    @memcpy(dst, tile[c][0..tile_len]);
                }
                tile_len = 0;
            }
        } else {
            const rc = parseDataLineDirect(
                T,
                raw_line,
                reader.delim,
                out_buf,
                max_rows,
                reader.file_ncols,
                out_ncols,
                col_major,
                sel_cols,
                n_sel,
                rows_read,
            );
            if (rc != 0) return rc;
            rows_read += 1;
        }
    }

    if (use_tile and tile_len > 0) {
        var c: usize = 0;
        while (c < out_ncols) : (c += 1) {
            const dst = out_buf[c * max_rows + tile_start ..][0..tile_len];
            @memcpy(dst, tile[c][0..tile_len]);
        }
    }

    out_rows_read.* = @intCast(rows_read);
    return 0;
}

export fn fast_csv_chunk_read_f64(
    handle: ?*anyopaque,
    out_buf: [*]f64,
    max_rows: i64,
    col_major: i32,
    sel_cols: ?[*]const i64,
    n_sel: i64,
    out_rows_read: *i64,
) callconv(.c) i32 {
    return chunkReadTyped(f64, handle, out_buf, max_rows, col_major, sel_cols, n_sel, out_rows_read);
}

export fn fast_csv_chunk_read_f32(
    handle: ?*anyopaque,
    out_buf: [*]f32,
    max_rows: i64,
    col_major: i32,
    sel_cols: ?[*]const i64,
    n_sel: i64,
    out_rows_read: *i64,
) callconv(.c) i32 {
    return chunkReadTyped(f32, handle, out_buf, max_rows, col_major, sel_cols, n_sel, out_rows_read);
}

export fn fast_csv_chunk_read_i64(
    handle: ?*anyopaque,
    out_buf: [*]i64,
    max_rows: i64,
    col_major: i32,
    sel_cols: ?[*]const i64,
    n_sel: i64,
    out_rows_read: *i64,
) callconv(.c) i32 {
    return chunkReadTyped(i64, handle, out_buf, max_rows, col_major, sel_cols, n_sel, out_rows_read);
}

export fn fast_csv_chunk_close(handle: ?*anyopaque) callconv(.c) void {
    const raw = handle orelse return;
    const reader: *ChunkReader = @ptrCast(@alignCast(raw));
    _ = fclose(reader.fp);
    free(raw);
}

// =========================================================================
// Mixed-column / string table API (single-line RFC 4180 quoting)
// Type codes: 0 = auto, 1 = Float64, 2 = Float32, 3 = Int64, 4 = String
// =========================================================================

const TYPE_AUTO: i32 = 0;
const TYPE_F64: i32 = 1;
const TYPE_F32: i32 = 2;
const TYPE_I64: i32 = 3;
const TYPE_STR: i32 = 4;

const CsvField = struct {
    raw: []const u8,
    quoted: bool,
};

const FieldIter = struct {
    line: []const u8,
    delim: u8,
    pos: usize = 0,
    done: bool = false,

    fn next(self: *FieldIter, out_err: *i32) ?CsvField {
        out_err.* = 0;
        if (self.done) return null;

        const n = self.line.len;
        // Skip leading unquoted spaces/tabs to detect opening quote.
        var p = self.pos;
        while (p < n and (self.line[p] == ' ' or self.line[p] == '\t')) : (p += 1) {}

        if (p < n and self.line[p] == '"') {
            const content_start = p + 1;
            var i = content_start;
            while (i < n) : (i += 1) {
                if (self.line[i] == '"') {
                    if (i + 1 < n and self.line[i + 1] == '"') {
                        i += 1;
                        continue;
                    }
                    const content = self.line[content_start..i];
                    var after = i + 1;
                    while (after < n and (self.line[after] == ' ' or self.line[after] == '\t')) : (after += 1) {}
                    if (after == n) {
                        self.pos = n;
                        self.done = true;
                        return CsvField{ .raw = content, .quoted = true };
                    }
                    if (self.line[after] == self.delim) {
                        self.pos = after + 1;
                        return CsvField{ .raw = content, .quoted = true };
                    }
                    // Trailing junk after closing quote -> treat full token as unquoted error
                    out_err.* = -4;
                    return null;
                }
            }
            // Unclosed quote on single line
            out_err.* = -4;
            return null;
        }

        const start = self.pos;
        var i = start;
        while (i < n and self.line[i] != self.delim) : (i += 1) {}
        const tok = trimField(self.line[start..i]);
        if (i == n) {
            self.pos = n;
            self.done = true;
        } else {
            self.pos = i + 1;
        }
        return CsvField{ .raw = tok, .quoted = false };
    }
};

fn fieldUnescapedLen(field: CsvField) usize {
    if (!field.quoted) return field.raw.len;
    var len: usize = 0;
    var i: usize = 0;
    while (i < field.raw.len) : (i += 1) {
        if (field.raw[i] == '"' and i + 1 < field.raw.len and field.raw[i + 1] == '"') {
            i += 1;
        }
        len += 1;
    }
    return len;
}

fn writeFieldUnescaped(field: CsvField, dst: [*]u8) usize {
    if (!field.quoted) {
        if (field.raw.len > 0) @memcpy(dst[0..field.raw.len], field.raw);
        return field.raw.len;
    }
    var out_i: usize = 0;
    var i: usize = 0;
    while (i < field.raw.len) : (i += 1) {
        if (field.raw[i] == '"' and i + 1 < field.raw.len and field.raw[i + 1] == '"') {
            dst[out_i] = '"';
            i += 1;
        } else {
            dst[out_i] = field.raw[i];
        }
        out_i += 1;
    }
    return out_i;
}

fn inferFieldType(field: CsvField) i32 {
    if (field.quoted) return TYPE_STR;
    const tok = field.raw;
    if (tok.len == 0) return TYPE_AUTO;
    if (std.mem.eql(u8, tok, "NA") or
        std.mem.eql(u8, tok, "NaN") or
        std.mem.eql(u8, tok, "nan"))
    {
        return TYPE_F64;
    }
    if (std.fmt.parseInt(i64, tok, 10)) |_| {
        return TYPE_I64;
    } else |_| {}
    if (std.fmt.parseFloat(f64, tok)) |_| {
        return TYPE_F64;
    } else |_| {}
    return TYPE_STR;
}

fn promoteType(cur: i32, next: i32) i32 {
    if (cur == TYPE_STR or next == TYPE_STR) return TYPE_STR;
    if (cur == TYPE_F64 or next == TYPE_F64) return TYPE_F64;
    if (cur == TYPE_I64 or next == TYPE_I64) return TYPE_I64;
    return TYPE_AUTO;
}

const TableInspectCtx = struct {
    delim: u8,
    skip_header: bool,
    saw_header: bool = false,
    req_types: ?[*]const i32,
    out_types: [*]i32,
    out_str_bytes: [*]i64,
    max_cols: usize,
    rows: i64 = 0,
    cols: usize = 0,
};

fn onTableInspectLine(ctx: *TableInspectCtx, raw_line: []const u8) i32 {
    if (isLineBlank(raw_line)) return 0;
    const line = std.mem.trimEnd(u8, raw_line, "\r");
    var iter = FieldIter{ .line = line, .delim = ctx.delim };
    var col: usize = 0;

    if (ctx.skip_header and !ctx.saw_header) {
        ctx.saw_header = true;
        while (true) {
            var ferr: i32 = 0;
            _ = iter.next(&ferr) orelse {
                if (ferr != 0) return ferr;
                break;
            };
            col += 1;
            if (col > ctx.max_cols) return -4;
        }
        if (col == 0) return -2;
        ctx.cols = col;
        var c: usize = 0;
        while (c < ctx.cols) : (c += 1) {
            const req = if (ctx.req_types) |rt| rt[c] else TYPE_AUTO;
            ctx.out_types[c] = if (req >= TYPE_F64 and req <= TYPE_STR) req else TYPE_AUTO;
            ctx.out_str_bytes[c] = 0;
        }
        return 0;
    }

    while (true) {
        var ferr: i32 = 0;
        const field = iter.next(&ferr) orelse {
            if (ferr != 0) return ferr;
            break;
        };
        if (ctx.cols == 0) {
            if (col + 1 > ctx.max_cols) return -4;
            const req = if (ctx.req_types) |rt| rt[col] else TYPE_AUTO;
            ctx.out_types[col] = if (req >= TYPE_F64 and req <= TYPE_STR) req else TYPE_AUTO;
            ctx.out_str_bytes[col] = 0;
        } else if (col >= ctx.cols) {
            return -3;
        }

        const req = if (ctx.req_types) |rt| rt[col] else TYPE_AUTO;
        if (req == TYPE_AUTO) {
            const inferred = inferFieldType(field);
            ctx.out_types[col] = promoteType(ctx.out_types[col], inferred);
        }
        ctx.out_str_bytes[col] += @intCast(fieldUnescapedLen(field));
        col += 1;
    }

    if (ctx.cols == 0) {
        if (col == 0) return -2;
        ctx.cols = col;
    } else if (col != ctx.cols) {
        return -3;
    }
    ctx.rows += 1;
    return 0;
}

export fn fast_csv_table_inspect(
    path: [*:0]const u8,
    delim: u8,
    has_header: i32,
    req_types: ?[*]const i32,
    out_nrows: *i64,
    out_ncols: *i64,
    out_types: [*]i32,
    max_cols_i: i64,
    out_str_bytes: [*]i64,
) callconv(.c) i32 {
    if (max_cols_i <= 0) return -4;
    var ctx = TableInspectCtx{
        .delim = delim,
        .skip_header = has_header != 0,
        .req_types = req_types,
        .out_types = out_types,
        .out_str_bytes = out_str_bytes,
        .max_cols = @intCast(max_cols_i),
    };
    const rc = if (tryMmapFile(path)) |mf| blk: {
        defer mf.deinit();
        break :blk forEachLineSlice(stripUtf8Bom(mf.slice()), &ctx, onTableInspectLine);
    } else forEachLineFile(path, &ctx, onTableInspectLine);

    if (rc != 0) return rc;
    if (ctx.rows == 0 or ctx.cols == 0) return -2;

    var c: usize = 0;
    while (c < ctx.cols) : (c += 1) {
        if (ctx.out_types[c] == TYPE_AUTO) ctx.out_types[c] = TYPE_F64;
    }
    out_nrows.* = ctx.rows;
    out_ncols.* = @intCast(ctx.cols);
    return 0;
}

const TableReadCtx = struct {
    delim: u8,
    skip_header: bool,
    saw_header: bool = false,
    nrows: usize,
    file_ncols: usize,
    sel_cols: ?[*]const i64,
    n_sel: usize,
    out_ncols: usize,
    col_types: [*]const i32,
    num_bufs: [*]const ?*anyopaque,
    str_bytes_bufs: [*]const ?[*]u8,
    str_offsets_bufs: [*]const ?[*]i64,
    str_cursors: [*]usize,
    row: usize = 0,
};

fn storeTableField(ctx: *TableReadCtx, out_j: usize, field: CsvField) i32 {
    const ty = ctx.col_types[out_j];
    const row = ctx.row;
    if (ty == TYPE_F64) {
        const ptr: [*]f64 = @ptrCast(@alignCast(ctx.num_bufs[out_j] orelse return -3));
        const val = parseTypedToken(f64, field.raw) catch return -4;
        ptr[row] = val;
    } else if (ty == TYPE_F32) {
        const ptr: [*]f32 = @ptrCast(@alignCast(ctx.num_bufs[out_j] orelse return -3));
        const val = parseTypedToken(f32, field.raw) catch return -4;
        ptr[row] = val;
    } else if (ty == TYPE_I64) {
        const ptr: [*]i64 = @ptrCast(@alignCast(ctx.num_bufs[out_j] orelse return -3));
        const val = parseTypedToken(i64, field.raw) catch return -4;
        ptr[row] = val;
    } else if (ty == TYPE_STR) {
        const off_ptr = ctx.str_offsets_bufs[out_j] orelse return -3;
        const cur = ctx.str_cursors[out_j];
        if (row == 0) off_ptr[0] = 0;
        var written: usize = 0;
        if (ctx.str_bytes_bufs[out_j]) |bptr| {
            written = writeFieldUnescaped(field, bptr + cur);
        } else {
            written = fieldUnescapedLen(field);
        }
        const next_cur = cur + written;
        ctx.str_cursors[out_j] = next_cur;
        off_ptr[row + 1] = @intCast(next_cur);
    } else {
        return -3;
    }
    return 0;
}

fn onTableReadLine(ctx: *TableReadCtx, raw_line: []const u8) i32 {
    if (isLineBlank(raw_line)) return 0;
    const line = std.mem.trimEnd(u8, raw_line, "\r");
    if (ctx.skip_header and !ctx.saw_header) {
        ctx.saw_header = true;
        return 0;
    }
    if (ctx.row >= ctx.nrows) return -3;

    var iter = FieldIter{ .line = line, .delim = ctx.delim };
    var col: usize = 0;
    while (true) {
        var ferr: i32 = 0;
        const field = iter.next(&ferr) orelse {
            if (ferr != 0) return ferr;
            break;
        };
        if (col >= ctx.file_ncols) return -3;

        if (ctx.n_sel == 0) {
            const rc = storeTableField(ctx, col, field);
            if (rc != 0) return rc;
        } else {
            const sptr = ctx.sel_cols.?;
            var j: usize = 0;
            while (j < ctx.n_sel) : (j += 1) {
                if (@as(usize, @intCast(sptr[j])) == col) {
                    const rc = storeTableField(ctx, j, field);
                    if (rc != 0) return rc;
                }
            }
        }
        col += 1;
    }
    if (col != ctx.file_ncols) return -3;
    ctx.row += 1;
    return 0;
}

export fn fast_csv_table_read(
    path: [*:0]const u8,
    delim: u8,
    has_header: i32,
    nrows_i: i64,
    file_ncols_i: i64,
    sel_cols: ?[*]const i64,
    n_sel_i: i64,
    col_types: [*]const i32,
    num_bufs: [*]const ?*anyopaque,
    str_bytes_bufs: [*]const ?[*]u8,
    str_offsets_bufs: [*]const ?[*]i64,
) callconv(.c) i32 {
    if (nrows_i <= 0 or file_ncols_i <= 0) return -3;
    const file_ncols: usize = @intCast(file_ncols_i);
    const sel_rc = validateSelection(file_ncols, sel_cols, n_sel_i);
    if (sel_rc != 0) return sel_rc;
    const n_sel: usize = @intCast(n_sel_i);
    const out_ncols: usize = if (n_sel == 0) file_ncols else n_sel;

    const cursors_raw = malloc(out_ncols * @sizeOf(usize)) orelse return -1;
    defer free(cursors_raw);
    const cursors: [*]usize = @ptrCast(@alignCast(cursors_raw));
    var j: usize = 0;
    while (j < out_ncols) : (j += 1) {
        cursors[j] = 0;
    }

    var ctx = TableReadCtx{
        .delim = delim,
        .skip_header = has_header != 0,
        .nrows = @intCast(nrows_i),
        .file_ncols = file_ncols,
        .sel_cols = sel_cols,
        .n_sel = n_sel,
        .out_ncols = out_ncols,
        .col_types = col_types,
        .num_bufs = num_bufs,
        .str_bytes_bufs = str_bytes_bufs,
        .str_offsets_bufs = str_offsets_bufs,
        .str_cursors = cursors,
    };

    const rc = if (tryMmapFile(path)) |mf| blk: {
        defer mf.deinit();
        break :blk forEachLineSlice(stripUtf8Bom(mf.slice()), &ctx, onTableReadLine);
    } else forEachLineFile(path, &ctx, onTableReadLine);

    if (rc != 0) return rc;
    if (ctx.row != ctx.nrows) return -3;
    return 0;
}

fn writeQuotedString(writer: *BufWriter, s: []const u8, delim: u8) i32 {
    var needs_quote = s.len > 0 and (s[0] == ' ' or s[0] == '\t' or s[s.len - 1] == ' ' or s[s.len - 1] == '\t');
    if (!needs_quote) {
        for (s) |ch| {
            if (ch == delim or ch == '"' or ch == '\n' or ch == '\r') {
                needs_quote = true;
                break;
            }
        }
    }
    if (!needs_quote) return writer.writeBytes(s);
    if (writer.writeByte('"') != 0) return -1;
    for (s) |ch| {
        if (ch == '"') {
            if (writer.writeBytes("\"\"") != 0) return -1;
        } else {
            if (writer.writeByte(ch) != 0) return -1;
        }
    }
    return writer.writeByte('"');
}

export fn fast_csv_table_write(
    path: [*:0]const u8,
    delim: u8,
    header_line: ?[*:0]const u8,
    nrows_i: i64,
    ncols_i: i64,
    col_types: [*]const i32,
    num_bufs: [*]const ?*const anyopaque,
    str_bytes_bufs: [*]const ?[*]const u8,
    str_offsets_bufs: [*]const ?[*]const i64,
) callconv(.c) i32 {
    if (nrows_i < 0 or ncols_i <= 0) return -3;
    const fp = fopen(path, "wb") orelse return -1;
    var writer = BufWriter{ .fp = fp };

    if (header_line) |hdr_ptr| {
        const hdr = std.mem.span(hdr_ptr);
        if (writer.writeBytes(hdr) != 0 or writer.writeByte('\n') != 0) {
            _ = fclose(fp);
            return -1;
        }
    }

    const nrows: usize = @intCast(nrows_i);
    const ncols: usize = @intCast(ncols_i);
    var tmp: [64]u8 = undefined;

    var r: usize = 0;
    while (r < nrows) : (r += 1) {
        var c: usize = 0;
        while (c < ncols) : (c += 1) {
            if (c > 0 and writer.writeByte(delim) != 0) {
                _ = fclose(fp);
                return -1;
            }
            const ty = col_types[c];
            if (ty == TYPE_F64) {
                const ptr: [*]const f64 = @ptrCast(@alignCast(num_bufs[c] orelse {
                    _ = fclose(fp);
                    return -3;
                }));
                if (writer.writeBytes(formatValue(f64, ptr[r], &tmp)) != 0) {
                    _ = fclose(fp);
                    return -1;
                }
            } else if (ty == TYPE_F32) {
                const ptr: [*]const f32 = @ptrCast(@alignCast(num_bufs[c] orelse {
                    _ = fclose(fp);
                    return -3;
                }));
                if (writer.writeBytes(formatValue(f32, ptr[r], &tmp)) != 0) {
                    _ = fclose(fp);
                    return -1;
                }
            } else if (ty == TYPE_I64) {
                const ptr: [*]const i64 = @ptrCast(@alignCast(num_bufs[c] orelse {
                    _ = fclose(fp);
                    return -3;
                }));
                if (writer.writeBytes(formatValue(i64, ptr[r], &tmp)) != 0) {
                    _ = fclose(fp);
                    return -1;
                }
            } else if (ty == TYPE_STR) {
                const off_ptr = str_offsets_bufs[c] orelse {
                    _ = fclose(fp);
                    return -3;
                };
                const start: usize = @intCast(off_ptr[r]);
                const end: usize = @intCast(off_ptr[r + 1]);
                const s: []const u8 = if (end > start) blk: {
                    const bptr = str_bytes_bufs[c] orelse {
                        _ = fclose(fp);
                        return -3;
                    };
                    break :blk bptr[start..end];
                } else "";
                if (writeQuotedString(&writer, s, delim) != 0) {
                    _ = fclose(fp);
                    return -1;
                }
            } else {
                _ = fclose(fp);
                return -3;
            }
        }
        if (writer.writeByte('\n') != 0) {
            _ = fclose(fp);
            return -1;
        }
    }

    if (writer.flush() != 0 or ferror(fp) != 0) {
        _ = fclose(fp);
        return -1;
    }
    if (fclose(fp) != 0) return -1;
    return 0;
}
