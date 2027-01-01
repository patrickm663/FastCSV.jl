"""
    FastCSV

Zero-dependency, SIMD-accelerated streaming numeric CSV loader, writer, and
out-of-core chunk reader for Julia, backed by a compact native Zig shared
library (`native/fast_csv.zig`).

`FastCSV` uses `@Vector(16, u8)` newline scanning, zero-copy POSIX `mmap` with
optional multithreaded chunk parsing, 32-row column-major cache tiling, and ISO
C89 `FILE` fallback (including Windows). It supports `Float64`, `Float32`, and
`Int64` arrays without loading `CSV.jl` or `DataFrames.jl`.

# Exports
- [`read_matrix`](@ref)
- [`read_columns`](@ref)
- [`read_table`](@ref)
- [`write_matrix`](@ref)
- [`write_table`](@ref)
- [`eachchunk`](@ref)
- [`CSVChunks`](@ref)
- [`csv_shape`](@ref)
- [`FastCSVError`](@ref)
- [`library_path`](@ref)
- [`is_built`](@ref)
- [`build!`](@ref)
- [`download_prebuilt!`](@ref)
"""
module FastCSV

using Libdl

const _DOWNLOADS_ID = Base.PkgId(Base.UUID("f43a241f-c20a-4ad4-852c-f6b1247861c6"), "Downloads")
const _SHA_ID = Base.PkgId(Base.UUID("ea8e919c-243c-51af-8825-aaa63cd721ce"), "SHA")
_downloads_mod() = Base.require(_DOWNLOADS_ID)
_sha_mod() = Base.require(_SHA_ID)

export FastCSVError,
    CSVChunks,
    read_matrix,
    read_columns,
    read_table,
    write_matrix,
    write_table,
    eachchunk,
    csv_shape,
    library_path,
    is_built,
    build!,
    download_prebuilt!

const SupportedNumeric = Union{Float64,Float32,Int64}
const SupportedValue = Union{Float64,Float32,Int64,String}

const _TYPE_AUTO = Int32(0)
const _TYPE_F64 = Int32(1)
const _TYPE_F32 = Int32(2)
const _TYPE_I64 = Int32(3)
const _TYPE_STR = Int32(4)

const _HANDLE = Ref{Ptr{Cvoid}}(C_NULL)
const _LOADED_PATH = Ref{String}("")
const _SHAPE_FN = Ref{Ptr{Cvoid}}(C_NULL)
const _READ_F64_EX = Ref{Ptr{Cvoid}}(C_NULL)
const _READ_F32_EX = Ref{Ptr{Cvoid}}(C_NULL)
const _READ_I64_EX = Ref{Ptr{Cvoid}}(C_NULL)
const _WRITE_F64 = Ref{Ptr{Cvoid}}(C_NULL)
const _WRITE_F32 = Ref{Ptr{Cvoid}}(C_NULL)
const _WRITE_I64 = Ref{Ptr{Cvoid}}(C_NULL)
const _CHUNK_OPEN = Ref{Ptr{Cvoid}}(C_NULL)
const _CHUNK_READ_F64 = Ref{Ptr{Cvoid}}(C_NULL)
const _CHUNK_READ_F32 = Ref{Ptr{Cvoid}}(C_NULL)
const _CHUNK_READ_I64 = Ref{Ptr{Cvoid}}(C_NULL)
const _CHUNK_CLOSE = Ref{Ptr{Cvoid}}(C_NULL)
const _TABLE_INSPECT = Ref{Ptr{Cvoid}}(C_NULL)
const _TABLE_READ = Ref{Ptr{Cvoid}}(C_NULL)
const _TABLE_WRITE = Ref{Ptr{Cvoid}}(C_NULL)

const _UTF8_BOM = UInt8[0xEF, 0xBB, 0xBF]

"""
    FastCSVError(code, path, message) <: Exception

Exception thrown when the native Zig CSV parser or writer encounters an I/O,
formatting, numeric conversion, or shape error.

# Fields
- `code::Int32`: Status code returned by the C ABI (`-1` to `-5`).
- `path::String`: File path being processed.
- `message::String`: Human-readable error description.
"""
struct FastCSVError <: Exception
    code::Int32
    path::String
    message::String
end

function Base.showerror(io::IO, err::FastCSVError)
    print(io, "FastCSVError(", err.code, "): ", err.message, " (", err.path, ")")
end

function _bundled_library_path()::String
    return normpath(joinpath(@__DIR__, "..", "deps", "usr", "lib", "libfast_csv.$(Libdl.dlext)"))
end

function _read_pkg_version()::String
    text = read(normpath(joinpath(@__DIR__, "..", "Project.toml")), String)
    m = match(r"^version\s*=\s*\"([^\"]+)\""m, text)
    m === nothing && error("FastCSV: could not read version from Project.toml")
    return m.captures[1]
end

function _prebuilt_asset_name()::String
    arch = Sys.ARCH
    if Sys.islinux()
        arch === :x86_64 && return "libfast_csv-x86_64-linux-gnu.so"
        arch === :aarch64 && return "libfast_csv-aarch64-linux-gnu.so"
    elseif Sys.isapple()
        arch === :aarch64 && return "libfast_csv-aarch64-apple-darwin.dylib"
        arch === :x86_64 && return "libfast_csv-x86_64-apple-darwin.dylib"
    elseif Sys.iswindows()
        arch === :x86_64 && return "libfast_csv-x86_64-w64-mingw32.dll"
    end
    error("FastCSV: no prebuilt release binary for $(arch) / $(Sys.KERNEL); install Zig (0.15+) and build from source.")
end

function _verify_sha256(file_path::String, sums_path::String, asset::String)
    expected = ""
    for line in eachline(sums_path)
        parts = split(strip(line))
        length(parts) >= 2 || continue
        name = basename(lstrip(parts[2], '*'))
        if name == asset
            expected = lowercase(parts[1])
            break
        end
    end
    isempty(expected) && error("FastCSV: checksum entry for $asset not found in SHA256SUMS.txt")
    sha_mod = _sha_mod()
    actual = bytes2hex(open(file_path, "r") do io
        Base.invokelatest(sha_mod.sha256, io)
    end)
    actual == expected || error("FastCSV: SHA-256 mismatch for $asset (expected $expected, got $actual)")
    return nothing
