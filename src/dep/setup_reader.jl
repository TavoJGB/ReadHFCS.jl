# ── Type conversion helpers ───────────────────────────────────────────────────

# Resolve a parsetype string (e.g. "Float64") to the corresponding Base type.
function _resolve_parsetype(parsetype::AbstractString)
    sym = Symbol(parsetype)
    isdefined(Base, sym) || throw(ArgumentError("Unsupported parsetype '$parsetype'."))
    T = getfield(Base, sym)
    T isa DataType || throw(ArgumentError("parsetype '$parsetype' must be a Base data type."))
    return T
end

# Convert a value to type T using tryparse so non-numeric HFCS codes (e.g. "A")
# become missing rather than raising an error.
_to_type(x, ::Type{T}) where {T <: Number} =
    ismissing(x) ? missing :
    x isa T      ? x       :
    x isa Number ? T(x)    :
    something(tryparse(T, strip(string(x))), missing)
_to_type(x, ::Type{String}) = ismissing(x) ? missing : string(x)

# Apply parsetype conversions declared in the vars table to the matching columns of df.
function _parse_columns!(df::DataFrame, vars::DataFrame)
    :parsetype in propertynames(vars) || return
    for row in eachrow(vars)
        ismissing(row.parsetype) && continue
        pt = strip(String(row.parsetype))
        isempty(pt) && continue
        col = Symbol(row.varname)
        col in propertynames(df) || continue
        T = _resolve_parsetype(pt)
        df[!, col] = _to_type.(df[!, col], T)
    end
end

# Drop the Missing union from columns that contain no missing values.
function _disallow_missing_where_possible!(df::DataFrame)
    for col in names(df)
        any(ismissing, df[!, col]) || (df[!, col] = disallowmissing(df[!, col]))
    end
end


# ── Postprocessing ────────────────────────────────────────────────────────────

