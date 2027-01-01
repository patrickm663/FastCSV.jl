@testitem "Basic read_matrix, csv_shape, and read_columns" begin
    mktempdir() do dir
        p = joinpath(dir, "basic.csv")
        write(p, "a,b,c\n1.0,2.5,-3\n4.25,5.5e-2,6\n")

        @test is_built()
        @test isfile(library_path())
        @test csv_shape(p) == (2, 3)

        mat, names = read_matrix(p)
        @test names == ["a", "b", "c"]
        @test mat == [1.0 2.5 -3.0; 4.25 0.055 6.0]

        cols = read_columns(p)
        @test sort(collect(keys(cols))) == ["a", "b", "c"]
        @test cols["b"] == [2.5, 0.055]
    end
end

@testitem "Delimiters and header=false" begin
    mktempdir() do dir
        semi = joinpath(dir, "semi.csv")
        write(semi, "x;y\n1;2\n3;4\n")
        mat, names = read_matrix(semi; delim=';')
        @test names == ["x", "y"]
        @test mat == [1.0 2.0; 3.0 4.0]

        tsv = joinpath(dir, "nohdr.tsv")
        write(tsv, "10\t20\t30\n40\t50\t60\n")
        @test csv_shape(tsv; delim='\t', header=false) == (2, 3)
        mat_t, names_t = read_matrix(tsv; delim='\t', header=false)
        @test names_t == ["col1", "col2", "col3"]
        @test mat_t == [10.0 20.0 30.0; 40.0 50.0 60.0]
    end
end

@testitem "CRLF, blank lines, whitespace, quoted headers, and UTF-8 BOM" begin
    mktempdir() do dir
        p = joinpath(dir, "messy.csv")
        bom = UInt8[0xEF, 0xBB, 0xBF]
        content = "\"first col\" ;  \"second\"\"col\" ; c \r\n\r\n  1.5 ; 2.5e-3 ; -4 \r\n  +7 ; 0.0 ; 3.25\r\n\r\n"
        open(p, "w") do io
            write(io, bom)
            write(io, content)
        end

        @test csv_shape(p; delim=';') == (2, 3)
        mat, names = read_matrix(p; delim=';')
        @test names == ["first col", "second\"col", "c"]
        @test mat == [1.5 2.5e-3 -4.0; 7.0 0.0 3.25]
    end
end

@testitem "Missing tokens, scientific notation, and infinities" begin
    mktempdir() do dir
        p = joinpath(dir, "special.csv")
        write(p, "a,b,c,d\nNA,NaN,nan,\n1.25e-12,-3.5E+4,Inf,-Inf\n")

        mat, _ = read_matrix(p)
        @test size(mat) == (2, 4)
        @test all(isnan, mat[1, :])
        @test mat[2, 1] == 1.25e-12
        @test mat[2, 2] == -3.5e4
        @test mat[2, 3] == Inf
        @test mat[2, 4] == -Inf
    end
end

@testitem "Typed reads (Float32, Int64) and column selection" begin
    mktempdir() do dir
        p = joinpath(dir, "mixed.csv")
        write(p, "id,val,bad,flag\n10,1.5,oops,1\n20,-2.25,NA,0\n30,3.75,42,1\n")

        # Select only numeric columns while skipping non-numeric column 3
        m_f32, n_f32 = read_matrix(p; T=Float32, cols=[4, 2, 2])
        @test eltype(m_f32) === Float32
        @test n_f32 == ["flag", "val", "val"]
        @test m_f32 == Float32[1.0 1.5 1.5; 0.0 -2.25 -2.25; 1.0 3.75 3.75]

        m_i64, n_i64 = read_matrix(p; T=Int64, cols=["flag", "id"])
        @test eltype(m_i64) === Int64
        @test n_i64 == ["flag", "id"]
        @test m_i64 == Int64[1 10; 0 20; 1 30]

        cols_i64 = read_columns(p; T=Int64, cols=["id"])
        @test cols_i64["id"] == Int64[10, 20, 30]

        # Int64 rejects NA / float tokens with FastCSVError(-4)
        err_int = try
            read_matrix(p; T=Int64, cols=[2])
            nothing
        catch e
            e
        end
        @test err_int isa FastCSVError
        @test err_int.code == -4

        @test_throws ArgumentError read_matrix(p; cols=Int[])
        @test_throws ArgumentError read_matrix(p; cols=[5])
        @test_throws ArgumentError read_matrix(p; cols=["missing"])
        @test_throws ArgumentError read_matrix(p; header=false, cols=["id"])
        @test_throws ArgumentError read_matrix(p; threads=0)
    end
