using Printf
using FastCSV

function julia_read_matrix(path::String; delim::Char=',', header::Bool=true)
    lines = readlines(path)
    start_idx = header ? 2 : 1
    ncols = length(split(rstrip(lines[1], '\r'), delim))
    nrows = length(lines) - (start_idx - 1)
    mat = Matrix{Float64}(undef, nrows, ncols)
    for r in 1:nrows
        parts = split(rstrip(lines[r + start_idx - 1], '\r'), delim)
        @inbounds for c in 1:ncols
            mat[r, c] = parse(Float64, parts[c])
        end
    end
    return mat
end

function julia_write_matrix(path::String, mat::Matrix{Float64}, names::Vector{String}; delim::Char=',')
    open(path, "w") do io
        println(io, join(names, delim))
        nrows, ncols = size(mat)
        for r in 1:nrows
            @inbounds for c in 1:ncols
                c > 1 && print(io, delim)
                print(io, mat[r, c])
            end
            println(io)
        end
    end
    return path
end

function make_csv(path::String, nrows::Int, ncols::Int)
    open(path, "w") do io
        println(io, join(["x$c" for c in 1:ncols], ","))
        for r in 1:nrows
            for c in 1:ncols
                c > 1 && print(io, ',')
                v = sin(0.013 * r + 0.37 * c) * (c == ncols ? 1e-4 : 100.0)
                print(io, v)
            end
            println(io)
        end
    end
end

function median_stats(f)
    f() # warm up
    times = Float64[]
    allocs = Int64[]
    for _ in 1:5
        res = @timed f()
        push!(times, res.time * 1000.0)
        push!(allocs, res.bytes)
    end
    sort!(times)
    sort!(allocs)
    return times[3], allocs[3] / 1024^2
end

function main()
    nrows, ncols = 100_000, 8
    mktempdir() do dir
        csv_path = joinpath(dir, "bench.csv")
        out_zig = joinpath(dir, "out_zig.csv")
        out_jl = joinpath(dir, "out_jl.csv")
        make_csv(csv_path, nrows, ncols)
        size_mib = filesize(csv_path) / 1024^2

        m_t1, names = FastCSV.read_matrix(csv_path; threads=1)
        m_t2, _ = FastCSV.read_matrix(csv_path; threads=2)
        m_c2, _ = FastCSV.read_matrix(csv_path; cols=[1, 8], threads=1)
        jl_mat = julia_read_matrix(csv_path)

        diff_t1 = maximum(abs, m_t1 .- jl_mat)
        diff_t2 = maximum(abs, m_t2 .- jl_mat)
        diff_c2 = maximum(abs, m_c2 .- jl_mat[:, [1, 8]])
        @assert diff_t1 == 0.0 && diff_t2 == 0.0 && diff_c2 == 0.0

        FastCSV.write_matrix(out_zig, m_t1; header=names)
        rt_zig, _ = FastCSV.read_matrix(out_zig)
        diff_w = maximum(abs, rt_zig .- m_t1)
        @assert diff_w == 0.0

        t1_ms, t1_mib = median_stats(() -> FastCSV.read_matrix(csv_path; threads=1))
        t2_ms, t2_mib = median_stats(() -> FastCSV.read_matrix(csv_path; threads=2))
        c2_ms, c2_mib = median_stats(() -> FastCSV.read_matrix(csv_path; cols=[1, 8], threads=1))
        jl_ms, jl_mib = median_stats(() -> julia_read_matrix(csv_path))

        wz_ms, wz_mib = median_stats(() -> FastCSV.write_matrix(out_zig, m_t1; header=names))
        wj_ms, wj_mib = median_stats(() -> julia_write_matrix(out_jl, m_t1, names))

        lines = [
            "op,loader,rows,cols,file_mib,median_ms,alloc_mib,max_abs_diff",
            @sprintf("read,zig_fast_csv_t1,%d,%d,%.3f,%.3f,%.3f,%.1e", nrows, ncols, size_mib, t1_ms, t1_mib, diff_t1),
            @sprintf("read,zig_fast_csv_t2,%d,%d,%.3f,%.3f,%.3f,%.1e", nrows, ncols, size_mib, t2_ms, t2_mib, diff_t2),
            @sprintf("read,zig_fast_csv_cols2,%d,%d,%.3f,%.3f,%.3f,%.1e", nrows, 2, size_mib, c2_ms, c2_mib, diff_c2),
            @sprintf("read,julia_split_parse,%d,%d,%.3f,%.3f,%.3f,%.1e", nrows, ncols, size_mib, jl_ms, jl_mib, diff_t1),
            @sprintf("write,zig_fast_csv_write,%d,%d,%.3f,%.3f,%.3f,%.1e", nrows, ncols, size_mib, wz_ms, wz_mib, diff_w),
            @sprintf("write,julia_print_loop,%d,%d,%.3f,%.3f,%.3f,%.1e", nrows, ncols, size_mib, wj_ms, wj_mib, 0.0),
        ]
        output = join(lines, "\n") * "\n"
        print(output)
        if "--write" in ARGS
            out_path = joinpath(@__DIR__, "results.csv")
            write(out_path, output)
        end
    end
end

main()
