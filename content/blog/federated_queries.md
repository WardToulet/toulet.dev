+++
title = "Distributed queries in an aggregate system"
date = 2026-06-27
draft = true
description = "How bindings let the query engine cross datasource boundaries while keeping each aggregate fully owned by one service — and how this differs from SQL federation and GraphQL."
tags = ["trellis", "identity", "query", "distributed"]

[extra]
series = "trellis"
+++

An aggregate owns its data. That sentence has consequences.

In a system where each aggregate type is owned by one service and stored in one
datasource, queries that cross aggregate boundaries cannot be resolved by a
single service. There is no shared database to join across. There is no global
schema to query. To read session state together with entitlement state together
with profile state, the query engine must coordinate across independent stores,
each of which knows nothing about the others.

This is the distributed query problem, and it is not unique to Trellis. SQL
federation systems solve it with a query planner that routes across catalogs.
GraphQL federation solves it with a gateway that stitches subgraph responses.
Trellis solves it with aggregate bindings. The mechanisms share surface
similarities and diverge in ways that matter. This post explains the binding
model, how it integrates with the aggregate data model, and where the
differences with existing systems lie.

## One aggregate, one datasource

The ownership constraint is not a technical convenience. It is a load-bearing
design decision.

A mutating service owns its aggregate type. It defines what fields exist, what
commands are valid, what effects are allowed. No other service writes to it.
This is what makes the aggregate a reliable unit: its state follows from a
known sequence of commands through a known mutation model, applied by a single
authoritative owner.

That ownership extends to storage. The aggregate lives in the datasource the
owning service controls. A session aggregate lives in whatever store the
session service uses. A user profile lives in whatever store the profile
service uses. The two stores have no visibility into each other.

A query for session state is a call to the session provider. A query for
profile state is a call to the profile provider. A query that needs both is
two calls, coordinated by something that sits above both providers.

That coordinator is the query engine. How it knows which calls to make, in
what order, and what to assemble from the results is determined by the binding
declarations on the aggregate types involved.

Each mutating service binds its datasource to the federation by registering a
provider: an adapter that speaks the query engine's fetch protocol regardless
of what storage technology sits underneath. One provider wraps an event store.
Another wraps an LDAP directory. Another wraps a relational database. The
query engine does not know or care — it issues a typed fetch, and the provider
translates it.

![Diagram showing a Service box at the top, a Query Planner box below it
connected by an arrow, three Provider boxes below the planner each connected
by arrows, and datasource labels (EventStore, LDAP, SQL) below each provider
— illustrating that the query engine routes through a provider abstraction
and is agnostic to storage technology](/images/query-provider-abstraction.svg)

## Bindings as the cross-datasource primitive

A binding is a schema-declared expression that evaluates over the stored fields
of an aggregate to yield the identifier of a bound aggregate. It lives in the
aggregate type definition alongside virtual properties and is evaluated at query
time, not stored as a separate field.

```
session aggregate {
  factors: [...string]
  userId:  string           -- stored: the raw user identifier

  bind UserProfile via UserProfile(userId)   -- expression: resolves to UserProfile identifier
}
```

`UserProfile(userId)` is an expression: given the aggregate's current `userId`
field, produce the identifier of the corresponding `UserProfile` aggregate. The
query engine evaluates this expression after fetching the aggregate. If `userId`
is absent from the aggregate's current state, the expression cannot resolve and
the traversal does not proceed.

The binding registry maps `UserProfile` to its owning provider. The engine takes
the resolved identifier and issues a typed fetch to that provider. The fetch
returns the profile's stored state. The engine assembles the result.

```
session:  { factors: ["passkey"], userId: "u_alice" }

-- query needs: { factors, profile.department }
-- plan:
   step 1:  fetch Session("s_01HXYZ")
            → { factors: ["passkey"], userId: "u_alice" }
   step 1b: evaluate bind expression UserProfile(userId)
            → identifier: "up_alice"
   step 2:  fetch UserProfile("up_alice")    [depends on step 1 → binding expression]
            → { department: "engineering", ... }
   step 3:  project
            → { factors: ["passkey"], department: "engineering" }
```

The expression can be a direct field reference or a computation over multiple
fields. What matters is that it is pure: it reads stored fields of the aggregate
and produces an identifier. It makes no network calls and has no side effects.