end

"""
    library_path() -> String

Return the resolved filesystem path of the `FastCSV` native shared library.

Resolution order:
1. `ENV["FASTCSV_LIB_PATH"]` when set and non-empty.
2. `ENV["JULIA_TERMUX_FAST_CSV_SO"]` when set and non-empty.
3. The package-local build artefact at `deps/usr/lib/libfast_csv.<dlext>`.
4. Legacy Termux fallback `~/.local/lib/libtermux_fast_csv.<dlext>`, only when
   it exists and the package-local artefact does not.
"""
function library_path()::String
    for key in ("FASTCSV_LIB_PATH", "JULIA_TERMUX_FAST_CSV_SO")
        override = get(ENV, key, "")
        !isempty(override) && return override
    end
    bundled = _bundled_library_path()
    isfile(bundled) && return bundled
    legacy = joinpath(homedir(), ".local", "lib", "libtermux_fast_csv.$(Libdl.dlext)")
    isfile(legacy) && return legacy
    return bundled
end

"""
    is_built() -> Bool

Return `true` if the resolved native shared library exists on disk.
"""
is_built()::Bool = isfile(library_path())

function _reset_handle!()
    if _HANDLE[] != C_NULL
        Libdl.dlclose(_HANDLE[])
        _HANDLE[] = C_NULL
        _LOADED_PATH[] = ""
        _SHAPE_FN[] = C_NULL
        _READ_F64_EX[] = C_NULL
        _READ_F32_EX[] = C_NULL
        _READ_I64_EX[] = C_NULL
        _WRITE_F64[] = C_NULL
        _WRITE_F32[] = C_NULL
        _WRITE_I64[] = C_NULL
        _CHUNK_OPEN[] = C_NULL
        _CHUNK_READ_F64[] = C_NULL
        _CHUNK_READ_F32[] = C_NULL
        _CHUNK_READ_I64[] = C_NULL
        _CHUNK_CLOSE[] = C_NULL
        _TABLE_INSPECT[] = C_NULL
        _TABLE_READ[] = C_NULL
        _TABLE_WRITE[] = C_NULL
    end
    return nothing
end

"""
    download_prebuilt!(; version, repo, dest, base_url=nothing) -> String

Download the prebuilt, Zig cross-compiled shared library matching the current
platform from GitHub Releases (or `base_url`), verify its SHA-256 checksum
against `SHA256SUMS.txt`, install it atomically to `dest`, and return `dest`.

# Arguments
- `version::AbstractString`: Release version tag without leading `v`
  (defaults to the version in `Project.toml`).
- `repo::AbstractString="patrickm663/FastCSV.jl"`: GitHub repository slug.
- `dest::AbstractString`: Target library path (defaults to the package-local
  `deps/usr/lib/libfast_csv.<dlext>` path).
- `base_url::Union{Nothing,AbstractString}=nothing`: Optional base URL override
  (supports `file://` URLs for offline mirrors and testing).
"""
function download_prebuilt!(;
    version::AbstractString=_read_pkg_version(),
    repo::AbstractString="patrickm663/FastCSV.jl",
    dest::AbstractString=_bundled_library_path(),
    base_url::Union{Nothing,AbstractString}=nothing,
)::String
    asset = _prebuilt_asset_name()
    root_url = base_url === nothing ? "https://github.com/$repo/releases/download/v$version" : String(base_url)
    dest_str = String(dest)
    mkpath(dirname(dest_str))
    mktempdir() do dir
        tmp_lib = joinpath(dir, asset)
        tmp_sums = joinpath(dir, "SHA256SUMS.txt")
        dl_mod = _downloads_mod()
        Base.invokelatest(dl_mod.download, "$root_url/$asset", tmp_lib)
        Base.invokelatest(dl_mod.download, "$root_url/SHA256SUMS.txt", tmp_sums)
        _verify_sha256(tmp_lib, tmp_sums, asset)
        tmp_out = string(dest_str, ".tmp.", getpid())
        try
            cp(tmp_lib, tmp_out; force=true)
            chmod(tmp_out, 0o755)
            mv(tmp_out, dest_str; force=true)
        catch
            isfile(tmp_out) && rm(tmp_out; force=true)
            rethrow()
        end
    end
    _reset_handle!()
    return dest_str
end

"""
    build!(; force=false, from_source=false) -> String

Build or fetch the native Zig shared library via `deps/build.jl` when it is
missing or when `force=true`, reload state safely, and return
[`library_path`](@ref).

When `from_source=true`, `deps/build.jl` requires a local `zig` compiler and
ignores prebuilt release binaries.

# Throws
- `ErrorException` if neither local `zig` nor a matching prebuilt release can
  be obtained.
"""
function build!(; force::Bool=false, from_source::Bool=false)::String
    _reset_handle!()
    if force || !is_built()
        build_script = normpath(joinpath(@__DIR__, "..", "deps", "build.jl"))
        env_updates = from_source ? Pair{String,String}["FASTCSV_BUILD_FROM_SOURCE" => "1"] : Pair{String,String}[]
        withenv(env_updates...) do
            include_module = Module(:FastCSVBuild)
            Base.include(include_module, build_script)
        end
    end
    return library_path()
end

