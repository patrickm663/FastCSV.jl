using CSV
using FastCSV
using Printf
using Tables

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

function median_cold_ttfr(expr::String, csv_path::String; runs::Int=3)
    proj = @__DIR__
    base_cmd = Base.julia_cmd()
    times = Float64[]
    for _ in 1:runs
        cmd = `$base_cmd --startup-file=no --project=$proj -e $expr -- $csv_path`
        t0 = time_ns()
        run(pipeline(cmd; stdout=devnull, stderr=stderr))
        push!(times, (time_ns() - t0) / 1e6)
    end
    sort!(times)
    return times[cld(runs, 2)]
end

function main()
    nrows, ncols = 100_000, 8
    csv_ver = pkgversion(CSV)
    println("# CSV.jl version: $(csv_ver) | Julia: $(VERSION) | threads: $(Threads.nthreads())")

    mktempdir() do dir
        csv_path = joinpath(dir, "bench.csv")
        out_zig = joinpath(dir, "out_zig.csv")
        out_csvjl = joinpath(dir, "out_csvjl.csv")
        out_jl = joinpath(dir, "out_jl.csv")
        make_csv(csv_path, nrows, ncols)
        size_mib = filesize(csv_path) / 1024^2

        m_t1, names = FastCSV.read_matrix(csv_path; threads=1)
        m_t2, _ = FastCSV.read_matrix(csv_path; threads=2)
        m_c2, _ = FastCSV.read_matrix(csv_path; cols=[1, 8], threads=1)
        c_t1 = Tables.matrix(CSV.File(csv_path; types=Float64, ntasks=1))
        c_t2 = Tables.matrix(CSV.File(csv_path; types=Float64, ntasks=2))
        c_c2 = Tables.matrix(CSV.File(csv_path; types=Float64, select=[1, 8], ntasks=1))
        jl_mat = julia_read_matrix(csv_path)

        diff_t1 = maximum(abs, m_t1 .- jl_mat)
        diff_t2 = maximum(abs, m_t2 .- jl_mat)
        diff_c2 = maximum(abs, m_c2 .- jl_mat[:, [1, 8]])
        diff_ct1 = maximum(abs, c_t1 .- jl_mat)
        diff_ct2 = maximum(abs, c_t2 .- jl_mat)
        diff_cc2 = maximum(abs, c_c2 .- jl_mat[:, [1, 8]])
        @assert diff_t1 == 0.0 && diff_t2 == 0.0 && diff_c2 == 0.0
        @assert diff_ct1 == 0.0 && diff_ct2 == 0.0 && diff_cc2 == 0.0

        FastCSV.write_matrix(out_zig, m_t1; header=names)
        rt_zig, _ = FastCSV.read_matrix(out_zig)
        diff_wz = maximum(abs, rt_zig .- m_t1)
        @assert diff_wz == 0.0

        tbl = Tables.table(m_t1; header=Symbol.(names))
        CSV.write(out_csvjl, tbl)
        rt_csvjl, _ = FastCSV.read_matrix(out_csvjl)
        diff_wc = maximum(abs, rt_csvjl .- m_t1)
        @assert diff_wc == 0.0

        t1_ms, t1_mib = median_stats(() -> FastCSV.read_matrix(csv_path; threads=1))
        t2_ms, t2_mib = median_stats(() -> FastCSV.read_matrix(csv_path; threads=2))
        c2_ms, c2_mib = median_stats(() -> FastCSV.read_matrix(csv_path; cols=[1, 8], threads=1))
        ct1_ms, ct1_mib = median_stats(() -> Tables.matrix(CSV.File(csv_path; types=Float64, ntasks=1)))
        ct2_ms, ct2_mib = median_stats(() -> Tables.matrix(CSV.File(csv_path; types=Float64, ntasks=2)))
        cc2_ms, cc2_mib = median_stats(() -> Tables.matrix(CSV.File(csv_path; types=Float64, select=[1, 8], ntasks=1)))
        jl_ms, jl_mib = median_stats(() -> julia_read_matrix(csv_path))

        wz_ms, wz_mib = median_stats(() -> FastCSV.write_matrix(out_zig, m_t1; header=names))
        wc_ms, wc_mib = median_stats(() -> CSV.write(out_csvjl, tbl))
        wj_ms, wj_mib = median_stats(() -> julia_write_matrix(out_jl, m_t1, names))

        cold_zig_ms = median_cold_ttfr(
            "using FastCSV; m, _ = FastCSV.read_matrix(ARGS[1]; threads=2); println(size(m))",
            csv_path,
        )
        cold_csv_ms = median_cold_ttfr(
            "using CSV, Tables; m = Tables.matrix(CSV.File(ARGS[1]; types=Float64, ntasks=2)); println(size(m))",
            csv_path,
        )

        # Mixed-type table benchmark: 100,000 x 4 (Int64, String, String, Float64)
        mixed_path = joinpath(dir, "mixed.csv")
        mixed_out_zig = joinpath(dir, "mixed_zig.csv")
        mixed_out_csv = joinpath(dir, "mixed_csv.csv")
        cats = ("north", "south", "east", "west")
        open(mixed_path, "w") do io
            println(io, "id,cat,label,val")
            for r in 1:nrows
                cat = cats[(r & 3) + 1]
                lbl = r % 5 == 0 ? "\"item, #$r\"" : "item_$r"
                val = sin(0.013 * r) * 100.0
                println(io, r, ',', cat, ',', lbl, ',', val)
            end
        end
        mixed_mib = filesize(mixed_path) / 1024^2

        mt_zig = FastCSV.read_table(mixed_path)
        mt_cf = CSV.File(mixed_path)
        @assert mt_zig.id == mt_cf.id
        @assert mt_zig.cat == String.(mt_cf.cat)
        @assert mt_zig.label == String.(mt_cf.label)
        @assert maximum(abs, mt_zig.val .- mt_cf.val) == 0.0

        FastCSV.write_table(mixed_out_zig, mt_zig)
        CSV.write(mixed_out_csv, mt_zig)
        mt_rt = FastCSV.read_table(mixed_out_zig)
        @assert mt_rt.id == mt_zig.id && mt_rt.label == mt_zig.label

        mtr_zig_ms, mtr_zig_mib = median_stats(() -> FastCSV.read_table(mixed_path))
        mtr_csv_ms, mtr_csv_mib = median_stats(() -> CSV.File(mixed_path))
        mtw_zig_ms, mtw_zig_mib = median_stats(() -> FastCSV.write_table(mixed_out_zig, mt_zig))
        mtw_csv_ms, mtw_csv_mib = median_stats(() -> CSV.write(mixed_out_csv, mt_zig))

        lines = [
            "op,loader,rows,cols,file_mib,median_ms,alloc_mib,max_abs_diff",
            @sprintf("read,zig_fast_csv_t1,%d,%d,%.3f,%.3f,%.3f,%.1e", nrows, ncols, size_mib, t1_ms, t1_mib, diff_t1),
            @sprintf("read,zig_fast_csv_t2,%d,%d,%.3f,%.3f,%.3f,%.1e", nrows, ncols, size_mib, t2_ms, t2_mib, diff_t2),
            @sprintf("read,zig_fast_csv_cols2,%d,%d,%.3f,%.3f,%.3f,%.1e", nrows, 2, size_mib, c2_ms, c2_mib, diff_c2),
            @sprintf("read,csv_jl_t1,%d,%d,%.3f,%.3f,%.3f,%.1e", nrows, ncols, size_mib, ct1_ms, ct1_mib, diff_ct1),
            @sprintf("read,csv_jl_t2,%d,%d,%.3f,%.3f,%.3f,%.1e", nrows, ncols, size_mib, ct2_ms, ct2_mib, diff_ct2),
            @sprintf("read,csv_jl_cols2,%d,%d,%.3f,%.3f,%.3f,%.1e", nrows, 2, size_mib, cc2_ms, cc2_mib, diff_cc2),
            @sprintf("read,julia_split_parse,%d,%d,%.3f,%.3f,%.3f,%.1e", nrows, ncols, size_mib, jl_ms, jl_mib, diff_t1),
            @sprintf("write,zig_fast_csv_write,%d,%d,%.3f,%.3f,%.3f,%.1e", nrows, ncols, size_mib, wz_ms, wz_mib, diff_wz),
            @sprintf("write,csv_jl_write,%d,%d,%.3f,%.3f,%.3f,%.1e", nrows, ncols, size_mib, wc_ms, wc_mib, diff_wc),
            @sprintf("write,julia_print_loop,%d,%d,%.3f,%.3f,%.3f,%.1e", nrows, ncols, size_mib, wj_ms, wj_mib, 0.0),
            @sprintf("cold_ttfr,zig_fast_csv,%d,%d,%.3f,%.3f,NaN,%.1e", nrows, ncols, size_mib, cold_zig_ms, diff_t2),
            @sprintf("cold_ttfr,csv_jl,%d,%d,%.3f,%.3f,NaN,%.1e", nrows, ncols, size_mib, cold_csv_ms, diff_ct2),
            @sprintf("table_read,zig_fast_csv_table,%d,4,%.3f,%.3f,%.3f,0.0e+00", nrows, mixed_mib, mtr_zig_ms, mtr_zig_mib),
            @sprintf("table_read,csv_jl_file,%d,4,%.3f,%.3f,%.3f,0.0e+00", nrows, mixed_mib, mtr_csv_ms, mtr_csv_mib),
            @sprintf("table_write,zig_fast_csv_write_table,%d,4,%.3f,%.3f,%.3f,0.0e+00", nrows, mixed_mib, mtw_zig_ms, mtw_zig_mib),
            @sprintf("table_write,csv_jl_write_table,%d,4,%.3f,%.3f,%.3f,0.0e+00", nrows, mixed_mib, mtw_csv_ms, mtw_csv_mib),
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
