# OCSF Schema Server: RAM Requirements

This document records how much memory the Elixir OCSF schema server uses, why, and what that means for
deployment, specifically for running many schema versions on one host.

**Status of the numbers.** Figures marked **(measured)** come from running the server and sampling the
Erlang VM. Figures marked **(estimated)** are assumptions or model outputs and should be replaced with
numbers from your own hosts (see [Collecting production numbers](#collecting-production-numbers)).

## Summary

- One server process with one loaded schema idles at about **300 MB** of Erlang VM memory (measured,
  schema 1.11.0-dev). About 85-90% of that is the decoded schema; the rest is fixed VM and code overhead.
- **HTML page requests are the real memory risk.** Each concurrent page view temporarily allocates about
  **160 MB**, because the whole schema is copied into the request process. Five concurrent page views
  peaked about 0.8 GB above idle, and fifteen peaked about 2.5 GB above idle (measured). Size memory limits
  for the peak, not the idle number.
- JSON API endpoints that return a slice of the schema are cheap (about 16 MB peak at concurrency 5).
- The memory is returned after the burst; there is no leak (measured).
- For 14 schema versions, consolidating into one multi-version server saves roughly **1.2 GB** of fixed
  per-instance overhead compared to 14 single-version containers (estimated), about 25-35% of the total.
  The schema data itself dominates, so the bigger levers are listed under [Reducing memory](#reducing-memory).

## How the server uses memory

The server (`lib/schema/single_repo.ex`) reads one compiled, browser-mode schema file at startup and keeps
it in memory for the life of the process:

- The compiled JSON file is about 45 MB. Decoded into Elixir maps with atom keys it becomes much larger,
  roughly 5-6x.
- Two copies are held: the **full** schema (with the extra information the browser UI needs) and a **clean**
  schema (without it). They share unchanged sub-terms.
- Both live on the heap of a single GenServer process, `Schema.SingleRepo`.
- Every read goes through `GenServer.call`, which **copies the reply into the caller's heap**. Asking for
  the whole schema copies the whole schema. Asking for one key (for example `:classes`) copies only that
  subtree.
- Loading temporarily needs about twice the final size while the JSON is decoded and the clean copy built.

### Idle memory breakdown (measured)

Output of `:erlang.memory()` shortly after startup, schema 1.11.0-dev:

| Category | MB | Notes |
|---|---|---|
| processes | 195 | Process heaps; almost entirely the `SingleRepo` schema copies |
| binary | 60 | Large strings from the JSON decode, stored off-heap |
| code | 18 | Loaded modules (Elixir, Phoenix, Cowboy, this app) |
| ets | 1.4 | |
| atom | 1 | |
| other `system` | ~19 | Allocator bookkeeping, VM structures |
| **total** | **294-298** | |

`:erts_debug.flat_size(Schema.schema()) * 8` is 125,848,992 bytes: the full schema is about **126 MB** of
heap, and this is also exactly what each whole-schema `GenServer.call` copies. The remaining process memory
is the clean copy and garbage-collection slack. Off-heap binaries (the 60 MB) are not copied on message
passing.

Fixed overhead that does not depend on the schema is about **40 MB** of VM memory (measured). Add operating
system resident-size slack and per-container overhead, estimated at **70-120 MB per instance** in total
(estimated; see the model below).

## Request memory: the per-request copy problem

Several code paths fetch the entire schema:

- `PageController`: 7 call sites to `Schema.schema()`, used by the HTML pages (classes, objects, profiles,
  dictionary, categories and others).
- `Schema.clean_schema()` in `validate2`, `validate2_bundle`, `enrich`, and several functions in
  `lib/schema.ex`.

Each of those calls copies the schema out of the `SingleRepo` heap into the request process. The copy is
garbage as soon as the request ends, but while requests overlap the copies add up.

### Measured peaks (schema 1.11.0-dev)

Idle was 298 MB in every run. Memory returned to within about 1 MB of idle within 3 seconds after each run.

| Request | Requests / concurrency | Peak above idle |
|---|---|---|
| `GET /api/version` | 20 / 5 | 0.3 MB |
| `GET /api/classes` | 10 / 5 | 16 MB |
| `GET /classes` (HTML) | 5 / 1 | 222 MB |
| `GET /classes` (HTML) | 20 / 5 | 784-994 MB |
| `GET /classes` (HTML) | 60 / 15 | 2,483 MB |

That is about 160 MB per concurrent HTML request for this schema. Older, smaller schemas will copy less.

**Implication:** a container that idles at 300 MB can briefly need over 1 GB under a modest burst of page
views, and a container memory limit sized to the idle number risks being OOM-killed. These tests are small
(tens of requests on one laptop) and show the shape of the behavior, not production capacity.

## Docker deployment

### Current production architecture (as described by the maintainers)

- One AWS EC2 instance.
- nginx routes `/<version>/...` to the container for that version.
- One Docker container per supported schema version, each running its own Elixir server with one schema
  loaded. The public server currently supports **14** versions, so 14 containers.
- All containers share one host and one pool of RAM; nothing is distributed.

### How this repo's Docker image is built

- Two-stage `Dockerfile` using `mix release`; the runtime image is the release only (no Mix or sources).
- Exposes 8080 (HTTP) and 8443 (HTTPS with a self-signed certificate generated at build time).
- The compiled schema is **not** in the image. It is mounted as a volume and located at runtime through
  `SCHEMA_FILE`.
- The repo's `Dockerfile` is Alpine-based (`elixir:1.19.7-alpine`). Production containers were described as
  Debian-based. The C library and memory allocator differ (musl vs glibc), which can change how much memory
  the VM retains after a peak. Measure the image you actually deploy.
- There are no memory limits, restart policies, or health checks defined in this repo. Any limits are set
  by whatever launches the containers.

### Accounting for the containers (estimated model)

Per container:

```
container memory = schema data
                 + VM fixed overhead (~40 MB, measured)
                 + resident-size slack / allocator headroom (~30-60 MB, estimated)
                 + Docker per-container overhead (~5-10 MB, estimated)
```

Shared pieces (the image's files and the VM binary) are shared across containers through the host page
cache, so they are not counted once per container. That leaves **about 90 MB of non-schema overhead per
instance** (range 70-120 MB).

For 14 versions, with all schemas resident in both designs:

| Average schema data per version | 14 containers | One multi-version server | Saving |
|---|---|---|---|
| 150 MB (older schemas smaller) | 3.4 GB | 2.2 GB | 1.2 GB (35%) |
| 250 MB (all like 1.11) | 4.8 GB | 3.6 GB | 1.2 GB (25%) |

The saving is (N-1) x per-instance overhead = 13 x ~90 MB, about 1.2 GB. The per-version schema sizes in the
table are assumptions: only 1.11.0-dev was measured.

### Effects beyond the fixed overhead

1. **Pooled burst headroom.** Each container must survive its own page-request bursts (about 160 MB per
   concurrent request). One VM shares that headroom across all versions, and it is unlikely every version
   bursts at once.
2. **Startup and deploy peaks.** Loading uses about 2x the steady-state size. If all 14 containers start
   together (deploy, host reboot), the peaks coincide. One server loading versions sequentially does not
   stack them. The ~590 MB resident size seen immediately after startup was observed on macOS and is
   indicative only.
3. **Lazy loading.** If most traffic goes to a few versions, loading the rest on demand and evicting cold
   ones could keep only 3-4 schemas resident, about 1.1 GB instead of 3.4-4.8 GB. This depends on the
   real traffic split, which has not been measured.
4. **Isolation is lost.** A crash or OOM kill in a single multi-version server affects every version, where
   today it affects one. Docker's per-container limits also contain a problem version; one VM cannot do
   that.

### Not measured: resident memory on Linux

Resident-set size was sampled only on a developer Mac, where the OS compresses idle pages (resident size
dropped from 947 MB to 190 MB within seconds of a burst). macOS numbers are not a reliable proxy for what a
Linux container holds after a peak. The container-level figures above are therefore a model, not a
measurement. `docker stats` on the real host is the authority.

## Reducing memory

In rough order of value:

1. **Store the loaded schemas in `:persistent_term`.** Reads do not copy, so the per-request copies (the
   160 MB per page view) largely disappear. This helps the current one-server-per-version design as well,
   by shrinking the headroom each container needs. Schemas are read-mostly and loaded once, which is what
   `:persistent_term` is for.
2. **Avoid whole-schema fetches** in `PageController` and the validators by passing a slice or doing the
   lookup inside the repo process.
3. **Do not keep both copies** if the clean copy can be derived on demand, or for versions only served by
   the API.
4. **Lazy-load and evict** schema versions in a multi-version server.
5. **Consolidate versions** into one server, saving the fixed per-instance overhead (about 1.2 GB for 14
   versions, estimated).

## Reproducing these measurements

Both scripts are in `scripts/`. The server must run as a **named** Erlang node so the probe can attach:

```bash
# Terminal 1: start the server as a named node
SCHEMA_FILE=/path/to/ocsf-schema-browser.json iex --sname ocsf -S mix phx.server

# Terminal 2: send requests and sample :erlang.memory()
scripts/mem-probe.sh --url http://localhost:8080/classes --requests 20 --concurrency 5
```

`scripts/mem-probe.sh` (with `scripts/mem_sampler.exs`) reports memory before the load, the peak during
it, and the value 3 seconds after, plus HTTP status counts and request times. It reports the Erlang VM's
view (`:erlang.memory/0`), not the operating-system resident size.

In an `iex` session on the server:

```elixir
:erlang.memory()
:erts_debug.flat_size(Schema.schema()) * 8        # full schema, bytes (also the per-call copy size)
:erts_debug.flat_size(Schema.clean_schema()) * 8  # clean copy, bytes
Process.info(Process.whereis(Schema.SingleRepo), :memory)
```

### Test conditions

- Schema: `main` branch of `ocsf/ocsf-schema`, version 1.11.0-dev, compiled in browser mode.
- Server: this repo, dev mode, Erlang/OTP 29 from Homebrew, on a developer MacBook.
- Idle readings were taken after startup with no requests; load runs used the commands shown above.

## Collecting production numbers

To replace the estimates above with real values, on the EC2 host:

```bash
docker stats --no-stream --format "table {{.Name}}\t{{.MemUsage}}"   # real memory per container
free -m                                                                # host RAM and headroom
```

and count requests per version prefix from the nginx access logs to see how skewed the traffic is (this
decides whether lazy loading would pay off). The EC2 instance type gives the total RAM budget.

To get per-version schema sizes, compile each supported release tag of `ocsf/ocsf-schema` in browser mode
and record idle `:erlang.memory(:total)` for each.
