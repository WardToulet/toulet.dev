+++
title = "Trellis - Query plans and distributed queries"
date = 2026-06-24
draft = true
description = "How the query engine builds and executes a dependency graph to resolve an aggregate across service boundaries, following bindings and evaluating virtual properties."
tags = ["trellis", "identity", "query", "distributed"]

[extra]
series = "trellis"
+++

The [planner](@/blog/trellis-planning.md) needs the current state of an aggregate. The [executor](@/blog/trellis-execution.md) needs to
check whether a goal is satisfied. A policy enforcement point needs a projected
view of a session to make an access decision. All of these are reads, and in a
distributed system a read against an aggregate with bindings and virtual
properties is not a simple key-value lookup.

A query against a Trellis aggregate is a small distributed computation. The
query engine receives the request, builds a plan for resolving it — which
services to call, in what order, what to compute locally — and assembles the
result. This post describes how that plan is built and executed, and who
participates.

## What a query resolves

A query specifies two things: a target aggregate and a projection schema — the
shape of the result the caller wants.

```
query SessionView {
  aggregate:  Session("s_01HXYZ")
  projection: {
    factors:          [...string]
    levelOfAuthority: "low" | "medium" | "high"
    isPrivilegedUser: bool
  }
}
```

The query engine's job is to produce a value that satisfies the projection
schema. To do so it may need to:

- Fetch the raw aggregate from the owning service.
- Follow one or more aggregate bindings to read bound aggregates from their
  owning services.
- Evaluate [virtual property](@/blog/trellis-virtual-properties.md) definitions against the collected state.
- Project the assembled record down to the fields the caller requested.

These steps form a directed acyclic graph — the query plan.

## The query plan

The query engine builds the plan before executing anything. Building the plan
requires three inputs:

- The **aggregate type definition**: what fields exist, what bindings are
  declared, what virtual properties the schema owner has attached.
- The **projection schema**: what fields the caller actually needs. This
  determines which branches of the plan are required and which can be pruned.
- The **binding registry**: a map from binding names to the aggregate types and
  services they refer to.

Given these, the engine constructs a DAG of steps:

```
plan for SessionView("s_01HXYZ"):

  step 1:  fetch Session("s_01HXYZ")
           service: session-service replica
           produces: { factors, stepUpAt, profileBinding }

  step 2a: compute levelOfAuthority        [depends on: step 1 → factors]
           evaluator: schema registry
           produces: "low" | "medium" | "high"

  step 2b: fetch UserProfile(profileBinding)   [depends on: step 1 → profileBinding]
           service: profile-service replica
           produces: { entitlementBinding, ... }

  step 3:  fetch Entitlement(entitlementBinding)   [depends on: step 2b → entitlementBinding]
           service: entitlement-service replica
           produces: { roles, ... }

  step 4:  compute isPrivilegedUser    [depends on: step 3 → roles]
           evaluator: schema registry
           produces: bool

  step 5:  project
           inputs: step 1, step 2a, step 4
           produces: { factors, levelOfAuthority, isPrivilegedUser }
```

Steps 2a and 2b are independent of each other and execute in parallel. Step 3
cannot begin until step 2b delivers the `entitlementBinding` identifier. Step
4 cannot begin until step 3 delivers the roles. Step 2a races ahead as soon
as step 1 completes — it needs nothing beyond the session's own fields.

## Projection pruning

The caller's projection schema drives what the engine actually resolves.
Steps whose output is not needed for the requested projection are pruned before
execution begins.

If the caller only needs `{ factors }`, neither the profile binding nor the
entitlement binding is followed. The plan reduces to a single fetch and a
direct return. No binding-service calls are issued; no virtual properties
that depend on bound aggregates are computed.

```
query FactorsOnly {
  aggregate:  Session("s_01HXYZ")
  projection: { factors: [...string] }
}

plan (pruned):
  step 1: fetch Session("s_01HXYZ")
  step 2: project → { factors }
```

Pruning is the mechanism that makes projection efficient in a system where
aggregates can carry deep binding chains. The engine does not eagerly follow
every binding declared on an aggregate type — only those required to satisfy
the requested projection.

## The actors

Several distinct actors participate in resolving a query plan.

### Query initiator