function _ensure_loaded()
    path = library_path()
    if _HANDLE[] != C_NULL && _LOADED_PATH[] == path
        return nothing
    end
    _reset_handle!()
    isfile(path) || error(
        "FastCSV native library not found at $path. " *
        "Run `FastCSV.build!()` or `Pkg.build(\"FastCSV\")`."
    )
    h = Libdl.dlopen(path)
    _HANDLE[] = h
    _LOADED_PATH[] = path
    _SHAPE_FN[] = Libdl.dlsym(h, :fast_csv_shape)
    _READ_F64_EX[] = Libdl.dlsym(h, :fast_csv_read_f64_ex)
    _READ_F32_EX[] = Libdl.dlsym(h, :fast_csv_read_f32_ex)
    _READ_I64_EX[] = Libdl.dlsym(h, :fast_csv_read_i64_ex)
    _WRITE_F64[] = Libdl.dlsym(h, :fast_csv_write_f64)
    _WRITE_F32[] = Libdl.dlsym(h, :fast_csv_write_f32)
    _WRITE_I64[] = Libdl.dlsym(h, :fast_csv_write_i64)
    _CHUNK_OPEN[] = Libdl.dlsym(h, :fast_csv_chunk_open)
    _CHUNK_READ_F64[] = Libdl.dlsym(h, :fast_csv_chunk_read_f64)
    _CHUNK_READ_F32[] = Libdl.dlsym(h, :fast_csv_chunk_read_f32)
    _CHUNK_READ_I64[] = Libdl.dlsym(h, :fast_csv_chunk_read_i64)
    _CHUNK_CLOSE[] = Libdl.dlsym(h, :fast_csv_chunk_close)
    _TABLE_INSPECT[] = Libdl.dlsym(h, :fast_csv_table_inspect)
    _TABLE_READ[] = Libdl.dlsym(h, :fast_csv_table_read)
    _TABLE_WRITE[] = Libdl.dlsym(h, :fast_csv_table_write)
    return nothing
end

function _validate_delim(delim::Char)::UInt8
    isascii(delim) || throw(ArgumentError("FastCSV delimiter must be ASCII; got $(repr(delim))"))
    return UInt8(delim)
end

function _check_rc(rc::Int32, path::String)
    rc == 0 && return nothing
    msg = if rc == -1
        "failed to open, read, or write file"
    elseif rc == -2
        "empty CSV file or no numeric data rows"
    elseif rc == -3
        "ragged row, invalid column index, or shape mismatch"
    elseif rc == -4
        "failed to parse numeric field as requested type"
    elseif rc == -5
        "line exceeds 64 KiB streaming buffer"
    else
        "unexpected native parser status code"
    end
    throw(FastCSVError(rc, path, msg))
end

function _strip_bom(line::AbstractString)::String
    bytes = Vector{UInt8}(codeunits(line))
    if length(bytes) >= 3 && bytes[1:3] == _UTF8_BOM
        return String(bytes[4:end])
    end
    return String(line)
end

function _quote_header_field(name::AbstractString, delim::Char)::String
    s = String(name)
    if occursin(delim, s) || occursin('"', s) || occursin('\n', s) || occursin('\r', s)
        return "\"" * replace(s, "\"" => "\"\"") * "\""
    end
    return s
end

function _split_header_line(line::AbstractString, delim::Char)::Vector{String}
    fields = String[]
    buf = IOBuffer()
    in_quotes = false
    idx = firstindex(line)
    last_idx = lastindex(line)
    while idx <= last_idx
        ch = line[idx]
        next_idx = nextind(line, idx)
        if ch == '"'
            if in_quotes && next_idx <= last_idx && line[next_idx] == '"'
                write(buf, '"')
                idx = nextind(line, next_idx)
                continue
            else
                in_quotes = !in_quotes
            end
        elseif !in_quotes && ch == delim
            push!(fields, String(strip(String(take!(buf)))))
        else
            write(buf, ch)
        end
        idx = next_idx
    end
    push!(fields, String(strip(String(take!(buf)))))
    return fields
end

function _read_header(path::String, delim::Char, has_header::Bool, ncols::Int)::Vector{String}
    has_header || return ["col$i" for i in 1:ncols]
    names = open(path, "r") do io
        first_line = true
        for line in eachline(io)
            clean = first_line ? _strip_bom(line) : String(line)
            first_line = false
            clean = rstrip(clean, '\r')
            isempty(strip(clean)) && continue
            return _split_header_line(clean, delim)
        end
        return ["col$i" for i in 1:ncols]
    end
    return names
end

function _resolve_cols(cols, all_names::Vector{String}, file_ncols::Int, has_header::Bool)
    if cols === nothing
        return Int64[], all_names
    elseif cols isa AbstractVector{<:Integer}
        isempty(cols) && throw(ArgumentError("FastCSV: `cols` must not be empty"))
        sel = Vector{Int64}(undef, length(cols))
        out_names = Vector{String}(undef, length(cols))
        for (j, c) in enumerate(cols)
            ci = Int(c)
            (1 <= ci <= file_ncols) || throw(
                ArgumentError("FastCSV: column index $ci out of range 1:$file_ncols")
            )
            sel[j] = Int64(ci - 1)
            out_names[j] = all_names[ci]
        end
        return sel, out_names
    elseif cols isa AbstractVector{<:AbstractString}
        has_header || throw(ArgumentError("FastCSV: selecting columns by name requires `header=true`"))
        isempty(cols) && throw(ArgumentError("FastCSV: `cols` must not be empty"))
        name_to_idx = Dict{String,Int}(name => i for (i, name) in enumerate(all_names))
        sel = Vector{Int64}(undef, length(cols))
        out_names = Vector{String}(undef, length(cols))
        for (j, raw_name) in enumerate(cols)
            name = String(raw_name)
            idx = get(name_to_idx, name, 0)
            idx == 0 && throw(
                ArgumentError("FastCSV: column name $(repr(name)) not found in header $all_names")
            )
            sel[j] = Int64(idx - 1)
            out_names[j] = name
        end
        return sel, out_names
    else
        throw(ArgumentError("FastCSV: `cols` must be `nothing`, integer indices, or column names"))
    end
end

_read_fn_ptr(::Type{Float64})::Ptr{Cvoid} = _READ_F64_EX[]
_read_fn_ptr(::Type{Float32})::Ptr{Cvoid} = _READ_F32_EX[]
_read_fn_ptr(::Type{Int64})::Ptr{Cvoid} = _READ_I64_EX[]

_write_fn_ptr(::Type{Float64})::Ptr{Cvoid} = _WRITE_F64[]
_write_fn_ptr(::Type{Float32})::Ptr{Cvoid} = _WRITE_F32[]
_write_fn_ptr(::Type{Int64})::Ptr{Cvoid} = _WRITE_I64[]

