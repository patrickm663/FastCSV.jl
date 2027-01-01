using Downloads
using Libdl
using SHA

function find_zig()::Union{String,Nothing}
    env_zig = get(ENV, "ZIG", "")
    if !isempty(env_zig)
        isfile(env_zig) || error("ZIG environment variable points to missing file: $env_zig")
        return env_zig
    end
    on_path = Sys.which("zig")
    on_path !== nothing && return on_path
    zvm_zig = joinpath(homedir(), ".zvm", "bin", "zig")
    isfile(zvm_zig) && return zvm_zig
    return nothing
end

function is_termux()::Bool
    haskey(ENV, "TERMUX_VERSION") && return true
    return startswith(get(ENV, "PREFIX", ""), "/data/data/com.termux")
end

function read_project_version(pkg_root::String)::String
    text = read(joinpath(pkg_root, "Project.toml"), String)
    m = match(r"^version\s*=\s*\"([^\"]+)\""m, text)
    m === nothing && error("FastCSV: could not read version from Project.toml")
    return m.captures[1]
end

function prebuilt_asset_name()::String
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
    error("FastCSV: no prebuilt release binary for $(arch) / $(Sys.KERNEL); install Zig (0.15+) to build from source.")
end

function verify_sha256(file_path::String, sums_path::String, asset::String)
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
    actual = bytes2hex(open(sha256, file_path))
    actual == expected || error("FastCSV: SHA-256 mismatch for $asset (expected $expected, got $actual)")
    return nothing
end

function download_prebuilt_to(dest::String, version::String, repo::String)
    asset = prebuilt_asset_name()
    base_url = get(ENV, "FASTCSV_RELEASE_BASE_URL", "https://github.com/$repo/releases/download/v$version")
    mkpath(dirname(dest))
    mktempdir() do dir
        tmp_lib = joinpath(dir, asset)
        tmp_sums = joinpath(dir, "SHA256SUMS.txt")
        Downloads.download("$base_url/$asset", tmp_lib)
        Downloads.download("$base_url/SHA256SUMS.txt", tmp_sums)
        verify_sha256(tmp_lib, tmp_sums, asset)
        tmp_out = string(dest, ".tmp.", getpid())
        try
            cp(tmp_lib, tmp_out; force=true)
            chmod(tmp_out, 0o755)
            mv(tmp_out, dest; force=true)
        catch
            isfile(tmp_out) && rm(tmp_out; force=true)
            rethrow()
        end
    end
    println("FastCSV: downloaded verified $asset -> $dest")
end

function build_with_zig(zig::String, pkg_root::String, out::String)
    src = joinpath(pkg_root, "native", "fast_csv.zig")
    isfile(src) || error("FastCSV: missing Zig source at $src")
    mkpath(dirname(out))
    tmp = string(out, ".tmp.", getpid())

    args = String[zig, "build-lib", "-dynamic", "-O", "ReleaseFast", "-fstrip"]
    if is_termux()
        push!(args, "-target", "aarch64-linux-gnu.2.28")
        mcpu = get(ENV, "FASTCSV_ZIG_MCPU", "")
        !isempty(mcpu) && push!(args, "-mcpu=$mcpu")
    end
    append!(args, String["-lc", "--name", "fast_csv", "-femit-bin=$tmp", src])

    try
        run(Cmd(args))
        chmod(tmp, 0o755)
        mv(tmp, out; force=true)
    catch
        isfile(tmp) && rm(tmp; force=true)
        rethrow()
    end

    ver = strip(read(`$zig version`, String))
    println("FastCSV: built $out (zig $ver)")
end

function main()
    pkg_root = normpath(joinpath(@__DIR__, ".."))
    out = joinpath(pkg_root, "deps", "usr", "lib", "libfast_csv.$(Libdl.dlext)")
    repo = get(ENV, "FASTCSV_RELEASE_REPO", "patrickm663/FastCSV.jl")
    version = read_project_version(pkg_root)

    force_source = get(ENV, "FASTCSV_BUILD_FROM_SOURCE", "") == "1" || !isempty(get(ENV, "FASTCSV_ZIG_MCPU", ""))
    force_prebuilt = get(ENV, "FASTCSV_PREBUILT", "") == "1"
    zig = find_zig()

    if force_prebuilt
        download_prebuilt_to(out, version, repo)
    elseif force_source
        zig === nothing && error("FastCSV: local build requested but `zig` was not found on PATH, ENV[\"ZIG\"], or ~/.zvm/bin/zig.")
        build_with_zig(zig, pkg_root, out)
    elseif zig !== nothing
        build_with_zig(zig, pkg_root, out)
    else
        download_prebuilt_to(out, version, repo)
    end
end

main()
