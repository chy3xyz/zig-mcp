# zent practices (distilled)

Distilled from zent's `docs/BEST_PRACTICES.md` (the authoritative "how to write
persistence code" guide) and `AGENTS.md`. This is a checklist, not a replacement:
read `build.zig.zon` for the pinned zent ref and open that checkout's
`docs/BEST_PRACTICES.md` when a rule below is load-bearing.

## Pick the API by query shape

- One row / list / count / insert / partial update / delete → `crud_helpers.{first, all,
  count, create, update, delete}`.
- Filter + sort + limit, aggregates → typed `client.X.Query()` (`Count()`, `Sum("col")`).
- Report JOIN + GROUP BY / custom SELECT → `Query().Modify(…).Scan(Row)`; scalar after a
  Modify → `ScanInt` / `ScanOne`.
- Two tables, a `CASE`, a correlated subquery, multi-root `UPDATE … FROM` → raw
  `driver.query` / `driver.exec`. Do not force a builder to express SQL you can write in one
  raw line.
- `crud_helpers` (stateless free functions) vs `CrudService` (stateful; `tenant_id` is a
  **parameter** on every op including `create`, and it emits created/updated/deleted events):
  default to `crud_helpers`; reach for `CrudService` for a uniform tenant boundary or an
  outbox / audit hook.

## Memory: one page, one release mechanism

- Owned results: `first` → `client.<entity>.deinitRow(&e)`; `q.All()` → `q.deinitRows(&rows)`
  (frees the page **and** the list; a second call is a no-op); raw `driver.query` →
  `rows.deinit()`.
- Arena pages (`AllIn` / `FirstIn` / `SaveIn` / `ScanIn` / `ScanOneIn` / `queryRowsIn`):
  `arena.deinit()` is the **only** release. Never call `deinitRow`, `deinitRows`,
  `deinitEntity`, `deinitScanRows` or `freeOwnedStrings` on them — that frees the same memory
  twice. Never mix the two mechanisms on one page.
- `var`, never `const`, for `first` / `create` results: they are released through a mutable
  pointer, and `const` makes `deinitEntity` a comptime error.
- Never let a mapper return a string literal for an owned field — `Rows(T).deinit()` will try
  to `free` it. Return `!T` and `try allocator.dupe(...)`.
- `getOwned` / `dupeEntityTo` copy into **your** allocator: release with that allocator
  (`deinitRowWith(allocator, &e)`), not the client's `deinitRow` (mismatched free).
- HTTP handlers: prefer the request arena (`AllIn`) over the client allocator.

## Raw SQL is unscoped by default

- `driver.query` / `driver.exec`, `crud_helpers.queryRows` and `queryCtx` / `execCtx` bypass
  the builders, and the builders are where privacy and interceptors live. Splice the contract
  in yourself: `zent.scope.forClient(infos, "order", &client.order, …)` +
  `zent.scope.withClause(scope, alloc, sql, has_where)`.
- Set `.alias` whenever the statement joins anything (an unqualified injected predicate turns
  ambiguous), `.arg_index = head_arg_count + 1` when the head binds its own arguments, and
  `.op = .update` / `.delete` for writes. Fail-closed: a table with a privacy policy and no
  `privacy_ctx` answers `error.PrivacyDenied` rather than an unscoped fragment.
- Already scoped, nothing to do: `QueryBuilder`, `joinEdge`, `crud_helpers` entity helpers,
  `entql`. `QueryBuilder.Modify` scopes the **root only** — joined tables inside a Modify are
  not auto-scoped.
- PostgreSQL dialect: `$1, $2, …` placeholders (never `?`); quote reserved words (`"key"`,
  `"order"`, `"user"`, `"values"`); qualify `is_delete` in a JOIN; upserts are
  `ON CONFLICT (cols) DO UPDATE SET x = EXCLUDED.x` and need a UNIQUE constraint on `(cols)`.

## Row values are borrowed

- `row.getText` / `getBlob` return a view into driver memory, valid until the next
  `Rows.next()` or `rows.deinit()` — whichever comes first. Copy while the row is current:
  `row.textDup(allocator, i)` / `blobDup`, or `allocator.dupe`. Code that looks correct on
  PostgreSQL (whose pointer outlives the row) dangles on SQLite and MySQL.

## Counts, nullability, column types

- `rows_affected` is not portable: MySQL reports **changed** rows, PostgreSQL and SQLite
  report **matched** ones. Never `if (affected == 0) return error.NotFound` — re-check
  existence (`crud.update` does this since v0.64).
- Read `res.rows_affected_known` **before** `res.rows_affected == 0`: a driver that never
  obtained a count answers `0`, which reads as "nothing matched".
- Prefer `Row.tryGet*` for required columns (NULL is an error); keep `get* orelse` only where
  NULL genuinely means 0 / empty (nullable column, LEFT JOIN, expression).
- Money: `field.Decimal`, never `field.Float`. `field.String` for anything indexed, unique or
  defaulted (MySQL refuses UNIQUE / DEFAULT / a plain index on `TEXT`); `field.Text` for
  genuinely unbounded content.

## Connection pool

- The default `max_wait_ms = 0` is fail-fast: saturation returns `error.PoolExhausted`
  immediately. Request-serving apps start from `Options.productionRecommended()`
  (`max_wait_ms = 2000`, `health_check_on_borrow`, idle/lifetime caps) and overlay
  `connect` / size. Size `max_connections` so `instances × max_connections` fits the server.
- `health_check_on_borrow` pings outside the pool mutex, but is off by default — measure
  before enabling it against a remote database.
- `deinit` requires quiescence: no thread inside `borrow` / `release` / `asDriver`, including
  borrowers parked waiting for a connection.
- There is no background reaper: call `reapIdleConnections` / `pingIdleConnections` from your
  own timer, and note `min_connections` is warmed at `init` only, never maintained.
- Metrics: `zent.sql_pool_metrics.Bridge` + `Options.metrics` renders `zent_pool_*`
  (`in_use` / `available` / `waiters` / `oldest_borrow_ms` / `exhausted_total` /
  `borrow_wait_ms_*` / `error_total{kind}`).