The full mechanics of how the query engine builds and executes this plan —
dependency ordering, parallel execution where possible, projection pruning —
are covered in the [query plans post](@/blog/trellis-query-plans.md). Here the
focus is on what a binding is and what it makes possible.

## The binding is derived; the fields it reads are stored

A binding is not a field written by a task. The binding expression is
schema-declared and evaluated at query time. What is stored in the aggregate
are the raw fields the expression reads.

In the session example, `userId` is a stored field. It was written to the
aggregate by whatever task authenticated the user and identified their account.
The binding expression `UserProfile(userId)` is declared in the schema, not
produced by any effect. When the query engine needs to traverse to `UserProfile`,
it evaluates the expression against the session's current state. There is no
`profileBinding` field to look up — only `userId` and the expression that
transforms it.

This makes bindings closer in character to virtual properties than to foreign
keys. Both are pure expressions evaluated at read time over stored aggregate
fields. The difference is in what they produce:

```
-- virtual property: expression → lattice value (for policy evaluation)
virtual levelOfAuthority: "low" | "medium" | "high" {
  "high" if { factors: [..., "hardware-token"] }
  ...
}

-- binding: expression → aggregate identifier (for cross-datasource traversal)
bind UserProfile via UserProfile(userId)
```

Both are declared in the schema by the schema owner. Both are evaluated by the
query engine. Neither requires a field to be stored in the aggregate beyond
the inputs the expression reads.

The consequence for traversal: if the aggregate does not currently hold the
fields the binding expression references, the expression cannot be evaluated
and the binding does not resolve. A session that has not yet established a
`userId` — perhaps authentication has not progressed far enough — cannot be
traversed to `UserProfile` regardless of whether a matching profile exists.

## Schema-declared traversal

The query engine only follows bindings that are declared on the aggregate type.
It does not discover new datasources dynamically. It does not accept a query
that requests traversal to an aggregate type not declared as reachable from the
root.

```
-- declared: session binds to UserProfile via userId
session aggregate {
  userId: string

  bind UserProfile via UserProfile(userId)
}

-- declared: UserProfile binds to Entitlement via entitlementId
userProfile aggregate {
  entitlementId: string

  bind Entitlement via Entitlement(entitlementId)
}

-- query can traverse: Session → UserProfile → Entitlement
-- query cannot traverse: Session → Entitlement directly
-- query cannot traverse: Session → any undeclared type
```

Traversal depth follows from the binding chain. The query engine walks as far
as the declared bindings allow, pruned to what the caller's projection actually
requires. It does not walk further.

Adding a new traversal path requires updating an aggregate type definition. The
schema owner and the service owner must agree that the relationship should
exist. It is not possible to issue an ad hoc query that joins two aggregates
that have no declared binding between them.

## Bindings are fetched on demand

Declaring a binding on an aggregate type does not mean that binding is always
followed. The query engine only evaluates a binding expression and issues the
resulting fetch if the caller's projection requires it.

```
-- Session declares two bindings:
session aggregate {
  userId:    string
  deviceId:  string

  bind UserProfile via UserProfile(userId)
  bind DeviceRecord via DeviceRecord(deviceId)
}

-- Query A: only needs factors
query { aggregate: Session("s_01HXYZ"), projection: { factors } }
-- plan: fetch Session only. Neither binding is evaluated.

-- Query B: needs department (from UserProfile)
query { aggregate: Session("s_01HXYZ"), projection: { factors, profile.department } }
-- plan: fetch Session → evaluate UserProfile binding → fetch UserProfile.
--       DeviceRecord binding is not evaluated.

-- Query C: needs both
query { aggregate: Session("s_01HXYZ"), projection: { factors, profile.department, device.platform } }
-- plan: fetch Session → evaluate both bindings → fetch UserProfile and DeviceRecord in parallel.
```

The binding expression is not evaluated until the plan requires it. No
unnecessary provider is contacted. No data crosses a network boundary that the
caller did not ask for.

This applies transitively. If `UserProfile` itself has a binding to
`Entitlement`, that binding is only followed if the projection includes a
field that requires it — either a stored field on `Entitlement` or a virtual
property whose expression traverses to it. A query asking only for
`profile.department` reaches `UserProfile` and stops there; the entitlement
provider is never contacted.