_chunk_read_fn_ptr(::Type{Float64})::Ptr{Cvoid} = _CHUNK_READ_F64[]
_chunk_read_fn_ptr(::Type{Float32})::Ptr{Cvoid} = _CHUNK_READ_F32[]
_chunk_read_fn_ptr(::Type{Int64})::Ptr{Cvoid} = _CHUNK_READ_I64[]

"""
    csv_shape(path; delim=',', header=true) -> (nrows, ncols)

Inspect a delimited numeric text file and return its data dimensions without
allocating the output matrix.

# Arguments
- `path::AbstractString`: Path to the CSV file.
- `delim::Char=','`: Single-byte ASCII field delimiter.
- `header::Bool=true`: Whether the first non-blank line holds column names.

# Throws
- `ArgumentError` if `delim` is not ASCII.
- [`FastCSVError`](@ref) on I/O, empty-file, ragged-row, or buffer-limit errors.

# Examples
```julia
nrows, ncols = csv_shape("measurements.csv"; delim=';')
```
"""
function csv_shape(path::AbstractString; delim::Char=',', header::Bool=true)::Tuple{Int,Int}
    d = _validate_delim(delim)
    _ensure_loaded()
    p = String(path)
    hh = Int32(header ? 1 : 0)
    nrows = Ref{Int64}(0)
    ncols = Ref{Int64}(0)
    rc = ccall(
        _SHAPE_FN[], Int32,
        (Cstring, UInt8, Int32, Ptr{Int64}, Ptr{Int64}),
        p, d, hh, nrows, ncols,
    )
    _check_rc(rc, p)
    return (Int(nrows[]), Int(ncols[]))
end

"""
    read_matrix(path; delim=',', header=true, T=Float64, cols=nothing, threads=1) -> (Matrix{T}, Vector{String})

Stream a delimited numeric CSV file directly into a column-major `Matrix{T}`
via the native Zig SIMD parser.

Blank lines and an optional leading UTF-8 BOM are ignored. For floating-point
types (`Float64`, `Float32`), empty tokens and `NA`, `NaN`, or `nan` are
decoded as `NaN`. For `Int64`, every selected field must parse as a base-10
integer. When `header=false`, generated column names `["col1", ..., "colN"]`
are returned.

# Arguments
- `path::AbstractString`: Path to the CSV file.
- `delim::Char=','`: Single-byte ASCII field delimiter.
- `header::Bool=true`: Whether the first non-blank line holds column names.
- `T::Type=Float64`: Element type (`Float64`, `Float32`, or `Int64`).
- `cols=nothing`: Optional 1-based column indices or header names to load
  (supports subsets, reordering, and repeated columns). Unselected columns are
  skipped without numeric parsing.
- `threads::Integer=1`: Number of parser threads on POSIX `mmap` files larger
  than 256 KiB (clamped to `1:8` in native code).

# Throws
- `ArgumentError` on non-ASCII `delim`, invalid `threads`, or invalid `cols`.
- [`FastCSVError`](@ref) on I/O, empty-file, ragged-row, parse, or buffer errors.

# Examples
```julia
mat, names = read_matrix("measurements.csv")
mat32, _ = read_matrix("measurements.csv"; T=Float32, cols=[1, 4], threads=2)
ids, _ = read_matrix("ids.tsv"; delim='\\t', header=false, T=Int64)
```
"""
function read_matrix(
    path::AbstractString;
    delim::Char=',',
    header::Bool=true,
    T::Type{V}=Float64,
    cols=nothing,
    threads::Integer=1,
)::Tuple{Matrix{V},Vector{String}} where {V<:SupportedValue}
    d = _validate_delim(delim)
    threads >= 1 || throw(ArgumentError("FastCSV: `threads` must be >= 1; got $threads"))
    if V === String
        p = String(path)
        _ensure_loaded()
        out_names, col_vecs = _read_table_vectors(p, d, delim, header, String, cols)
        nrows = isempty(col_vecs) ? 0 : length(col_vecs[1])
        ncols = length(col_vecs)
        mat = Matrix{String}(undef, nrows, ncols)
        for j in 1:ncols
            cv = col_vecs[j]::Vector{String}
            @inbounds for r in 1:nrows
                mat[r, j] = cv[r]
            end
        end
        return mat, out_names
    end
    _ensure_loaded()
    p = String(path)
    hh = Int32(header ? 1 : 0)
    nrows_ref = Ref{Int64}(0)
    ncols_ref = Ref{Int64}(0)
    rc = ccall(
        _SHAPE_FN[], Int32,
        (Cstring, UInt8, Int32, Ptr{Int64}, Ptr{Int64}),
        p, d, hh, nrows_ref, ncols_ref,
    )
    _check_rc(rc, p)

    nrows = Int(nrows_ref[])
    file_ncols = Int(ncols_ref[])
    all_names = _read_header(p, delim, header, file_ncols)
    sel, out_names = _resolve_cols(cols, all_names, file_ncols, header)
    out_ncols = isempty(sel) ? file_ncols : length(sel)

    mat = Matrix{V}(undef, nrows, out_ncols)
    fn = _read_fn_ptr(V)
    rc2 = GC.@preserve sel ccall(
        fn, Int32,
        (Cstring, UInt8, Int32, Ptr{V}, Int64, Int64, Int32, Ptr{Int64}, Int64, Int32),
        p, d, hh, mat, Int64(nrows), Int64(file_ncols), Int32(1),
        isempty(sel) ? Ptr{Int64}(C_NULL) : pointer(sel), Int64(length(sel)), Int32(min(Int(threads), 8)),
    )
    _check_rc(rc2, p)
    return mat, out_names
end

