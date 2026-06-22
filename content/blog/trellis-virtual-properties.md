+++
title = "Trellis - Virtual properties"
date = 2026-06-24
draft = true
description = "Values computed from aggregate state on read, defined by the schema owner. How derived semantics stay decoupled from stored data and automatically reflect policy changes."
tags = ["trellis", "identity", "types", "schema"]

[extra]
series = "trellis"
+++

The aggregate stores facts. A session aggregate stores which factors were
asserted and when. An entitlement aggregate stores which roles a user holds.
A credential aggregate stores which passkeys are enrolled. These are raw,
committed values — the output of task effects and lifecycle commands.

But policies rarely want to reason about raw facts. A resource that should
only be accessible at high assurance does not want to enumerate every
combination of factors that qualifies. A governance check that should only
fire for privileged users does not want to re-implement the definition of
"privileged" every time it is used.

Virtual properties are the bridge. They are values computed from aggregate
state rather than stored in it — derived on read, defined by the schema owner,
available to any policy or task that needs them.

## Stored versus computed

A stored property is written to the aggregate by a command. Its value is
controlled by the mutating service that owns the aggregate. To change it,
you issue a new command.

A virtual property is computed from other properties. Its value follows from
the current state of the aggregate; no command can set it directly. To change
it, you change the underlying state it derives from, or you change the
computation rule.

```
-- stored: written by VerifyPasskey task
{ factors: ["passkey"] }

-- virtual: derived from factors by the schema owner
{ levelOfAuthority: "medium" }
```

Both are [lattice values](@/blog/trellis-type-system.md). Both can appear in policies, preconditions, and
effects. The distinction is in their origin: one is asserted by a service, the
other is derived by a schema.

## Schema owner versus service owner

This distinction matters because **the party that owns the data is not always
the party best placed to interpret it**.

A session service owns session aggregates. It stores factors, timestamps, and
device identifiers. It knows nothing about what combination of factors
constitutes "high assurance" for a given organisation — nor should it. That
question belongs to whoever defines the trust framework: a security team, a
compliance function, an identity platform provider. They are the schema owner.

Virtual properties are where the schema owner speaks. They attach computed
property definitions to the aggregate type. Those definitions are evaluated
when the aggregate is read; they appear alongside stored properties as if they
were native fields. The session service does not need to know they exist. The
service that reads session state — the planner, a policy enforcement point, a
downstream application — sees a richer record than the session service ever
stored.

```
-- what the session service stores:
{ id: "s_01HXYZ", factors: ["passkey"], stepUpAt: "2026-06-24T09:12:00Z" }

-- what the schema owner's virtual properties add:
{ id: "s_01HXYZ", factors: ["passkey"], stepUpAt: "...",
  levelOfAuthority: "medium",
  recentStepUp:     true,
  assuranceProfile: "passkey-only" }
```

The schema owner defines the computation; the service owns the inputs.

## Defining virtual properties

A virtual property definition names the property, declares its type, and
specifies how to derive it from aggregate state. It is a pure function of the
aggregate: no side effects, no service calls.

```
virtual levelOfAuthority: "low" | "medium" | "high" {
  "high"   if { factors: [..., "hardware-token"] }
  "medium" if { factors: [..., "passkey"] }
  "low"    if { factors: [string, ...] }
}
```

Each arm unifies the condition schema with the current aggregate. The first arm
whose condition does not produce `⊥` when unified with the aggregate determines
the value. The type annotation — `"low" | "medium" | "high"` — is itself a
lattice value; it constrains the range of the computation and is checked at
definition time.

Policies can now reference `levelOfAuthority` directly:

```
-- high-value transfer: requires high assurance
{ levelOfAuthority: "high" }

-- read-only dashboard: medium or above
{ levelOfAuthority: "medium" | "high" }
```

The resource owner writes policy against semantics. They do not need to know
that "high assurance" currently means "hardware token" or that this definition
might change. That is the schema owner's concern.

## The k8s split: an analogy

Kubernetes went through a similar architectural evolution with its ingress
model.

The original `Ingress` resource was a single object. Cluster operators and
application developers both needed to configure it, but the resource had one
owner — whoever held write access. In practice, this created friction:
platform concerns (TLS termination, load balancer class, infrastructure
annotations) were entangled with application concerns (routing rules,
path prefixes, service backends).

