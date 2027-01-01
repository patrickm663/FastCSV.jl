using Libdl

function find_zig()::String
    env_zig = get(ENV, "ZIG", "")
    if !isempty(env_zig)
        isfile(env_zig) || error("ZIG environment variable points to missing file: $env_zig")
        return env_zig
    end
    on_path = Sys.which("zig")
    on_path !== nothing && return on_path
    zvm_zig = joinpath(homedir(), ".zvm", "bin", "zig")
    isfile(zvm_zig) && return zvm_zig
    error(
        "FastCSV: `zig` compiler not found on PATH, in ENV[\"ZIG\"], or at ~/.zvm/bin/zig. " *
        "Install Zig (0.15+) and re-run `Pkg.build(\"FastCSV\")`."
    )
end

function is_termux()::Bool
    haskey(ENV, "TERMUX_VERSION") && return true
    return startswith(get(ENV, "PREFIX", ""), "/data/data/com.termux")
end

function main()
    pkg_root = normpath(joinpath(@__DIR__, ".."))
    src = joinpath(pkg_root, "native", "fast_csv.zig")
    isfile(src) || error("FastCSV: missing Zig source at $src")

    out_dir = joinpath(pkg_root, "deps", "usr", "lib")
    mkpath(out_dir)
    out = joinpath(out_dir, "libfast_csv.$(Libdl.dlext)")
    tmp = string(out, ".tmp.", getpid())

    zig = find_zig()
    args = String[
        zig, "build-lib", "-dynamic", "-O", "ReleaseFast", "-fstrip",
    ]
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

main()