```
-- projection: { factors, profile.department }
-- traversal:  Session → UserProfile          (stops here)
-- not reached: Entitlement

-- projection: { factors, isPrivilegedUser }   (isPrivilegedUser traverses to Entitlement)
-- traversal:  Session → UserProfile → Entitlement
```

The declared binding chain defines the maximum possible traversal. The
requested projection defines the actual traversal for any given query. Most
queries touch only a fraction of the reachable graph.

## Comparison to SQL federation

SQL federation systems — Databricks Unity Catalog, Trino, PostgreSQL foreign
data wrappers — take a different starting point. The query is SQL. The
planner's job is to decompose an arbitrary relational expression into
sub-queries that can be pushed down to the appropriate catalog or data source,
execute them, and join the results.

```sql
-- Databricks cross-catalog query
SELECT s.factors, p.department
FROM   catalog_a.identity.sessions s
JOIN   catalog_b.hr.user_profiles p ON s.user_id = p.id
WHERE  s.session_id = 's_01HXYZ'
```

The join condition is expressed in the query. The planner determines where to
push it. The relationship between `sessions` and `user_profiles` is established
at query time, by the author of the SQL, using a column that happens to appear
in both tables. No prior declaration that these two tables are related is
required; any column with matching values is a valid join key.

This flexibility is the point. SQL federation is designed for analytical
workloads where the analyst needs to combine data from sources that were not
designed to be combined. The schema is read from the catalogs; the join logic
lives in the query.

Trellis's binding model is the opposite orientation. The relationship is
declared in the aggregate type as an expression, and evaluated at query time
against the aggregate's stored fields. The query cannot express a traversal
that the schema has not declared. The query engine is not a general-purpose
relational planner — it executes the traversal the data model defines.

The trade-off is deliberate. SQL federation's flexibility comes with the full
complexity of distributed query optimization: predicate pushdown across
heterogeneous engines, cardinality estimation without cross-catalog statistics,
the N+1 problem for nested queries, and reasoning about consistency when
catalogs have independent write paths. The optimizer must infer an efficient
plan from an arbitrary expression against schemas that were not designed
together.

Trellis's constraints make the query plan simpler and more predictable. The
engine knows the shape of the traversal before execution begins. The plan is a
DAG of typed fetch-and-assemble steps, deterministic for a given aggregate type
definition and projection. There is nothing to optimize in the relational sense
— only steps to sequence.

The cost is that cross-datasource relationships must be made explicit in the
schema. For an identity system this is acceptable — beneficial, even. An
identity session should not join to an arbitrary table because a column happens
to match. The relationships that matter are the ones that have been deliberately
modeled and declared.

## Comparison to GraphQL federation

GraphQL federation — Apollo Federation, the GraphQL federation spec — is
structurally closer to Trellis's approach. Both use a gateway that stitches
results from independently owned services. Both express relationships through
typed references in the schema. Both support projection: the caller requests
exactly the fields it needs, and the gateway resolves only what is required.

In Apollo Federation, a subgraph owns a type. A reference from one type to
another crosses subgraph boundaries. The gateway resolves cross-subgraph
references by querying the owning subgraph for the entity identified by the
reference field.

```graphql
# session subgraph
type Session @key(fields: "id") {
  id:      ID!
  factors: [String!]!
  profile: UserProfile  # resolved by profile subgraph
}

# profile subgraph
type UserProfile @key(fields: "id") {
  id:         ID!
  department: String!
}
```

The `@key` directive marks the entity reference. The gateway uses it to route
the fetch for `UserProfile` to the profile subgraph when a query on `Session`
requests `profile`. The relationship is declared in the schema; the gateway
traverses it.

The Trellis binding declaration looks similar on the surface:

```
session aggregate {
  factors: [...string]
  userId:  string

  bind UserProfile via UserProfile(userId)
}
```

The differences lie in what the schema expresses and what the result means.

**The binding is an expression, not a field annotation.** In GraphQL federation,
`@key` names a field that the subgraph stores and returns as-is — the gateway
uses the raw field value as the entity identifier to route the cross-subgraph
fetch. In Trellis, the binding is an expression that can transform, derive, or
compute the bound aggregate's identifier from any combination of stored fields.
The session aggregate stores `userId`; the binding expression `UserProfile(userId)`
maps it to the appropriate `UserProfile` identifier. That mapping lives in the
schema, not in the query and not in the service.