The [Gateway API](https://gateway-api.sigs.k8s.io/) resolved this by
splitting ownership along persona lines:

- `GatewayClass` — owned by the infrastructure provider. Defines what
  implementation handles traffic.
- `Gateway` — owned by the cluster administrator. Defines listeners, ports,
  and TLS configuration.
- `HTTPRoute` — owned by the application developer. Defines routing rules to
  their services.

Each persona owns their layer. Changes in one layer do not require changes in
the others. An application developer routes traffic without understanding the
infrastructure; an infrastructure provider changes the load balancer without
touching application routing.

Trellis's schema/service split is the same pattern applied to identity data.

The **service owner** controls what is stored and how it is mutated. They own
the write path: the aggregate type, the commands that affect it, the validation
rules. The session service defines what a session is and what effects are
valid.

The **schema owner** controls what stored values mean. They own the read
projection: the virtual property definitions, the derived semantics, the
computed assurance levels. The trust framework defines what `levelOfAuthority:
"high"` means in terms of stored factors.

A **resource owner** writes policy against the schema owner's vocabulary.
They require `{ levelOfAuthority: "high" }` or `{ isPrivilegedUser: true }`
without caring which service stores the underlying data or how it is computed.

Three personas; three layers; each owning only what it should.

## Cross-aggregate traversal

Virtual properties are not confined to a single aggregate. A virtual property
can follow [aggregate bindings](@/blog/trellis-planning.md) to derive its value from state held in a bound
aggregate. How the query engine traverses these bindings when resolving a read
is covered in the [query plans post](@/blog/trellis-query-plans.md).

Consider a session aggregate that carries a binding to a `UserProfile`
aggregate, which in turn carries a binding to an `Entitlement` aggregate.
A virtual property `isPrivilegedUser` on the session can be defined to
traverse that chain:

```
virtual isPrivilegedUser: bool {
  true if bind(UserProfile).bind(Entitlement) & { roles: [..., "admin"] }
}
```

The `bind(UserProfile)` expression follows the binding declared on the session
aggregate and reads the bound profile aggregate. `bind(Entitlement)` follows
the next binding. The condition is then evaluated against the entitlement
aggregate's state.

```
session:      { id: "s_01HXYZ", factors: ["passkey"], profileBinding: "up_alice" }
profile:      { id: "up_alice",  entitlementBinding: "ent_alice" }
entitlement:  { id: "ent_alice", roles: ["billing-admin", "audit-reader"] }

-- virtual property evaluation:
bind(UserProfile) => profile "up_alice"
bind(Entitlement) => entitlement "ent_alice"
{ roles: [..., "admin"] } & { roles: ["billing-admin", "audit-reader"] } => ⊥

isPrivilegedUser: false  -- "admin" role not present
```

Traversal is declared in the schema, not implemented in any service. The query
engine resolves the bindings when the property is read, fetching each bound
aggregate in turn. No service in the chain needs to know about the derived
property or the traversal.

The depth of traversal is bounded by the binding chain. A virtual property
cannot follow a binding that does not exist on the aggregate. Circular
traversal is not permitted — bindings are acyclic by definition, since an
aggregate cannot bind to itself or to an aggregate that binds back to it.

## Interaction with the lattice

Virtual properties are lattice values. They can appear in preconditions,
effects declared by tasks, and policy schemas, exactly like stored properties.
Their computed values participate in unification and gap computation.

```
-- policy:
{ levelOfAuthority: "high", isPrivilegedUser: true }

-- session (after computing virtual properties):
{ factors: ["hardware-token"], levelOfAuthority: "high", isPrivilegedUser: true }

-- gap:
{}   -- satisfied
```

Virtual properties can also appear in task effects, expressing that a task
raises the authority level rather than naming the specific factor that achieves
it:

```
task ElevateToHighAssurance {
  precondition: { levelOfAuthority: "medium" }
  effect:       { levelOfAuthority: "high" }
}
```

Here the precondition and effect reference the virtual property. The planner
uses the computed value to determine whether the precondition is met. The
effect, when applied, does not directly set `levelOfAuthority` — it constrains
what stored state must result. The executor and the mutating service resolve
the constraint into the actual factor that achieves it, guided by the task
registry and the current schema definition.

This keeps the task definition stable even as the schema owner changes what
"high assurance" means. If hardware tokens are deprecated and replaced by a
new biometric protocol, the schema owner updates the `levelOfAuthority`
definition. Tasks that reference `levelOfAuthority: "high"` continue to work
without modification.

## Schema evolution without data migration

One of the clearest benefits of virtual properties is decoupling semantic
evolution from data migration.

Suppose the trust framework initially defines high assurance as:

```
virtual levelOfAuthority: "low" | "medium" | "high" {
  "high"   if { factors: [..., "hardware-token"] }
  "medium" if { factors: [..., "passkey"] }
  "low"    if { factors: [string, ...] }
}
```

A year later, the organisation adds a new strong factor: a phishing-resistant
OTP delivered to a registered device. The schema owner updates the definition:

```
virtual levelOfAuthority: "low" | "medium" | "high" {
  "high"   if { factors: [..., "hardware-token"] }
  "high"   if { factors: [..., "device-otp"] }      -- new
  "medium" if { factors: [..., "passkey"] }
  "low"    if { factors: [string, ...] }
}
```

No session data changes. No commands are issued. No migrations run. Existing
sessions that have asserted `"device-otp"` immediately read as
`levelOfAuthority: "high"`. Policies that require high assurance automatically
accept the new factor. The session service is unaware that anything changed.

The schema owner changed what the data means. Every consumer of that derived
property updated simultaneously.

## What virtual properties are not

Virtual properties are not a way to smuggle service logic into the schema.
The computation is a pure function of aggregate state — it reads fields,
follows bindings, evaluates lattice conditions. It cannot call external
services, make network requests, or produce side effects. If deriving a
property requires a service call, that call should be expressed as a task
that stores its result as a concrete field on the aggregate.

Virtual properties are also not a substitute for access control on the
underlying data. A schema owner can define a derived property; they cannot
prevent the service owner from changing the underlying stored values. The
trust boundary between the schema owner and the service owner is a contract,
not a technical enforcement. The architecture assumes good faith between the
parties — the same assumption that k8s Gateway API makes between the platform
operator and the application developer.
