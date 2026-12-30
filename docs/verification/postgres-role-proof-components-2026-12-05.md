# PostgreSQL role-proof component profile

With one client on a warmed pool, runtime role revalidation was the largest
measured span for this public typed note read. With eight clients, waiting for
a database permit dominated. On the final corrected query, retaining the
statement plan reduced median role-proof time in each of the four sampled
domain and client combinations. The runtime still executes the exact role
predicate on every checkout.

The final guard is `212dd01d32290c7a9d215d92fd965e513f3b4d33`. Direct and
Static use identical role SQL, SHA-256
`a54cc87d0afedf17745b8364c893e82a1078cb84edd37f784d66daa2309ed4d5`.
The Static candidate changes the Caqti preparation policy only. It does not
cache the checked role or its privileges.

## Component spans

Four independent runs used Direct, Static, Static, then Direct. Each run
used PostgreSQL 19.0 with `fsync=on` on the private Unix socket. Each
listener warmed 128 validated reads and then recorded 512 more, using the
same public note route, 64 seeded rows, two database connections and 16
aggregate database waiters. The probe worked from before request parsing
through the normal writer completion and retained no request or response
data. Python clients verified every response's status, content type, and
exact note bytes. No throughput timing was collected.

The ranges are the two observed run medians in microseconds. The permit
span includes its deadline and cancellation bookkeeping. The connection
guard includes selecting and validating the idle connection. Role and note
spans include client-side database I/O and scheduler delay. HTTP residual
subtracts the whole pool span from each completed wire sample before
aggregation, and excludes connection accept and idle wait. It includes
parsing, dispatch, response creation and the completed write. These are wall
spans with instrumentation on a shared host.

| HTTP mode | Clients | Permit Direct | Permit Static | Guard Direct | Guard Static | Role Direct | Role Static | Note Direct | Note Static | HTTP residual Direct | HTTP residual Static |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| single | 1 | 27–28 | 27–27 | 7–8 | 5–7 | 432–464 | 126–136 | 67–73 | 60–64 | 62–68 | 55–58 |
| single | 8 | 1,553–1,672 | 855–876 | 6–6 | 5–5 | 426–453 | 170–177 | 74–82 | 90–94 | 65–73 | 77–81 |
| dual | 1 | 27–27 | 27–28 | 7–8 | 6–7 | 438–439 | 138–139 | 68–69 | 64–69 | 60–66 | 58–62 |
| dual | 8 | 1,670–2,180 | 686–975 | 6–7 | 6–6 | 458–477 | 168–170 | 81–83 | 89–93 | 71–73 | 77–79 |

## PostgreSQL plan controls

Owned PostgreSQL 15.20 and 19.0 each executed 32 `EXPLAIN ANALYZE` samples per
variant and membership state after eight warmups, with per-node timing
disabled. The no-membership login had a direct column grant. The member
case added a safe reader role. Static used a prior `PREPARE`. Both retain
the exact corrected SQL. The scratch membership gate adds a same-statement
existence check for direct catalog memberships before recursive reachability.
The correlated variant also constrains the own-role hazard scan to each
selected role OID. Both exploratory variants retained the same hazard checks.

The gate skipped recursion for a login without memberships. Catalog block
hits were unchanged in that case, and prepared execution did not improve
consistently across both PostgreSQL versions. The safe-member case acquired
extra catalog blocks in both variants. Neither SQL rewrite is proposed.
Preparing the unchanged query removed most measured planning overhead.

| PG major | SQL | Explicit membership | Direct planning (μs) | Static planning (μs) | Direct execution (μs) | Static execution (μs) | Recursive loops | Catalog block hits |
| --- | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 15 | direct | none | 205.5 | 2.0 | 84.0 | 74.0 | 1 | 21 |
| 15 | direct | read only | 209.5 | 3.0 | 134.5 | 114.0 | 1 | 40 |
| 15 | gate | none | 225.0 | 2.0 | 83.5 | 78.0 | 0 | 21 |
| 15 | gate | read only | 229.5 | 3.0 | 136.5 | 135.5 | 1 | 41 |
| 15 | gate-correlated | none | 203.0 | 2.0 | 75.0 | 72.0 | 0 | 21 |
| 15 | gate-correlated | read only | 223.5 | 2.0 | 135.5 | 118.0 | 1 | 42 |
| 19 | direct | none | 206.0 | 2.0 | 73.5 | 68.5 | 1 | 22 |
| 19 | direct | read only | 217.5 | 2.5 | 116.0 | 105.5 | 1 | 42 |
| 19 | gate | none | 265.0 | 3.0 | 84.0 | 66.5 | 0 | 22 |
| 19 | gate | read only | 266.5 | 4.0 | 129.0 | 118.5 | 1 | 43 |
| 19 | gate-correlated | none | 218.0 | 4.0 | 71.0 | 77.0 | 0 | 22 |
| 19 | gate-correlated | read only | 260.5 | 5.0 | 129.0 | 123.5 | 1 | 44 |

## Qualification

Owned PG15.20 dev and PG19.0 release runs passed all 66 focused PostgreSQL
tests and the domain-pool gates. The strengthened warm-checkout test primes
one physical backend eight times, changes the role's schema privilege from
a separate owner, and verifies the same idle backend refuses before invoking
application code. The refused backend closes. After restoration a fresh
backend succeeds. The final guard's existing controls separately exercise
assumable owners and elevated roles, inherited read grants, delegated
membership administration and mismatched session/current identity.

The scratch probe starts at `d09246f21dae735cd232b7e8f223d5590fc6247b` in the
local component-probe checkout. The source hooks and candidate SQL probes
were kept outside the product build. Raw profile summaries are retained below.

| Scratch executable | SHA-256 |
| --- | --- |
| Direct | `679a3fc0e56a2f9279ca6939f5c6e592756ebfb8452850b9a90255ea430c40b3` |
| Static | `7a98ee245f402c5cc993622238e1dc3f1e8b23128d3a63d7ce8410bd070781a1` |

Component and EXPLAIN records (historical material omitted).