**The result participates in the lattice.** A GraphQL resolver returns whatever
the implementation returns. There is no contract on the shape of the result
beyond the schema types; a downstream type system does not apply. In Trellis,
the state assembled from cross-datasource traversal is a collection of lattice
values. [Virtual properties](@/blog/trellis-virtual-properties.md) computed
from that state are lattice values. The assembled result can be unified against
a policy schema and the gap is computable. The query result is not just data —
it is material for constraint evaluation.

**The write path is co-designed.** GraphQL's mutation model is secondary to its
query model. The spec does not define how mutations compose, what their effect
semantics are, or how write consistency is handled across subgraphs. In
Trellis, the command and query sides are designed together: a command is typed,
routes to the owning service, and produces a lattice effect that is merged into
the aggregate. The stored fields that binding expressions read are produced by
those same effects. Read and write share the same underlying model.

**Traversal is bounded by declaration, not by key alignment.** Apollo
Federation allows a gateway to join types from subgraphs that have no awareness
of each other, as long as the entity keys align at configuration time. Trellis
requires the binding to be declared on the aggregate type. This removes runtime
discovery of traversal paths. The query engine's plan is fully determined by
the type definitions in the schema registry.

## Integration with the aggregate data model

Bindings are not a query-layer feature bolted onto aggregates. They are part of
the aggregate model itself, and they integrate with the model's other
mechanisms.

**Planning.** Binding expressions can only be evaluated when the aggregate holds
the fields they reference. A session without a `userId` cannot bind to
`UserProfile`, and any goal that requires bound-aggregate state will not be
satisfiable. The [planner](@/blog/trellis-planning.md) does not treat binding
traversal as a separate step — it sees the missing field as a gap in the
aggregate and selects whatever task produces it as the next thing to execute.
Once the required field is present, the binding expression resolves at the next
query automatically.

**Virtual properties.** Virtual properties can follow bindings in their
traversal declarations. A property defined on the session aggregate can derive
its value from fields on the entitlement aggregate, two hops away:

```
virtual isPrivilegedUser: bool {
  true if bind(UserProfile).bind(Entitlement) & { roles: [..., "admin"] }
}
```

The query engine resolves the binding chain when the property is evaluated.
The virtual property definition is the schema owner's expression of which
traversal is meaningful. The engine follows only what the requested projection
requires — a query that does not need `isPrivilegedUser` does not trigger the
traversal to the entitlement store.

**Least visibility.** The bounded-visibility principle that runs through
Trellis's service architecture applies to the read path as well. A provider
receives a fetch for a specific aggregate identifier and returns its stored
record. It does not know what query the engine is building or what other
providers are being called in parallel. The profile provider does not learn
that it is being queried as part of a session resolution. The entitlement
provider does not learn what virtual property triggered the fetch. Each
provider participates in the query plan without observing the plan.

**Consistency.** Bindings do not provide cross-datasource transactions. Each
provider is independent. Reads from multiple stores within a single
query plan may observe different points in time. The query engine does not
attempt to resolve this — it returns what the replicas hold at the time of
the fetch.

For most identity queries this is acceptable. A planner checking session state
before deriving a task plan needs a recent enough view of the entitlement store
to make a correct routing decision, not a globally consistent one. Callers for
whom recency is critical — the executor verifying goal satisfaction — maintain a
local view of the effects committed in the current execution, which is unioned
with the queried state before it reaches the planner. The query engine is the
coordination layer, not the consistency layer.

## What bindings are not

A binding is not a way to express arbitrary cross-datasource relationships. It
expresses relationships that belong in the aggregate model — ones the owning
service has agreed to carry as durable state. If a session needs to join to an
audit log table to count recent failed attempts, that is not a binding. It is a
query to a service that owns the relevant aggregate.

A binding is not a query-expressed join condition. The binding expression is
declared in the schema, not supplied by the caller. The caller's query can only
traverse bindings the schema has named; it cannot introduce new join expressions
against coincidentally matching column values.

A binding is not a substitute for shared storage when shared storage is what
the design actually calls for. If two services genuinely need to operate on the
same data with mutual read-write access, the right answer is to reconsider the
ownership boundary, not to add bindings between two aggregates that are not
really independent. Bindings exist to traverse genuine ownership boundaries —
between services that own distinct slices of the identity model and need to
compose their state at read time.
