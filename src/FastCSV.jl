"""
    FastCSV

Zero-dependency, SIMD-accelerated streaming numeric CSV loader and writer for
Julia, backed by a compact native Zig shared library (`native/fast_csv.zig`).

`FastCSV` uses `@Vector(16, u8)` byte scanning, zero-copy POSIX `mmap` with
optional multithreaded chunk parsing, and ISO C89 `FILE` fallback (including
Windows) to read delimited numeric files directly into pre-allocated,
column-major `Matrix{Float64}`, `Matrix{Float32}`, or `Matrix{Int64}` arrays
without loading `CSV.jl` or `DataFrames.jl`.

# Exports
- [`read_matrix`](@ref)
- [`read_columns`](@ref)
- [`write_matrix`](@ref)
- [`csv_shape`](@ref)
- [`FastCSVError`](@ref)
- [`library_path`](@ref)
- [`is_built`](@ref)
- [`build!`](@ref)
"""
module FastCSV

using Libdl

export FastCSVError,
    read_matrix,
    read_columns,
    write_matrix,
    csv_shape,
    library_path,
    is_built,
    build!

const SupportedValue = Union{Float64,Float32,Int64}

const _HANDLE = Ref{Ptr{Cvoid}}(C_NULL)
const _LOADED_PATH = Ref{String}("")
const _SHAPE_FN = Ref{Ptr{Cvoid}}(C_NULL)
const _READ_F64_EX = Ref{Ptr{Cvoid}}(C_NULL)
const _READ_F32_EX = Ref{Ptr{Cvoid}}(C_NULL)
const _READ_I64_EX = Ref{Ptr{Cvoid}}(C_NULL)
const _WRITE_F64 = Ref{Ptr{Cvoid}}(C_NULL)
const _WRITE_F32 = Ref{Ptr{Cvoid}}(C_NULL)
const _WRITE_I64 = Ref{Ptr{Cvoid}}(C_NULL)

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
    end
    return nothing
end

"""
    build!(; force=false) -> String

Build the native Zig shared library via `deps/build.jl` when it is missing or
when `force=true`, reload state safely, and return [`library_path`](@ref).

# Throws
- `ErrorException` if the `zig` compiler cannot be found or compilation fails.
"""
function build!(; force::Bool=false)::String
    _reset_handle!()
    if force || !is_built()
        build_script = normpath(joinpath(@__DIR__, "..", "deps", "build.jl"))
        include_module = Module(:FastCSVBuild)
        Base.include(include_module, build_script)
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
        "Run `FastCSV.build!()` or `Pkg.build(\"FastCSV\")` with Zig installed."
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

function _read_fn_ptr(::Type{Float64})::Ptr{Cvoid}
    return _READ_F64_EX[]
end
function _read_fn_ptr(::Type{Float32})::Ptr{Cvoid}
    return _READ_F32_EX[]
end
function _read_fn_ptr(::Type{Int64})::Ptr{Cvoid}
    return _READ_I64_EX[]
end

function _write_fn_ptr(::Type{Float64})::Ptr{Cvoid}
    return _WRITE_F64[]
end
function _write_fn_ptr(::Type{Float32})::Ptr{Cvoid}
    return _WRITE_F32[]
end
function _write_fn_ptr(::Type{Int64})::Ptr{Cvoid}
    return _WRITE_I64[]
end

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
)::String where {V<:SupportedValue}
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

end # module
