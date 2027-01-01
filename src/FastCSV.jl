"""
    FastCSV

Zero-dependency streaming numeric CSV loader for Julia, backed by a compact
native Zig shared library (`native/fast_csv.zig`).

`FastCSV` reads delimited numeric files directly into a pre-allocated,
column-major `Matrix{Float64}` without loading `CSV.jl` or `DataFrames.jl`,
keeping both time-to-first-read and GC allocation overhead minimal.

# Exports
- [`read_matrix`](@ref)
- [`read_columns`](@ref)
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
    csv_shape,
    library_path,
    is_built,
    build!

const _HANDLE = Ref{Ptr{Cvoid}}(C_NULL)
const _LOADED_PATH = Ref{String}("")
const _SHAPE_FN = Ref{Ptr{Cvoid}}(C_NULL)
const _READ_FN = Ref{Ptr{Cvoid}}(C_NULL)

const _UTF8_BOM = UInt8[0xEF, 0xBB, 0xBF]

"""
    FastCSVError(code, path, message) <: Exception

Exception thrown when the native Zig CSV parser encounters an I/O, formatting,
or shape error.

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
        _READ_FN[] = C_NULL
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
    _READ_FN[] = Libdl.dlsym(h, :fast_csv_read_f64)
    return nothing
end

function _validate_delim(delim::Char)::UInt8
    isascii(delim) || throw(ArgumentError("FastCSV delimiter must be ASCII; got $(repr(delim))"))
    return UInt8(delim)
end

function _check_rc(rc::Int32, path::String)
    rc == 0 && return nothing
    msg = if rc == -1
        "failed to open or read file"
    elseif rc == -2
        "empty CSV file or no numeric data rows"
    elseif rc == -3
        "ragged row or shape mismatch"
    elseif rc == -4
        "failed to parse numeric field as Float64"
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

function _unquote_field(s::AbstractString)::String
    trimmed = strip(s)
    if length(trimmed) >= 2 && startswith(trimmed, '"') && endswith(trimmed, '"')
        inner = SubString(trimmed, nextind(trimmed, firstindex(trimmed)), prevind(trimmed, lastindex(trimmed)))
        return replace(String(inner), "\"\"" => "\"")
    end
    return String(trimmed)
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
            return [_unquote_field(part) for part in split(clean, delim)]
        end
        return ["col$i" for i in 1:ncols]
    end
    return names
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
    read_matrix(path; delim=',', header=true) -> (Matrix{Float64}, Vector{String})

Stream a delimited numeric CSV file directly into a column-major
`Matrix{Float64}` via the native Zig parser.

Blank lines and an optional leading UTF-8 BOM are ignored. Empty tokens and
`NA`, `NaN`, or `nan` are decoded as `NaN`. When `header=false`, generated
column names `["col1", ..., "colN"]` are returned.

# Arguments
- `path::AbstractString`: Path to the CSV file.
- `delim::Char=','`: Single-byte ASCII field delimiter.
- `header::Bool=true`: Whether the first non-blank line holds column names.

# Throws
- `ArgumentError` if `delim` is not ASCII.
- [`FastCSVError`](@ref) on I/O, empty-file, ragged-row, parse, or buffer errors.

# Examples
```julia
mat, names = read_matrix("measurements.csv")
mat_tsv, _ = read_matrix("table.tsv"; delim='\\t', header=false)
```
"""
function read_matrix(
    path::AbstractString;
    delim::Char=',',
    header::Bool=true,
)::Tuple{Matrix{Float64},Vector{String}}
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

    mat = Matrix{Float64}(undef, Int(nrows[]), Int(ncols[]))
    rc2 = ccall(
        _READ_FN[], Int32,
        (Cstring, UInt8, Int32, Ptr{Float64}, Int64, Int64, Int32),
        p, d, hh, mat, nrows[], ncols[], Int32(1),
    )
    _check_rc(rc2, p)
    names = _read_header(p, delim, header, Int(ncols[]))
    return mat, names
end

"""
    read_columns(path; delim=',', header=true) -> Dict{String, Vector{Float64}}

Read a delimited numeric CSV file and return a dictionary mapping each column
name to its `Vector{Float64}` data.

# Arguments
- `path::AbstractString`: Path to the CSV file.
- `delim::Char=','`: Single-byte ASCII field delimiter.
- `header::Bool=true`: Whether the first non-blank line holds column names.

# Throws
- `ArgumentError` if `delim` is not ASCII.
- [`FastCSVError`](@ref) on I/O, empty-file, ragged-row, parse, or buffer errors.

# Examples
```julia
cols = read_columns("measurements.csv")
t = cols["time"]
```
"""
function read_columns(
    path::AbstractString;
    delim::Char=',',
    header::Bool=true,
)::Dict{String,Vector{Float64}}
    mat, names = read_matrix(path; delim, header)
    return Dict{String,Vector{Float64}}(names[j] => mat[:, j] for j in eachindex(names))
end

end # module
