using ReadHFCS

# Preliminaries
datadir = joinpath(pwd(), "..", "..", "..", "Datos", "HFCS")

# Read HFCS data — returns a NamedTuple with one DataFrame per data level.
# Set process_incomes=true to also compute incL, incK, incT in the household table.
hfcs = read_hfcs(datadir, identifier_ranges; process_incomes=true)

# Access each level
hfcs.household   # one row per (year, imputation, household)
hfcs.individual  # individual (household-head) characteristics
hfcs.transfer    # one row per (year, imputation, household, transfer slot)

# Example: keep only French households
filter!(row -> row.pais == "FR", hfcs.household)