"""
    read_columns(path; delim=',', header=true, T=Float64, cols=nothing, threads=1) -> Dict{String, Vector{T}}

Read a delimited numeric CSV file and return a dictionary mapping each selected
column name to its `Vector{T}` data.

# Arguments
- `path::AbstractString`: Path to the CSV file.
- `delim::Char=','`: Single-byte ASCII field delimiter.
- `header::Bool=true`: Whether the first non-blank line holds column names.
- `T::Type=Float64`: Element type (`Float64`, `Float32`, or `Int64`).
- `cols=nothing`: Optional 1-based column indices or header names to load.
- `threads::Integer=1`: Number of parser threads on POSIX `mmap` files.

# Throws
- `ArgumentError` on non-ASCII `delim`, invalid `threads`, or invalid `cols`.
- [`FastCSVError`](@ref) on I/O, empty-file, ragged-row, parse, or buffer errors.

# Examples
```julia
cols = read_columns("measurements.csv"; cols=["time", "signal"])
t = cols["time"]
```
"""
function read_columns(
    path::AbstractString;
    delim::Char=',',
    header::Bool=true,
    T::Type{V}=Float64,
    cols=nothing,
    threads::Integer=1,
)::Dict{String,Vector{V}} where {V<:SupportedValue}
    mat, names = read_matrix(path; delim, header, T, cols, threads)
    return Dict{String,Vector{V}}(names[j] => mat[:, j] for j in eachindex(names))
end

"""
    CSVChunks{V}

Streaming out-of-core iterator returned by [`eachchunk`](@ref), yielding
`(chunk::Matrix{V}, names::Vector{String})` tuples of at most `chunk_rows` rows.

Always close via `close(chunks)` or use the `eachchunk(path) do chunks ... end`
do-block form so the underlying file descriptor is released deterministically.
"""
mutable struct CSVChunks{V<:SupportedNumeric}
    handle::Ptr{Cvoid}
    path::String
    names::Vector{String}
    sel::Vector{Int64}
    chunk_rows::Int
    out_ncols::Int
    closed::Bool
end

Base.IteratorSize(::Type{<:CSVChunks}) = Base.SizeUnknown()
Base.eltype(::Type{CSVChunks{V}}) where {V} = Tuple{Matrix{V},Vector{String}}

function Base.close(ch::CSVChunks)
    if !ch.closed && ch.handle != C_NULL
        ccall(_CHUNK_CLOSE[], Cvoid, (Ptr{Cvoid},), ch.handle)
        ch.handle = C_NULL
        ch.closed = true
    end
    return nothing
end

function Base.iterate(ch::CSVChunks{V}, state=nothing) where {V<:SupportedNumeric}
    ch.closed && return nothing
    buf = Matrix{V}(undef, ch.chunk_rows, ch.out_ncols)
    rows_ref = Ref{Int64}(0)
    fn = _chunk_read_fn_ptr(V)
    sel = ch.sel
    rc = GC.@preserve sel ccall(
        fn, Int32,
        (Ptr{Cvoid}, Ptr{V}, Int64, Int32, Ptr{Int64}, Int64, Ptr{Int64}),
        ch.handle, buf, Int64(ch.chunk_rows), Int32(1),
        isempty(sel) ? Ptr{Int64}(C_NULL) : pointer(sel), Int64(length(sel)), rows_ref,
    )
    if rc != 0
        close(ch)
        _check_rc(rc, ch.path)
    end
    n = Int(rows_ref[])
    if n == 0
        close(ch)
        return nothing
    end
    chunk = n == ch.chunk_rows ? buf : buf[1:n, :]
    return ((chunk, ch.names), nothing)
end

"""
    eachchunk(path; chunk_rows=50_000, delim=',', header=true, T=Float64, cols=nothing) -> CSVChunks{T}
    eachchunk(f, path; chunk_rows=50_000, delim=',', header=true, T=Float64, cols=nothing)

Stream a large numeric CSV file out-of-core in fixed-size column-major batches
without mapping or allocating the whole file at once.

Each iteration yields `(mat::Matrix{T}, names::Vector{String})` containing up
to `chunk_rows` rows (the final chunk is sliced to the actual remaining row
count). Prefer the do-block form `eachchunk(path; ...) do chunks ... end` to
ensure the underlying file handle is closed even on early exits or errors.

# Arguments
- `path::AbstractString`: Path to the CSV file.
- `chunk_rows::Integer=50_000`: Maximum rows per yielded matrix batch.
- `delim::Char=','`: Single-byte ASCII field delimiter.
- `header::Bool=true`: Whether the first non-blank line holds column names.
- `T::Type=Float64`: Element type (`Float64`, `Float32`, or `Int64`).
- `cols=nothing`: Optional 1-based column indices or header names to load.

# Examples
```julia
total = eachchunk("big.csv"; chunk_rows=10_000) do chunks
    acc = 0.0
    for (batch, _) in chunks
        acc += sum(batch)
    end
    acc
end
```
"""
function eachchunk(
    path::AbstractString;
    chunk_rows::Integer=50_000,
    delim::Char=',',
    header::Bool=true,
    T::Type{V}=Float64,
    cols=nothing,
)::CSVChunks{V} where {V<:SupportedNumeric}
    d = _validate_delim(delim)
    chunk_rows >= 1 || throw(ArgumentError("FastCSV: `chunk_rows` must be >= 1; got $chunk_rows"))
    _ensure_loaded()
    p = String(path)
    hh = Int32(header ? 1 : 0)
    file_ncols_ref = Ref{Int64}(0)
    rc_ref = Ref{Int32}(0)
    handle = ccall(
        _CHUNK_OPEN[], Ptr{Cvoid},
        (Cstring, UInt8, Int32, Ptr{Int64}, Ptr{Int32}),
        p, d, hh, file_ncols_ref, rc_ref,
    )
    if handle == C_NULL
        _check_rc(rc_ref[], p)
        throw(FastCSVError(Int32(-1), p, "failed to open chunk reader"))
    end
    file_ncols = Int(file_ncols_ref[])
    sel, out_names = try
        all_names = _read_header(p, delim, header, file_ncols)
        _resolve_cols(cols, all_names, file_ncols, header)
    catch
        ccall(_CHUNK_CLOSE[], Cvoid, (Ptr{Cvoid},), handle)
        rethrow()
    end
    out_ncols = isempty(sel) ? file_ncols : length(sel)
    ch = CSVChunks{V}(handle, p, out_names, sel, Int(chunk_rows), out_ncols, false)
    finalizer(close, ch)
    return ch
end