"""
    postprocess(df, vars; process_incomes=false) -> NamedTuple of DataFrames

Split the flat merged DataFrame into one DataFrame per data level declared in the
`level` column of *vars*, and return them as a NamedTuple keyed by level name.

The columns in `HFCS_ESSENTIAL_VARKEYS` (`id`, `sa0010`, `sa0200`, `sa0110`,
`hw0010`) are always present in every output DataFrame. If the user has mapped
them to different names in *vars* those names are used; otherwise the HFCS key is
kept.

Supported `type` values in *vars*:
- (blank)        : exact column match
- `"prefix"`     : any column whose name starts with `varkey`
- `"stack"`      : columns `{varkey}1`, `{varkey}2`, … pivoted to long format
- `"stack_lettered"`: columns `{varkey}{digit}{letter}` pivoted to long format

The optional `parsetype` column in *vars* drives type conversions (via `tryparse`,
so HFCS non-numeric codes such as "A" become `missing` rather than raising).

When `process_incomes=true` and all required income columns are present in the
`:household` DataFrame, `incL`, `incK`, and `incT` aggregates are added.
"""
function postprocess(df::DataFrame, vars::DataFrame;
                     process_incomes::Bool  = false,
                     df_individual::Union{DataFrame, Nothing} = nothing)

    ids = [:year, :imputation, :hid, :country]

    # ── Normalise optional columns ────────────────────────────────────────────
    vars = copy(vars)
    if !("level" in names(vars))
        vars[!, :level] = fill("household", nrow(vars))
    else
        vars[!, :level] = coalesce.(string.(vars.level), "household")
    end
    "parsetype" in names(vars) || (vars[!, :parsetype] = fill(missing, nrow(vars)))

    type_col = "type" in names(vars) ? coalesce.(string.(vars.type), "") : fill("", nrow(vars))

    stack_mask    = type_col .== "stack"
    lettered_mask = type_col .== "stack_lettered"
    other_vars    = vars[.!(stack_mask .| lettered_mask), :]
    other_type    = type_col[.!(stack_mask .| lettered_mask)]
    stack_vars    = vars[stack_mask, :]
    lettered_vars = vars[lettered_mask, :]

    # ── Rename explicit (non-stack, non-prefix) columns ──────────────────────
    df = copy(df)
    explicit_vars = other_vars[other_type .!= "prefix", :]

    # Collect all proposed renames up front.  A target is a "true conflict" only
    # when it already exists AND is not itself a source that will be renamed away
    # (which would free it up).  Example: `id → hid` AND `ra0010 → id` — not a
    # conflict because :id will be freed before :ra0010 takes its name.
    proposed_renames = Dict(Symbol(r.varkey) => Symbol(r.varname)
                            for r in eachrow(explicit_vars) if r.varkey != r.varname)

    function _apply_renames!(target_df)
        existing  = Set(propertynames(target_df))
        rdict     = Dict{Symbol, Symbol}()
        to_drop   = Symbol[]
        for (src, tgt) in proposed_renames
            src ∈ existing || continue
            if tgt ∈ existing && !haskey(proposed_renames, tgt)
                push!(to_drop, src)
            else
                rdict[src] = tgt
            end
        end
        rename!(target_df, rdict)
        isempty(to_drop) || select!(target_df, Not(to_drop))
        return rdict, to_drop
    end

    rename_dict, redundant_srcs = _apply_renames!(df)
    _parse_columns!(df, explicit_vars)

    # Determine output names of essential HFCS columns (may have been user-renamed).
    # `ids_full` extends `ids` with these so they appear in every output DataFrame.
    essential_names = Symbol[]
    for vk in HFCS_ESSENTIAL_VARKEYS
        src = Symbol(vk)
        if haskey(rename_dict, src)
            push!(essential_names, rename_dict[src])
        elseif src ∈ redundant_srcs
            # Dropped because target already existed — find the surviving name
            for r in eachrow(explicit_vars)
                Symbol(r.varkey) == src || continue
                push!(essential_names, Symbol(r.varname))
                break
            end
        elseif src ∈ propertynames(df)
            push!(essential_names, src)
        end
    end
    ids_full = unique([ids; filter(col -> col ∈ propertynames(df), essential_names)])

    # ── Build one DataFrame per non-transfer level ───────────────────────────
    result = Dict{String, DataFrame}()

    for lvl in unique(other_vars.level)
        # Individual level is handled separately from person-file data (see below)
        (lvl == "individual" && !isnothing(df_individual)) && continue
        lvl_rows  = other_vars[other_vars.level .== lvl, :]
        lvl_type  = other_type[other_vars.level .== lvl]
        lvl_expl  = lvl_rows[lvl_type .!= "prefix", :]
        lvl_pref  = lvl_rows[lvl_type .== "prefix",  :]

        pref_cols = filter(col -> any(startswith(col, p) for p in lvl_pref.varkey), names(df))
        keep      = unique([string.(ids_full); string.(lvl_expl.varname); pref_cols])
        keep      = filter(col -> col in names(df), keep)
        result[lvl] = select(df, keep)
    end

    # ── Build individual DataFrame from person-level data (p files) ───────────
    if !isnothing(df_individual)
        df_ind   = copy(df_individual)
        ind_rows = other_vars[other_vars.level .== "individual", :]
        ind_type = other_type[other_vars.level .== "individual"]
        ind_expl = ind_rows[ind_type .!= "prefix", :]

        # Apply renames using the same proposed_renames dict, but only for
        # columns that actually exist in the person DataFrame.
        _apply_renames!(df_ind)
        _parse_columns!(df_ind, ind_expl)

        # Enrich with household-level columns (country, hhid, hhwg, …) that are
        # not already in the person DataFrame.  Only request columns df_ind lacks.
        base_join    = filter(c -> c in names(df_ind), string.([:year, :imputation, :hid]))
        new_cols     = filter(c -> c in names(df) && c ∉ names(df_ind), string.(ids_full))
        hh_extra     = unique(select(df, [base_join; new_cols]))
        isempty(base_join) || isempty(new_cols) ||
            (df_ind = leftjoin(df_ind, hh_extra; on=base_join))

        keep_ind = unique([string.(ids_full); string.(ind_expl.varname)])
        keep_ind = filter(col -> col in names(df_ind), keep_ind)
        result["individual"] = select(df_ind, keep_ind)
    end


    if nrow(stack_vars) > 0
        df_tr = select(df, string.(ids_full))

        for r in eachrow(stack_vars)
            stem = r.varkey
            # Collect {stem}{digits} columns (e.g. hh0501, hh0502, hh0503)
            matched = sort(filter(col ->
                startswith(col, stem) && !isempty(col[length(stem)+1:end]) &&
                all(isdigit, col[length(stem)+1:end]),
                names(df)))
            for col in matched
                df_tr[!, col] = df[!, col]
            end
        end

        # pivot_longer with pivot_sep="" matches ^{stem}\d+$ and extracts the
        # trailing digit(s) as the transfer index (works for indices 1–9).
        pivot_dict = Dict(r.varkey => r.varkey for r in eachrow(stack_vars))
        df_tr = DataReader.pivot_longer(df_tr, ids_full, pivot_dict;
                                        pivot_key=:transfer_num, pivot_sep="")

        # Rename stems to their output names and apply parsetype conversions
        rename!(df_tr, Dict(Symbol(r.varkey) => Symbol(r.varname)
                            for r in eachrow(stack_vars) if r.varkey != r.varname))
        _parse_columns!(df_tr, stack_vars)
        result["transfer"] = df_tr
    end

    # ── Build transfer DataFrame — digit+letter stack ──────────────────────────
    # Handles columns like hh0301a-i where the digit is the transfer number and
    # the trailing letter becomes a separate output column (form_a, form_b, …).
    # If parallel columns for transfers 2 & 3 (hh0302x, hh0303x) are absent from
    # the data those slots remain missing, which is correct.
    if nrow(lettered_vars) > 0
        for r in eachrow(lettered_vars)
            stem    = r.varkey
            outname = r.varname

            # Find all {stem}{digits}{letter} columns in the loaded data
            matched = sort(filter(col ->
                startswith(col, stem) && !isempty(col[length(stem)+1:end]) &&
                isletter(last(col)) && !isempty(col[length(stem)+1:end-1]) &&
                all(isdigit, col[length(stem)+1:end-1]),
                names(df)))
            isempty(matched) && continue

            form_type = Union{Missing, nonmissingtype(eltype(df[!, first(matched)]))}

            get_num(col) = col[length(stem)+1 : end-1]   # digits between stem and letter
            get_ltr(col) = last(col)                      # the trailing letter

            nums    = sort(unique(get_num(c) for c in matched))
            letters = sort(unique(get_ltr(c) for c in matched))

            # One sub-DataFrame per transfer number; stack them into long format
            dfs_per_num = DataFrame[]
            for num in nums
                sub = select(df, string.(ids_full))
                sub[!, :transfer_num] = fill(parse(Int, num), nrow(sub))
                for ltr in letters
                    src     = stem * num * string(ltr)
                    colname = Symbol(outname * "_" * string(ltr))
                    sub[!, colname] = src in names(df) ?
                        df[!, src] :
                        Vector{form_type}(missing, nrow(sub))
                end
                push!(dfs_per_num, sub)
            end

            df_form = vcat(dfs_per_num...)

            if haskey(result, "transfer")
                leftjoin!(result["transfer"], df_form; on=[string.(ids_full); ["transfer_num"]])
            else
                result["transfer"] = df_form
            end
        end
    end

    # ── Drop all-missing transfer rows, then sort ─────────────────────────────
    if haskey(result, "transfer")
        df_tr   = result["transfer"]
        payload = Symbol.(setdiff(names(df_tr), [string.(ids_full); ["transfer_num"]]))
        isempty(payload) || filter!(
            row -> any(!ismissing(row[c]) for c in payload),
            df_tr
        )
        sort!(df_tr, [ids; [:transfer_num]])
        result["transfer"] = df_tr
    end

    # ── Optional income aggregates ────────────────────────────────────────────
    if process_incomes && haskey(result, "household")
        df_hh = result["household"]
        req   = [:di1100, :di1200, :hg0310, :hg0410, :hg0510, :pens]
        if all(c -> c in Symbol.(names(df_hh)), req)
            df_hh[!, :incL] = @. coalesce(df_hh.di1100, 0.0) + coalesce(df_hh.di1200, 0.0)
            df_hh[!, :incK] = @. coalesce(df_hh.hg0310, 0.0) + coalesce(df_hh.hg0410, 0.0) + coalesce(df_hh.hg0510, 0.0)
            df_hh[!, :incT] = @. df_hh.incL + df_hh.incK + coalesce(df_hh.pens, 0.0)
        end
    end

    # ── Final cleanup ─────────────────────────────────────────────────────────
    for (_, dfl) in result
        _disallow_missing_where_possible!(dfl)
        sort_ids = filter(c -> c in names(dfl), string.(ids))
        sort!(dfl, sort_ids)
    end

    return NamedTuple(Symbol(k) => v for (k, v) in result)