The component that issues the query: the planner checking aggregate state
before re-deriving a plan; the executor verifying goal satisfaction; a policy
enforcement point at an API gateway; a resource server checking session claims
at request time. The initiator specifies the target aggregate and the
projection it needs. It does not see the query plan or the intermediate
results — only the final projected value.

### Query engine

The orchestrator. It receives the query, fetches the aggregate type definition
and virtual property definitions from the schema registry, prunes the plan
to the required projection, and coordinates the execution of the remaining
steps. The query engine does not own any aggregate data; it reads from service
replicas and computes virtual properties using definitions provided by the
schema registry.

The query engine is the only actor that assembles the full projected result.
No individual service or binding step sees the assembled view — only the engine
holds all the pieces at once, and only long enough to project and return.

### Service replicas

Each mutating service exposes a read replica for its aggregate type. The
replica serves fetch requests — given an aggregate identifier, return the
current stored state. The replica does not evaluate virtual properties, follow
bindings, or apply projections. It returns the raw stored record.

A replica may lag behind the write path. The engine receives whatever the
replica currently holds. For callers where recency matters — the executor
checking goal satisfaction — the [executor's local view](@/blog/trellis-execution.md) (built from committed
effects in the current execution) compensates for replica lag by being unioned
with the queried state before it reaches the planner. The query engine itself
does not attempt to resolve consistency; that is the caller's concern.

### Schema registry

The schema registry holds aggregate type definitions and virtual property
definitions provided by schema owners. The query engine consults it when
building the plan (to know which bindings exist and which virtual properties
are defined) and during execution (to evaluate virtual property computations
against resolved state).

The schema registry is read-only from the query engine's perspective. Schema
owners update it through their own management plane; those updates affect the
plans produced for future queries automatically. A change to the
`levelOfAuthority` definition takes effect the next time a query that requests
that property is executed — no cached plans are invalidated because plans are
built fresh per query.

### Virtual property evaluator

Virtual property computations are pure functions: they take resolved aggregate
state and return a value. The evaluator is the component (within or alongside
the query engine) that executes these functions. It has no write access and
makes no network calls — it receives the state assembled so far and computes
the derived value.

Because virtual properties can traverse bindings, the evaluator may receive
state from multiple aggregates: the session's own stored fields, the profile's
fields, the entitlement's fields. Each fragment is scoped to what the virtual
property definition declared it would access. The evaluator sees no more than
the property's definition requires.

## Cross-organisation queries

Bindings can cross organisational boundaries. A session aggregate at an
identity provider may carry a binding to a user profile aggregate at an HR
system operated by a different organisation. The query engine resolves these
bindings by routing the fetch request to the service declared in the binding
registry for that aggregate type, regardless of where it runs.

```
session:  { profileBinding: "ext:hr-system.example.com/up_alice" }

plan step: fetch UserProfile("ext:hr-system.example.com/up_alice")
           routes to: hr-system.example.com's profile-service replica
```

The binding identifier encodes the routing. The query engine sends the fetch
to the appropriate service endpoint. The remote service returns its replica's
current state, which the engine uses as it would any local replica result.

Cross-organisation fetches carry their own trust considerations: the remote
service must be authorised to serve reads to this query engine, and the engine
must have a reason to trust the result. These authorisation decisions are out
of scope for the query plan itself — they are handled at the transport layer
between the query engine and the remote replica.

The depth of cross-organisation binding chains is bounded by the binding
declarations on each aggregate type. An aggregate can only be bound to types
the aggregate type definition explicitly names. There is no dynamic discovery
of remote services; the binding registry is the sole source of routing.

## Visibility within the plan

The query plan is designed so that each participant sees only what its role
requires.

A service replica receives a fetch request for a specific aggregate identifier.
It returns the stored record for that identifier. It does not know what query
the engine is building, what other services are being queried in parallel, or
what the assembled result will look like.

The virtual property evaluator receives the state fragments it needs for the
computation. It does not receive the full assembled view of all aggregates, nor
does it see the caller's projection schema or the initiator's identity.

The query initiator receives the projected result. It does not see the query
plan, the intermediate fetched states, the binding chain traversed, or the
raw aggregate data that was pruned from the projection.