end

@testitem "Multithreaded mmap parsing matches single-threaded" begin
    nrows, ncols = 8_000, 6
    mktempdir() do dir
        p = joinpath(dir, "mt.csv")
        open(p, "w") do io
            println(io, join(["c$j" for j in 1:ncols], ","))
            for r in 1:nrows
                for c in 1:ncols
                    c > 1 && print(io, ',')
                    print(io, sin(0.011 * r + 0.29 * c) * 100.0)
                end
                println(io)
                r % 500 == 0 && println(io) # include blank lines across chunk cuts
            end
        end
        @test filesize(p) > 262_144

        m1, names1 = read_matrix(p; threads=1)
        m2, names2 = read_matrix(p; threads=2)
        m4, names4 = read_matrix(p; threads=4)
        @test names1 == names2 == names4
        @test m1 == m2
        @test m1 == m4
    end
end

@testitem "write_matrix round-trip for Float64, Float32, Int64, and views" begin
    mktempdir() do dir
        p64 = joinpath(dir, "out64.csv")
        mat64 = [1.5 NaN Inf; -Inf 0.0 -2.25e-8]
        hdr = ["a,b", "c\"d", "e"]
        @test write_matrix(p64, mat64; header=hdr) == p64
        got64, names64 = read_matrix(p64)
        @test names64 == ["a,b", "c\"d", "e"]
        @test got64[1, 1] == 1.5 && isnan(got64[1, 2]) && got64[1, 3] == Inf
        @test got64[2, 1] == -Inf && got64[2, 2] == 0.0 && got64[2, 3] == -2.25e-8

        p32 = joinpath(dir, "out32.tsv")
        mat32 = Float32[1.25 -3.5; 4.0 0.5]
        write_matrix(p32, mat32'; delim='\t')
        got32, _ = read_matrix(p32; delim='\t', header=false, T=Float32)
        @test got32 == Matrix{Float32}(mat32')

        pi64 = joinpath(dir, "outi64.csv")
        mati64 = Int64[10 20 30; -40 50 60]
        write_matrix(pi64, @view(mati64[:, 1:2]); delim=';', header=["x", "y"])
        goti64, ni64 = read_matrix(pi64; delim=';', T=Int64)
        @test ni64 == ["x", "y"]
        @test goti64 == mati64[:, 1:2]

        @test_throws ArgumentError write_matrix(p64, mat64; header=["only_one"])
        @test_throws ArgumentError write_matrix(p64, mat64; delim='€')
    end
end

@testitem "Error codes and ArgumentError validation" begin
    mktempdir() do dir
        missing_path = joinpath(dir, "does-not-exist.csv")
        err1 = try
            read_matrix(missing_path)
            nothing
        catch e
            e
        end
        @test err1 isa FastCSVError
        @test err1.code == -1
        @test occursin("FastCSVError(-1)", sprint(showerror, err1))

        empty_p = joinpath(dir, "empty.csv")
        write(empty_p, "\n  \r\n")
        err2 = try
            csv_shape(empty_p)
            nothing
        catch e
            e
        end
        @test err2 isa FastCSVError
        @test err2.code == -2

        hdr_only = joinpath(dir, "hdr_only.csv")
        write(hdr_only, "a,b,c\n")
        err2b = try
            read_matrix(hdr_only)
            nothing
        catch e
            e
        end
        @test err2b isa FastCSVError
        @test err2b.code == -2

        ragged = joinpath(dir, "ragged.csv")
        write(ragged, "a,b\n1,2\n3\n")
        err3 = try
            read_matrix(ragged)
            nothing
        catch e
            e
        end
        @test err3 isa FastCSVError
        @test err3.code == -3

        bad_num = joinpath(dir, "bad_num.csv")
        write(bad_num, "a,b\n1,2\n3,oops\n")
        err4 = try
            read_matrix(bad_num)
            nothing
        catch e
            e
        end
        @test err4 isa FastCSVError
        @test err4.code == -4

        too_long = joinpath(dir, "long.csv")
        write(too_long, "a\n" * repeat("1", 70_000) * "\n")
        err5 = try
            csv_shape(too_long)
            nothing
        catch e
            e
        end
        @test err5 isa FastCSVError
        @test err5.code == -5

        @test_throws ArgumentError read_matrix(hdr_only; delim='€')
    end
end

@testitem "Large-file exactness against Base.parse" begin
    nrows, ncols = 10_000, 6
    mktempdir() do dir
        p = joinpath(dir, "exact.csv")
        ref = Matrix{Float64}(undef, nrows, ncols)
        open(p, "w") do io
            println(io, join(["x$c" for c in 1:ncols], ","))
            for r in 1:nrows
                for c in 1:ncols
                    c > 1 && print(io, ',')
                    v = sin(0.017 * r + 0.41 * c) * (c == ncols ? 1e-5 : 100.0)
                    s = string(v)
                    ref[r, c] = parse(Float64, s)
                    print(io, s)
                end
                println(io)
            end
        end

        got, names = read_matrix(p)
        @test names == ["x1", "x2", "x3", "x4", "x5", "x6"]
        @test size(got) == (nrows, ncols)
        @test maximum(abs, got .- ref) == 0.0
    end
end

@testitem "Out-of-core eachchunk streaming" begin
    mktempdir() do dir
        p = joinpath(dir, "chunks.csv")
        nrows, ncols = 105, 4
        open(p, "w") do io
            println(io, "a,b,c,d")
            for r in 1:nrows
                println(io, "$r,$(r * 0.5),$(-r),$(r * 2)")
                r % 30 == 0 && println(io)
            end
        end

        full, full_names = read_matrix(p)
        batches = Matrix{Float64}[]
        sizes = Int[]
        eachchunk(p; chunk_rows=32) do chunks
            for (batch, names) in chunks
                @test names == full_names
                push!(batches, batch)
                push!(sizes, size(batch, 1))
            end
        end
        @test sizes == [32, 32, 32, 9]
        @test vcat(batches...) == full

        # Column selection + Int64 + header=false
        p_nh = joinpath(dir, "chunks_nohdr.csv")
        write(p_nh, "1,2,3\n4,5,6\n7,8,9\n")
        ch = eachchunk(p_nh; chunk_rows=2, header=false, T=Int64, cols=[3, 1])
        parts = Matrix{Int64}[]
        try
            for (b, ns) in ch
                @test ns == ["col3", "col1"]
                push!(parts, b)
            end
        finally
            close(ch)
        end
        @test vcat(parts...) == Int64[3 1; 6 4; 9 7]
        @test_throws ArgumentError eachchunk(p; chunk_rows=0)
    end
end

@testitem "download_prebuilt! checksum verification via local file://" begin
    using SHA
    mktempdir() do dir
        src_dir = joinpath(dir, "release")
        mkpath(src_dir)
        asset = FastCSV._prebuilt_asset_name()
        payload = b"fake-library-bytes-for-checksum-test"
        write(joinpath(src_dir, asset), payload)
        digest = bytes2hex(SHA.sha256(payload))
        write(joinpath(src_dir, "SHA256SUMS.txt"), "$digest  $asset\n")

        dest = joinpath(dir, "out", asset)
        got = download_prebuilt!(; dest=dest, base_url="file://$src_dir")
        @test got == dest
        @test read(dest) == payload

        # Tampered checksum must fail
        write(joinpath(src_dir, "SHA256SUMS.txt"), repeat("0", 64) * "  $asset\n")
        @test_throws ErrorException download_prebuilt!(; dest=dest, base_url="file://$src_dir")
    end
end

@testitem "Mixed tables (read_table, write_table) and T=String" begin
    mktempdir() do dir
        p = joinpath(dir, "mixed_tbl.csv")
        bom = UInt8[0xEF, 0xBB, 0xBF]
        content = (
            "id,score,name,tag,empty_col\r\n" *
            "1,10,\"Alice, Jr.\",\"café\",\r\n" *
            "2,2.5,\"Bob \"\"B\"\"\",  spaced  ,\r\n" *
            "3,NA,\"\",日本語,\r\n"
        )
        open(p, "w") do io
            write(io, bom)
            write(io, content)
        end

        tbl = read_table(p)
        @test tbl.id isa Vector{Int64} && tbl.id == [1, 2, 3]
        @test tbl.score isa Vector{Float64}
        @test tbl.score[1] == 10.0 && tbl.score[2] == 2.5 && isnan(tbl.score[3])
        @test tbl.name isa Vector{String}
        @test tbl.name == ["Alice, Jr.", "Bob \"B\"", ""]
        @test tbl.tag == ["café", "spaced", "日本語"]
        @test tbl.empty_col isa Vector{Float64} && all(isnan, tbl.empty_col)

        # Late promotion: Int64 -> String
        p_promo = joinpath(dir, "promo.csv")
        write(p_promo, "a,b\n1,100\n2,200\n3,oops\n")
        tp = read_table(p_promo)
        @test tp.a == [1, 2, 3]
        @test tp.b isa Vector{String} && tp.b == ["100", "200", "oops"]

        # Explicit types overrides + column selection + header=false
        t_str = read_table(p_promo; types=String)
        @test t_str.a == ["1", "2", "3"]
        t_dict = read_table(p_promo; cols=["b", "a"], types=Dict("a" => Float32))
        @test keys(t_dict) == (:b, :a)
        @test t_dict.a isa Vector{Float32} && t_dict.a == Float32[1.0, 2.0, 3.0]

        p_dup = joinpath(dir, "dup.csv")
        write(p_dup, "x,x,x\n1,a,2.5\n")
        td = read_table(p_dup)
        @test keys(td) == (:x, :x_2, :x_3)

        # read_matrix / read_columns with T=String
        sm, sn = read_matrix(p_promo; T=String)
        @test sn == ["a", "b"]
        @test sm == ["1" "100"; "2" "200"; "3" "oops"]
        sc = read_columns(p_promo; T=String, cols=["b"])
        @test sc["b"] == ["100", "200", "oops"]

        # write_table round-trip (NamedTuple + Vector{Pair})
        out = joinpath(dir, "rt.csv")
        src_tbl = (
            id = Int64[10, 20, 30],
            w = Float32[1.5f0, -2.0f0, 0.25f0],
            score = Float64[1.0, NaN, Inf],
            label = ["alpha", "beta, \"two\"", "  keep spaces  "],
        )
        @test write_table(out, src_tbl) == out
        rt = read_table(out; types=Dict("w" => Float32))
        @test rt.id == src_tbl.id
        @test rt.w == src_tbl.w
        @test rt.score[1] == 1.0 && isnan(rt.score[2]) && rt.score[3] == Inf
        @test rt.label == src_tbl.label

        # Unclosed quote error -> FastCSVError(-4)
        bad_q = joinpath(dir, "badq.csv")
        write(bad_q, "a,b\n1,\"unclosed\n")
        eq = try read_table(bad_q); nothing catch e; e end
        @test eq isa FastCSVError && eq.code == -4
        @test_throws ArgumentError write_table(out, (a=[1, 2], b=[1]))
    end
end

@testitem "Aqua quality checks" begin
    using Aqua
    Aqua.test_all(FastCSV; stale_deps=(ignore=[:Downloads, :SHA],))
end
