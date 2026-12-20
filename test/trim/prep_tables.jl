# Seed the containers entry's run directory (#1971), after `prep.jl` has seeded it: the scratch tables `ResultCopy` and `ResultTally` (keyless), and
# five results of the 2008 Brazilian Grand Prix, by five drivers of their own, beside the Monaco result `prep.jl` seeds.
# The 2008 results are then six rows: positions 1, 1, 2, 3, 4, 5, six drivers. Under the JIT; the binary does not
# `migrate` (#1603).
#   julia --project=test/trim test/trim/prep.jl <run dir>
#   julia --project=test/trim test/trim/prep_tables.jl <run dir>
using TrimF1, PormG, Dates
const M = TrimF1.M

dir = abspath(ARGS[1])
TrimF1.boot!(dir)
PormG.Migrations.ensure_table!(M.ResultCopy, TrimF1.KEY)
PormG.Migrations.ensure_table!(M.ResultTally, TrimF1.KEY)   # keyless: the keyless delete step (#1971 review)
brazil = M.Race.objects.filter("year" => 2008, "round" => 18).values("raceid").list()[1]["raceid"]
for (position, surname) in enumerate(("Massa", "Alonso", "Räikkönen", "Vettel", "Hamilton"))
    M.Driver.objects.create("surname" => surname)
    driver = M.Driver.objects.filter("surname" => surname).values("driverid").list()[1]["driverid"]
    M.Result.objects.create("raceid" => brazil, "driverid" => driver, "position" => position)
end
println("prepped tables ", dir)