The query engine is the only component that holds the full picture
transiently, and it discards the intermediate state once the projection is
returned. Nothing is logged at the engine that was not requested by the
initiator.

This is the same least-visibility principle from the service architecture
applied to the read path. The query plan is not just an optimisation structure
— it is also an information boundary. Each actor in the plan is positioned to
do its part and nothing more.

## Query plans and the planner

The planner is one of the heavier consumers of the query engine. Before each
planning cycle it issues a query for the current aggregate state, including
whatever virtual properties its registered tasks reference in their
preconditions and the goal schema references in its constraints.

The planner's query is shaped by the goal:

```
goal: { levelOfAuthority: "high", isPrivilegedUser: true }

planner's query projection:
  {
    -- all fields referenced in registered task preconditions:
    factors:          [...string]
    magicLinkSent:    bool
    -- all fields referenced in the goal:
    levelOfAuthority: "low" | "medium" | "high"
    isPrivilegedUser: bool
  }
```

The planner does not request the full aggregate — only the fields it needs to
determine which tasks are available and how far the current state is from the
goal. Fields that no task or goal references are never fetched.

This makes the planner's view of the aggregate bounded in exactly the same way
as every other consumer. It is not a privileged reader; it is a consumer with
a specific projection, shaped by the plan it is trying to derive.

## Relationship to GraphQL

Readers familiar with GraphQL will notice structural similarities. They are
not accidental.

**Field-level projection** is the central idea in both systems. A GraphQL
query names the fields it wants; the server returns exactly those fields, not
a full document. Trellis's projection schema does the same thing — the query
plan is shaped by what was requested, and nothing more traverses the wire.

**The resolver pattern** maps directly onto the query plan's steps. In
GraphQL, each field has a resolver: a function that fetches or computes the
field's value, given its parent. Resolvers for independent fields run in
parallel; a resolver that depends on a parent's result waits for it. The
Trellis query plan is the same structure — fetch steps play the role of
resolvers for stored fields, virtual property evaluations play the role of
computed resolvers, and the DAG captures exactly the same dependency
ordering.

**Federation** is where the parallel is strongest.
[Apollo Federation](https://www.apollographql.com/docs/federation/) and the
[GraphQL federation spec](https://www.graphql-federation.com/) allow a single
schema to be composed from subgraphs owned by different teams and services.
Each subgraph owns a slice of the schema; the gateway resolves cross-subgraph
references by routing fetches to the appropriate service. Trellis's
cross-organisation binding traversal is the same pattern: each mutating
service owns its aggregate type, the binding registry knows how to route, and
the query engine stitches the result. Where GraphQL federation joins by entity
key, Trellis joins by aggregate binding.

```
-- GraphQL federation: entity reference
type Session @key(fields: "id") {
  id: ID!
  factors: [String]
  profile: UserProfile   -- resolved by profile subgraph
}

-- Trellis: aggregate binding
session aggregate {
  factors:        [...string]
  profileBinding: UserProfile  -- followed by query engine
}
```

The key difference is **what the schema expresses**. A GraphQL schema
describes shape and traversal. A Trellis aggregate type describes shape,
traversal, *and* constraint semantics — values on the lattice, unification,
gap computation. A GraphQL resolver returns whatever the implementation
returns. A Trellis virtual property returns a lattice value that participates
in policy evaluation and planning. The query machinery is similar; the type
system underneath it is not.

**The N+1 problem** is a familiar concern in GraphQL: a naive resolver that
fetches a child record per parent item produces N+1 database queries for a
list of N items. Trellis does not have lists of aggregates in the same sense
— queries are always scoped to a single root aggregate — but the same
principle applies to deep binding chains. The query plan resolves it the same
way a DataLoader does: by building the full dependency graph before execution
and issuing each fetch exactly once, at the earliest point its dependencies
are satisfied.

Where Trellis deliberately diverges from GraphQL is on the **write path**.
GraphQL mutations are a secondary concern — the spec does not define mutation
semantics, ordering, or effect composition. Trellis's command side is as
structured as its query side: commands are typed, routed to owning services,
and produce typed effects that are merged into aggregates via lattice
unification. The CQRS split means the read path (query plan) and the write
path (command routing) are designed together, rather than the read path being
primary and writes an afterthought.