end


# ── Public entry point ────────────────────────────────────────────────────────

"""
    read_hfcs(datadir, identifier_ranges; kwargs...) -> NamedTuple

Load HFCS data and return a NamedTuple with one DataFrame per data level
(`:household`, `:individual`, `:transfer`).

# Keyword arguments
- `process_incomes::Bool=false`: when `true`, add `incL`, `incK`, `incT` aggregates
  to the household DataFrame (requires the relevant income columns to be in the var list).
- `varlists_dir`: directory for the var-list CSV (default: `var_lists/` at repo root).
- `varlist_filename`: CSV file name (default: `"hfcs_vars.csv"`).
- Any further keyword arguments are forwarded to `CSV.read`.

# Example
```julia
identifier_ranges = (:year => [2014, 2017, 2021], :imputation => 1:5)
hfcs = read_hfcs(datadir, identifier_ranges; process_incomes=true)
# hfcs.household, hfcs.individual, hfcs.transfer
```
"""
function read_hfcs(
    datadir::String,
    identifier_ranges;
    process_incomes::Bool    = true,
    varlists_dir::String     = joinpath(BASE_FOLDER, "var_lists"),
    varlist_filename::String = "hfcs_vars.csv",
    kwargs...
)
    _wrap(v) = v isa AbstractVector ? v : [v]
    normalized = Tuple(p.first => _wrap(p.second) for p in identifier_ranges)

    vars = CSV.read(joinpath(varlists_dir, varlist_filename), DataFrame; comment="#")

    # ── Household-level data (h, hn, d files) ────────────────────────────────
    @info "Reading household-level data."
    df = read_database(
        datadir, normalized, get_household_id_var;
        varlists_dir, varlist_filename,
        filefinder, makeunique=true, do_rename=false, get_select_fn,
        kwargs...
    )

    # ── Individual-level data (p files) — only when requested in the var list ─
    has_ind = "level" in names(vars) &&
              any(coalesce.(string.(vars.level), "household") .== "individual")
    df_ind  = if has_ind
        @info "Reading individual-level data."
        read_database(
            datadir, normalized, get_household_id_var;
            varlists_dir, varlist_filename,
            filefinder=p_filefinder, do_rename=false, get_select_fn,
            kwargs...
        )
    else
        nothing
    end

    return postprocess(df, vars; process_incomes, df_individual=df_ind)
end
