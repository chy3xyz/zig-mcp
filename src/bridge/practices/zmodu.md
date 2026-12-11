# zmodu practices (distilled)

Distilled from zmodu's own `AGENTS.md` ("AI Agent Guide") plus behaviour verified in
its source. This is a checklist, not a replacement: read `build.zig.zon` for the
pinned zmodu ref, and open that checkout's `AGENTS.md` / `docs/guide/BEST_PRACTICES.md`
when a rule below is load-bearing for what you are about to write.

## Routing and auth

- Production routes are declared as a comptime `pub const routes` catalog and wired with
  `Router(State).scope(...).mountAll`. Runtime registration (`router.scope(prefix)`) does
  **not** enter the catalog, so the permission gate and OpenAPI cannot see it — never use it
  for a route that needs auth or audit. `server.group(...)` is removed (compile error).
- Auth path A: `http.authFromCatalog(jwtBackendWithPermissions, reject = problemReject)` plus
  `permissionGateWith(.rbac)` (older alias `jwtAuthFromCatalogWithPermissions`); call
  `http.useRfc7807Errors()` once at startup. Errors are RFC 7807 `ProblemDetails` — no
  `{code,msg,data}` envelope, no `sendSuccess`/`sendFail`.
- Handlers read identity from attrs: `ctx.userId()`, `ctx.tenantId()`, `ctx.rolesCsv()`,
  `ctx.permissionMatches("portal:shop")`. `user_data` carries the ComptimeRouter `*State`
  only — never an AuthInfo or JWT object.
- WebSocket routes: every `ws_routes` entry must set `.meta.auth = .public` explicitly;
  omitting `.meta` or attaching `permission`/`roles` is a compile error.
- The tenant comes from the JWT `aud` attribute (`.tenant_source = .attr`), never from a
  query parameter (audit b22).

## Outbound calls and blocking I/O

- Outbound HTTPS goes through `zmodu.http.HttpClient` (TLS pool, CA rescan, `timeout_ms`).
  A bare `std.http.Client` can hang indefinitely in some deployment shapes — give every
  external call a timeout and a degrade path.
- Blocking TCP dial: `zmodu.netdial.connectBlocking(io, addr)`, or `connectTimeout` when you
  need a bound. `std`'s connect can panic on the EINTR→EISCONN retry, and
  `ConnectOptions.timeout` is not a real bound.
- CSPRNG is `std.Io.randomSecure(io, buf)` (fails with `error.EntropyUnavailable`, no
  fallback). `std.Io.random` falls back to pid + wall clock — never use it for tokens, salts
  or nonces.

## Data layer

- sqlx driver linking is the `-Ddb=` knob (`sqlite|postgres|mysql|all`, default `all`);
  framework tests must stay on `-Ddb=all`.
- `PGSSLMODE` sets the libpq sslmode for zmodu's sqlx client and **defaults to `require`**,
  so a local / TLS-less PostgreSQL aborts startup with
  "server does not support SSL, but SSL was required". Set `PGSSLMODE=prefer`.
- The Redis client parses `REDIS_HOST` with `parseIp4` and does **not** resolve DNS, so a
  hostname fails with `RedisError` — pass an IPv4 literal, or leave it unconfigured. Apps
  that register a Redis health check treat a configured-but-unreachable Redis as DOWN for the
  whole process lifetime; an unconfigured one is not a health failure.
- Declaring `pub const sql_tenant_column` on a tenant model makes isolation compile-time;
  legitimate cross-tenant access is spelled `*Unscoped` so it is visible in review.

## Zig API moves zmodu code depends on

- Removed on 0.17: `std.Thread.Mutex` → `std.Io.Mutex` (`lock(io)` / `unlock(io)`);
  `std.fs.cwd()` → `std.Io.Dir.cwd(io)`; `std.fs.File` → `std.Io.File` (io on every call);
  `std.time.timestamp()` → `Time.wallClockSeconds(io)` (durations use the monotonic
  `Time.monotonicNow*`); `ArrayList(T).init(a)` → `.empty` + allocator per call;
  `usingnamespace`.
- Deprecated, migrate on sight: `std.fmt.allocPrint(a, …)` → `a.print(…)`;
  `std.builtin.*` → `std.lang.*`; `builtin.os.tag` → `builtin.target.os`.
- 0.18 line: `std.Io.Dir.Walker.deinit` takes an `io` argument (0.17 takes none), so a
  walker release needs a version branch if you support both.

## Ops

- `zmodu doctor` is the architecture gate (exit 1 on blockers) — put it in CI; module
  dependencies are checked at compile time by `build(.{...})`, and cross-module `@import` of
  another module's internals is what `doctor` reports.
- Multi-replica: guard cron and migration runners with `cron.setLock(...)` /
  `runner.setLock(...)`, otherwise every replica repeats the side effects.
- Metric labels use `ctx.route_template`, never raw paths, ids or user input (cardinality).
- `zig build test` caches the **run** too: a second invocation prints "run test cached" and
  executes nothing. Force a real run when you need evidence that tests passed.
- Uploads: `http.extractMultipart(ctx, mp)` + `http.UploadGuard.checkForm(&form, …)` (magic
  bytes, not extension or `Content-Type`; SVG is a script container). Keep
  `Multipart.Config.forBodyLimit(n)` and `Server.Config.max_body_size` on the same number or
  the server 413s before the multipart limit can fire.
- Run `zmodu.Preflight.run(...)` at startup: it blocks placeholder secrets and broken config
  before the process serves traffic.
