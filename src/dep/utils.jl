# One observation row per (year, imputation, household): join key is "id"
get_household_id_var(; kwargs...) = "id"

# Three CSV files per (year, imputation): household core (h), non-core (hn), derived (d)
filefinder(dir::String; year::Int, imputation::Int, kwargs...) = [
    joinpath(dir, "HFCS_$(year)", "h$(imputation).csv"),
    joinpath(dir, "HFCS_$(year)", "hn$(imputation).csv"),
    joinpath(dir, "HFCS_$(year)", "d$(imputation).csv"),
]

# Person-level file (one row per individual per household).
# Wrapped in a Vector so DataReader's load_fileset dispatch works correctly.
p_filefinder(dir::String; year::Int, imputation::Int, kwargs...) =
    [joinpath(dir, "HFCS_$(year)", "p$(imputation).csv")]

# Column selector: loads exact varkeys, prefix-matched varkeys, and stack stems.
# - exact          : standard varkeys (type blank)
# - prefix         : any column whose name starts with the varkey (type="prefix")
# - stack          : columns {varkey}{digits} with no separator (type="stack")
# - stack_lettered : columns {varkey}{digits}{letter} — digit = transfer index,
#                    letter = sub-item that becomes a separate output column (type="stack_lettered")
function get_select_fn(vars)
    type_col            = "type" in names(vars) ? coalesce.(string.(vars.type), "") : fill("", nrow(vars))
    explicit_keys       = Set(vars[map(t -> t ∉ ("prefix", "stack", "stack_lettered"), type_col), :varkey])
    union!(explicit_keys, HFCS_ESSENTIAL_VARKEYS)   # always load essential columns
    prefix_keys         = collect(vars.varkey[type_col .== "prefix"])
    stack_keys          = collect(vars.varkey[type_col .== "stack"])
    stack_lettered_keys = collect(vars.varkey[type_col .== "stack_lettered"])
    return (_, name) -> begin
        sname = String(name)
        sname in explicit_keys && return true
        any(startswith(sname, p) for p in prefix_keys) && return true
        # {stem}{digits}
        any(startswith(sname, s) && !isempty(sname[length(s)+1:end]) &&
            all(isdigit, sname[length(s)+1:end]) for s in stack_keys) && return true
        # {stem}{digits}{single-letter}
        any(startswith(sname, s) && !isempty(sname[length(s)+1:end]) &&
            isletter(last(sname)) && !isempty(sname[length(s)+1:end-1]) &&
            all(isdigit, sname[length(s)+1:end-1])
            for s in stack_lettered_keys) && return true
        return false
    end
end

# Panel helpers
get_prev_year(year::Int) = get(HFCS_PREV_YEAR, year, nothing)
get_wave_gap(year::Int) = get(HFCS_WAVE_GAP, year, nothing)