function eachchunk(f::Function, path::AbstractString; kwargs...)
    ch = eachchunk(path; kwargs...)
    try
        return f(ch)
    finally
        close(ch)
    end
end

"""
    write_matrix(path, mat; delim=',', header=nothing) -> String

Write a numeric matrix (`Float64`, `Float32`, or `Int64`) to a delimited text
file using the native Zig 64 KiB buffered writer, returning `String(path)`.

Non-finite floating-point values are written as `NaN`, `Inf`, and `-Inf` so
they round-trip cleanly through [`read_matrix`](@ref). Non-contiguous matrix
views or transposes are materialised to a contiguous column-major buffer before
writing.

# Arguments
- `path::AbstractString`: Destination file path.
- `mat::AbstractMatrix{T}`: Matrix with element type `Float64`, `Float32`, or
  `Int64`.
- `delim::Char=','`: Single-byte ASCII field delimiter.
- `header=nothing`: Optional collection of column names matching `size(mat, 2)`.
  Fields containing `delim`, `"`, `\\n`, or `\\r` are RFC 4180 quoted.

# Throws
- `ArgumentError` if `delim` is not ASCII or `length(header) != size(mat, 2)`.
- [`FastCSVError`](@ref) on I/O or shape errors.

# Examples
```julia
write_matrix("out.csv", mat; header=["x", "y"])
write_matrix("out.tsv", mat'; delim='\\t')
```
"""
function write_matrix(
    path::AbstractString,
    mat::AbstractMatrix{V};
    delim::Char=',',
    header=nothing,
)::String where {V<:SupportedNumeric}
    d = _validate_delim(delim)
    _ensure_loaded()
    p = String(path)
    nrows, ncols = size(mat)
    header_line = if header === nothing
        nothing
    else
        length(header) == ncols || throw(
            ArgumentError("FastCSV: header length $(length(header)) does not match matrix columns $ncols")
        )
        join((_quote_header_field(string(h), delim) for h in header), delim)
    end
    buf = mat isa Matrix{V} ? mat : Matrix{V}(mat)
    fn = _write_fn_ptr(V)
    rc = GC.@preserve buf header_line ccall(
        fn, Int32,
        (Cstring, UInt8, Ptr{UInt8}, Ptr{V}, Int64, Int64, Int32),
        p, d,
        header_line === nothing ? Ptr{UInt8}(C_NULL) : pointer(codeunits(header_line)),
        buf, Int64(nrows), Int64(ncols), Int32(1),
    )
    _check_rc(rc, p)
    return p
end

# =========================================================================
# Mixed-column / string table API (NamedTuple & Dict)
# =========================================================================

_jl_type_to_code(::Type{Float64})::Int32 = _TYPE_F64
_jl_type_to_code(::Type{Float32})::Int32 = _TYPE_F32
_jl_type_to_code(::Type{Int64})::Int32 = _TYPE_I64
_jl_type_to_code(::Type{String})::Int32 = _TYPE_STR
_jl_type_to_code(T::Type) = throw(ArgumentError("FastCSV: unsupported column type $T (supported: Float64, Float32, Int64, String)"))

function _code_to_jl_type(code::Int32)::DataType
    code == _TYPE_F64 && return Float64
    code == _TYPE_F32 && return Float32
    code == _TYPE_I64 && return Int64
    code == _TYPE_STR && return String
    error("FastCSV: unknown column type code $code")
end

function _disambiguate_names(names::Vector{String})::Tuple{Vararg{Symbol}}
    seen = Dict{String,Int}()
    syms = Vector{Symbol}(undef, length(names))
    for (i, raw) in enumerate(names)
        base = isempty(raw) ? "col$i" : raw
        n = get(seen, base, 0) + 1
        seen[base] = n
        final_name = n == 1 ? base : "$(base)_$n"
        while n > 1 && haskey(seen, final_name)
            n += 1
            seen[base] = n
            final_name = "$(base)_$n"
        end
        if final_name != base
            seen[final_name] = 1
        end
        syms[i] = Symbol(final_name)
    end
    return Tuple(syms)
end

function _build_req_types(types, all_names::Vector{String}, max_cols::Int, has_header::Bool)::Vector{Int32}
    req = fill(_TYPE_AUTO, max_cols)
    if types === nothing
        return req
    elseif types isa Type
        fill!(req, _jl_type_to_code(types))
        return req
    elseif types isa AbstractVector
        length(types) <= max_cols || throw(ArgumentError("FastCSV: `types` vector longer than column count"))
        for (i, T) in enumerate(types)
            req[i] = _jl_type_to_code(T)
        end
        return req
    elseif types isa AbstractDict
        name_to_idx = has_header ? Dict{String,Int}(nm => i for (i, nm) in enumerate(all_names)) : Dict{String,Int}()
        for (k, T) in types
            code = _jl_type_to_code(T)
            if k isa Integer
                ki = Int(k)
                (1 <= ki <= max_cols) || throw(ArgumentError("FastCSV: column index $ki out of range 1:$max_cols"))
                req[ki] = code
            elseif k isa AbstractString
                has_header || throw(ArgumentError("FastCSV: column-name `types` overrides require `header=true`"))
                idx = get(name_to_idx, String(k), 0)
                idx == 0 && throw(ArgumentError("FastCSV: column name $(repr(String(k))) not found in header $all_names"))
                req[idx] = code
            else
                throw(ArgumentError("FastCSV: `types` dict keys must be column names or integer indices"))
            end
        end
        return req
    else
        throw(ArgumentError("FastCSV: `types` must be `nothing`, a DataType, a Vector, or a Dict"))
    end
end

function _unpack_strings(bytes::Vector{UInt8}, offsets::Vector{Int64}, nrows::Int)::Vector{String}
    out = Vector{String}(undef, nrows)
    GC.@preserve bytes begin
        base_ptr = isempty(bytes) ? Ptr{UInt8}(C_NULL) : pointer(bytes)
        @inbounds for r in 1:nrows
            s0 = Int(offsets[r])
            s1 = Int(offsets[r + 1])
            len = s1 - s0
            out[r] = len == 0 ? "" : Base.unsafe_string(base_ptr + s0, len)
        end
    end
    return out
