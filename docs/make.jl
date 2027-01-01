using Documenter
using FastCSV

is_ci = get(ENV, "CI", "") == "true"

makedocs(;
    sitename = "FastCSV.jl",
    authors = "Patrick Moehrke",
    modules = [FastCSV],
    format = Documenter.HTML(;
        prettyurls = is_ci,
        canonical = "https://patrickm663.github.io/FastCSV.jl",
        repolink = "https://github.com/patrickm663/FastCSV.jl",
        edit_link = "main",
        assets = String[],
    ),
    remotes = is_ci ? Dict(normpath(joinpath(@__DIR__, "..")) => (Remotes.GitHub("patrickm663", "FastCSV.jl"), "main")) : nothing,
    checkdocs = :exports,
    warnonly = false,
    pages = [
        "Home" => "index.md",
        "User Guide" => "guide.md",
        "Benchmarks" => "benchmarks.md",
        "Internals & C ABI" => "internals.md",
        "API Reference" => "api.md",
    ],
)

if is_ci
    deploydocs(;
        repo = "github.com/patrickm663/FastCSV.jl.git",
        devbranch = "main",
    )
end
