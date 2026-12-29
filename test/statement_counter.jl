# ============================================================
# test/statement_counter.jl — how many statements a block sends, on any engine (#2045)
#
#     include(joinpath(@__DIR__, "..", "statement_counter.jl"))
#     rows, sent = StatementCounter.count_statements(() -> query.list())
#     …
#     StatementCounter.uninstall!()      # at the end of the file
#
# `ConnectionPool._execute_async` is where every `fetch` and `fetch_async` hands its statement to a driver.
# `install!` adds one method per pool type, more specific than PormG's, which notes the SQL and calls PormG's own
# through `invoke`: nothing is replaced. The SQL is kept without its values. `uninstall!` deletes the methods, so
# the files that run after it in the same process test PormG's own dispatch. A transaction's BEGIN and COMMIT take
# another path and are not counted.
# ============================================================
module StatementCounter
import PormG
const CP = PormG.ConnectionPool

const SENT = String[]
const COUNTING = Ref(false)
const GUARD = ReentrantLock()
const INSTALLED = Method[]

_note(sql) = (COUNTING[] && lock(() -> push!(SENT, String(sql)), GUARD); nothing)

function install!()
    isempty(INSTALLED) || return nothing
    before = Set(methods(CP._execute_async))
    @eval CP begin
        _execute_async(pool::SQLiteConnectionPool, @nospecialize(conn), sql, params, decode::Nothing) =
            ($_note(sql); invoke(_execute_async, Tuple{PormGSQLite,Any,Any,Any,Nothing}, pool, conn, sql, params, decode))
        _execute_async(pool::SQLiteConnectionPool, @nospecialize(conn), sql, params, decode) =
            ($_note(sql); invoke(_execute_async, Tuple{PormGSQLite,Any,Any,Any,Any}, pool, conn, sql, params, decode))
        _execute_async(pool::PostgresConnectionPool, @nospecialize(conn), sql, params, decode) =
            ($_note(sql); invoke(_execute_async, Tuple{PormGPostgres,Any,Any,Any,Any}, pool, conn, sql, params, decode))
        _execute_async(pool::MySQLConnectionPool, @nospecialize(conn), sql, params, decode) =
            ($_note(sql); invoke(_execute_async, Tuple{PormGMySQL,Any,Any,Any,Any}, pool, conn, sql, params, decode))
    end
    append!(INSTALLED, setdiff(Set(methods(CP._execute_async)), before))
    return nothing
end
uninstall!() = (foreach(Base.delete_method, INSTALLED); empty!(INSTALLED); nothing)

# `f()`'s value and the statements sent while it ran, by any task.
function count_statements(f)
    lock(() -> empty!(SENT), GUARD)
    COUNTING[] = true
    value = try
        Base.invokelatest(f)
    finally
        COUNTING[] = false
    end
    return value, lock(() -> copy(SENT), GUARD)
end

install!()
end