end

function _pack_strings(vec::AbstractVector)::Tuple{Vector{UInt8},Vector{Int64}}
    nrows = length(vec)
    total = 0
    for s in vec
        total += ncodeunits(String(s))
    end
    bytes = Vector{UInt8}(undef, total)
    offsets = Vector{Int64}(undef, nrows + 1)
    offsets[1] = 0
    pos = 1
    for r in 1:nrows
        cu = codeunits(String(vec[r]))
        len = length(cu)
        if len > 0
            copyto!(bytes, pos, cu, 1, len)
            pos += len
        end
        offsets[r + 1] = Int64(pos - 1)
    end
    return bytes, offsets
end

function _read_table_vectors(
    p::String,
    d::UInt8,
    delim::Char,
    has_header::Bool,
    types,
    cols,
)::Tuple{Vector{String},Vector{Vector}}
    header_names = has_header ? _read_header(p, delim, true, 0) : String[]
    max_cols = has_header ? max(length(header_names), 1) : 256
    if types isa AbstractVector
        max_cols = max(max_cols, length(types))
    end

    nrows = 0
    file_ncols = 0
    out_types = Int32[]
    str_bytes = Int64[]
    while true
        req_types = _build_req_types(types, header_names, max_cols, has_header)
        out_types = zeros(Int32, max_cols)
        str_bytes = zeros(Int64, max_cols)
        nr_ref = Ref{Int64}(0)
        nc_ref = Ref{Int64}(0)
        rc = GC.@preserve req_types out_types str_bytes ccall(
            _TABLE_INSPECT[], Int32,
            (Cstring, UInt8, Int32, Ptr{Int32}, Ptr{Int64}, Ptr{Int64}, Ptr{Int32}, Int64, Ptr{Int64}),
            p, d, Int32(has_header ? 1 : 0),
            req_types, nr_ref, nc_ref, out_types, Int64(max_cols), str_bytes,
        )
        if rc == -4 && !has_header && max_cols < 65536
            max_cols *= 2
            continue
        end
        _check_rc(rc, p)
        nrows = Int(nr_ref[])
        file_ncols = Int(nc_ref[])
        break
    end

    all_names = has_header ? header_names[1:file_ncols] : ["col$i" for i in 1:file_ncols]
    sel, out_names = _resolve_cols(cols, all_names, file_ncols, has_header)
    out_ncols = isempty(sel) ? file_ncols : length(sel)

    sel_types = Vector{Int32}(undef, out_ncols)
    num_vecs = Vector{Any}(undef, out_ncols)
    num_ptrs = fill(Ptr{Cvoid}(C_NULL), out_ncols)
    str_byte_vecs = Vector{Any}(undef, out_ncols)
    str_off_vecs = Vector{Any}(undef, out_ncols)
    str_byte_ptrs = fill(Ptr{UInt8}(C_NULL), out_ncols)
    str_off_ptrs = fill(Ptr{Int64}(C_NULL), out_ncols)

    for j in 1:out_ncols
        src_c = isempty(sel) ? j : (Int(sel[j]) + 1)
        code = out_types[src_c]
        sel_types[j] = code
        if code == _TYPE_F64
            v = Vector{Float64}(undef, nrows)
            num_vecs[j] = v
            num_ptrs[j] = Ptr{Cvoid}(pointer(v))
        elseif code == _TYPE_F32
            v = Vector{Float32}(undef, nrows)
            num_vecs[j] = v
            num_ptrs[j] = Ptr{Cvoid}(pointer(v))
        elseif code == _TYPE_I64
            v = Vector{Int64}(undef, nrows)
            num_vecs[j] = v
            num_ptrs[j] = Ptr{Cvoid}(pointer(v))
        elseif code == _TYPE_STR
            nb = Int(str_bytes[src_c])
            bv = Vector{UInt8}(undef, nb)
            ov = Vector{Int64}(undef, nrows + 1)
            ov[1] = 0
            str_byte_vecs[j] = bv
            str_off_vecs[j] = ov
            str_byte_ptrs[j] = nb == 0 ? Ptr{UInt8}(C_NULL) : pointer(bv)
            str_off_ptrs[j] = pointer(ov)
        end
    end

    rc2 = GC.@preserve sel sel_types num_vecs num_ptrs str_byte_vecs str_off_vecs str_byte_ptrs str_off_ptrs ccall(
        _TABLE_READ[], Int32,
        (
            Cstring, UInt8, Int32, Int64, Int64,
            Ptr{Int64}, Int64, Ptr{Int32},
            Ptr{Ptr{Cvoid}}, Ptr{Ptr{UInt8}}, Ptr{Ptr{Int64}},
        ),
        p, d, Int32(has_header ? 1 : 0), Int64(nrows), Int64(file_ncols),
        isempty(sel) ? Ptr{Int64}(C_NULL) : pointer(sel), Int64(length(sel)), sel_types,
        num_ptrs, str_byte_ptrs, str_off_ptrs,
    )
    _check_rc(rc2, p)

    col_vecs = Vector{Vector}(undef, out_ncols)
    for j in 1:out_ncols
        code = sel_types[j]
        if code == _TYPE_STR
            col_vecs[j] = _unpack_strings(str_byte_vecs[j]::Vector{UInt8}, str_off_vecs[j]::Vector{Int64}, nrows)
        else
            col_vecs[j] = num_vecs[j]::Vector
        end
    end
    return out_names, col_vecs
end

"""
    read_table(path; delim=',', header=true, types=nothing, cols=nothing) -> NamedTuple

Read a mixed-type delimited file (supporting single-line RFC 4180 quoted
strings and UTF-8 text) directly into a column-oriented `NamedTuple` of typed
vectors (`Vector{Float64}`, `Vector{Float32}`, `Vector{Int64}`, or
`Vector{String}`).

Column types are inferred automatically in one native Zig pass when
`types=nothing`:
- Integer tokens infer `Int64`, promoting to `Float64` on floats/`NA`/`NaN`/`Inf`.
- Quoted tokens (including `""`) or non-numeric text promote the column to
  `String`.
- All-empty columns resolve to `Float64` filled with `NaN`.

Duplicate header names are disambiguated automatically (`name`, `name_2`, ...).

# Arguments
- `path::AbstractString`: Path to the CSV file.
- `delim::Char=','`: Single-byte ASCII field delimiter.
- `header::Bool=true`: Whether the first non-blank line holds column names.
- `types=nothing`: Optional override: a single `DataType` (`Float64`,
  `Float32`, `Int64`, or `String`), a `Vector` of types matching file columns,
  or a `Dict` mapping column names or 1-based indices to types.
- `cols=nothing`: Optional 1-based column indices or header names to load.

# Examples
```julia
tbl = read_table("records.csv")
tbl_str = read_table("records.csv"; types=String)
sub = read_table("records.csv"; cols=["id", "name"], types=Dict("id" => Int64))
```
"""
function read_table(
    path::AbstractString;
    delim::Char=',',
    header::Bool=true,
    types=nothing,
    cols=nothing,
)
    d = _validate_delim(delim)
    _ensure_loaded()
    out_names, col_vecs = _read_table_vectors(String(path), d, delim, header, types, cols)
    syms = _disambiguate_names(out_names)
    return NamedTuple{syms}(Tuple(col_vecs))
end

function _normalize_table_input(table, header)
    if table isa NamedTuple
        raw_names = header === nothing ? [String(k) for k in keys(table)] : [string(h) for h in header]
        cols = Any[table[i] for i in 1:length(table)]
        return raw_names, cols
    elseif table isa AbstractDict
        pairs_list = collect(pairs(table))
        raw_names = header === nothing ? [string(first(kv)) for kv in pairs_list] : [string(h) for h in header]
        cols = Any[last(kv) for kv in pairs_list]
        return raw_names, cols
    elseif table isa AbstractVector{<:Pair}
        raw_names = header === nothing ? [string(first(kv)) for kv in table] : [string(h) for h in header]
        cols = Any[last(kv) for kv in table]
        return raw_names, cols
    else
        throw(ArgumentError("FastCSV: `table` must be a NamedTuple, Dict, or Vector{Pair} of columns"))
    end
end

"""
    write_table(path, table; delim=',', header=nothing) -> String

Write a mixed-type column table (`NamedTuple`, `Dict`, or `Vector{Pair}` of
equal-length `Float64`, `Float32`, `Int64`, or `AbstractString` vectors) to a
delimited text file using the native Zig 64 KiB buffered writer, returning
`String(path)`.

String fields containing `delim`, `"`, `\\n`, or `\\r` are RFC 4180 quoted
automatically (with `"` escaped as `""`). Non-finite floats are written as
`NaN`, `Inf`, and `-Inf`.

# Examples
```julia
write_table("out.csv", (id=[1, 2], name=["alpha", "beta, \"two\""], val=[1.5, NaN]))
```
"""
function write_table(
    path::AbstractString,
    table;
    delim::Char=',',
    header=nothing,
)::String
    d = _validate_delim(delim)
    _ensure_loaded()
    p = String(path)

    raw_names, cols = _normalize_table_input(table, header)
    ncols = length(cols)
    ncols > 0 || throw(ArgumentError("FastCSV: `table` must have at least one column"))
    length(raw_names) == ncols || throw(
        ArgumentError("FastCSV: header length $(length(raw_names)) does not match column count $ncols")
    )
    nrows = length(cols[1])
    for j in 2:ncols
        length(cols[j]) == nrows || throw(ArgumentError("FastCSV: all columns in `table` must have equal length"))
    end

    col_types = Vector{Int32}(undef, ncols)
    num_vecs = Vector{Any}(undef, ncols)
    num_ptrs = fill(Ptr{Cvoid}(C_NULL), ncols)
    str_byte_vecs = Vector{Any}(undef, ncols)
    str_off_vecs = Vector{Any}(undef, ncols)
    str_byte_ptrs = fill(Ptr{UInt8}(C_NULL), ncols)
    str_off_ptrs = fill(Ptr{Int64}(C_NULL), ncols)

    for j in 1:ncols
        col = cols[j]
        T = eltype(col)
        if T === Float64
            v = col isa Vector{Float64} ? col : Vector{Float64}(col)
            col_types[j] = _TYPE_F64
            num_vecs[j] = v
            num_ptrs[j] = Ptr{Cvoid}(pointer(v))
        elseif T === Float32
            v = col isa Vector{Float32} ? col : Vector{Float32}(col)
            col_types[j] = _TYPE_F32
            num_vecs[j] = v
            num_ptrs[j] = Ptr{Cvoid}(pointer(v))
        elseif T === Int64
            v = col isa Vector{Int64} ? col : Vector{Int64}(col)
            col_types[j] = _TYPE_I64
            num_vecs[j] = v
            num_ptrs[j] = Ptr{Cvoid}(pointer(v))
        elseif T <: AbstractString
            bv, ov = _pack_strings(col)
            col_types[j] = _TYPE_STR
            str_byte_vecs[j] = bv
            str_off_vecs[j] = ov
            str_byte_ptrs[j] = isempty(bv) ? Ptr{UInt8}(C_NULL) : pointer(bv)
            str_off_ptrs[j] = pointer(ov)
        else
            throw(ArgumentError("FastCSV: unsupported column eltype $T for column $(raw_names[j])"))
        end
    end

    header_line = join((_quote_header_field(nm, delim) for nm in raw_names), delim)
    rc = GC.@preserve header_line col_types num_vecs num_ptrs str_byte_vecs str_off_vecs str_byte_ptrs str_off_ptrs ccall(
        _TABLE_WRITE[], Int32,
        (
            Cstring, UInt8, Ptr{UInt8}, Int64, Int64,
            Ptr{Int32}, Ptr{Ptr{Cvoid}}, Ptr{Ptr{UInt8}}, Ptr{Ptr{Int64}},
        ),
        p, d, pointer(codeunits(header_line)), Int64(nrows), Int64(ncols),
        col_types, num_ptrs, str_byte_ptrs, str_off_ptrs,
    )
    _check_rc(rc, p)
    return p
end

end # module
