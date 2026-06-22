+++
title = "Trellis introduction"
date = 2026-06-20
draft = true
description = "An overview of Trellis: a lattice-based identity orchestration layer that unifies authentication, consent, and governance into a single composable model."
tags = ["trellis", "identity", "authentication"]

[extra]
series = "trellis"
+++

Identity systems have a long history of accreting complexity. Early solutions
were simple: a username, a password, a session cookie. As organizations grew and
threats evolved, so did the stack. Directories, SSO providers, MFA solutions,
federation protocols, policy engines. Each added to fill a gap, each bringing
its own data model and integration surface. The result is the identity landscape
most organizations live in today: a collection of point solutions loosely wired
together, held in place by institutional knowledge and careful configuration.

The state of the art response has been orchestration. Modern Access Managers
provide a workflow layer that sequences steps across disparate systems. This is
genuine progress. But orchestration of this kind is still fundamentally
imperative! An administrator defines the flow ahead of time, for the cases they
anticipated. When reality diverges, the flow breaks or falls back to a default.
Because no administrator can anticipate every case, flows get collapsed into
coarse groups which usually result in added friction for end users.

Trellis takes a different approach. Instead of authoring flows, administrators
declare requirements. Instead of executing scripts, the system derives the steps
to satisfy them at runtime. 

Four primitives make this work: 
- The [type system](@/blog/trellis-type-system.md) that unifies auth state and policy
- A simplified session model that eliminates the authentication gate
- A [task model](@/blog/trellis-planning.md) that derives flows at runtime
- A service architecture that federates across organisational boundaries.

In this post I will introduce the reasoning for each of those systems.

## A type system for identity

The core of trellis is build on the observation that state and authentication requirements can be collapsed to a single abstration.

In this type system values, types and constraints can all be represented by the
same typestem and are order on a
[lattice](https://en.wikipedia.org/wiki/Lattice_(order)). In essence this is a
partial order where more constrained values sit lower. 

Trellis takes direct inspiration from [CUE](https://cuelang.org/), just like CUE there is no
distinction between types and values. The same two operations **unification
`&`** and **disjunction `|`** apply to everything. Policy evaluation, session
inspection and requirement composition all use the same set of primitives.

A session that has completed a passkey assertion is a concrete value. 
A resource policy requiring "passkey or (password and TOTP)" is a schema. 
Satisfying the policy is checking whether the value falls within the schema, the same
operation applied uniformly.


![A lattice diagram showing ⊤ at the top (new session), a broad type schema in
the middle, a policy requirement using disjunction, concrete session states
below that, and ⊥ at the bottom](/images/auth-lattice.svg)

A key consequence is that when a session does not yet satisfy a requirement, **the
gap is computable**. 

A session holding only a password against `["password",
"totp"]` tells the system exactly what is missing. 

Orchestration becomes solving
a constraint problem rather than executing a predetermined script. 

In  [a future post](@/blog/trellis-type-system.md) we will dive into the mechanics in full:
_unification_, _disjunction_, _subtyping_, _gap computation_, and what the model
deliberately excludes.

## Ungated session 

The type system changes how sessions work. Traditional identity systems treat
authentication as a gate. Before it you are unauthenticated, after it you are
authenticated. The line is sharp and everything is designed around it. As a a consequence its expresive typestem trellis can do await with this entirely.

Every interaction begins a session at the top of the lattice (maximally
unconstrained), but a real session with an identity and a history. As the user
provides evidence, the session accumulates state and moves toward more
constrained positions. There is no threshold event; there is only a session
making progress.

``` 
{ } -- new, at ⊤ 
{ factors: ["password"] } -- after password 
{ factors: ["password", "totp"], stepUpAt: … } -- after TOTP 
```

Advancing 

What advances a session from one position to the next is the task, and what
drives those tasks is the [execution model](@/blog/trellis-execution.md).

![Session states progressing from an empty new session, to password factor, to
password-plus-totp, with gap indicators below each intermediate state and a
satisfaction marker at the end](/images/session-progression.svg)

## Tasks and planning

With a computable gap, the system knows what needs to happen next. The mechanism
that does the computation is the planner; the unit it works with is the task.

A task declares what it needs (preconditions on the aggregate), what it consumes
(inputs), and what it produces (an effect: a lattice value that merges into the
aggregate on success). The [planner](@/blog/trellis-planning.md) holds a
registry of tasks and uses [backward
chaining](https://en.wikipedia.org/wiki/Backward_chaining) to produce a subtree
of viable executions given the current aggregate state and the target schema.
The [executor](@/blog/trellis-execution.md) walks that subtree: it selects the
next task, drives the user interaction, calls the service, and commits the
effect. If a service is unavailable or a task fails midway, the [retry
model](@/blog/trellis-task-retry.md) handles recovery without losing the
progress already committed to the aggregate.

``` task VerifyTOTP { precondition: { factors: ["password"] } input: { code:
string } effect: { factors: [..., "totp"] } } 
```

![Backward chaining diagram: the planner selects VerifyTOTP (preconditions met,
effect closes the gap) and rejects ChallengePasskey (preconditions not met),
given the current session state holding only a password
factor](/images/backward-chaining.svg)

<!--
Tasks compose naturally: the effect of one satisfies the precondition of the
next. When a goal spans multiple services — a session aggregate drawing on a
user profile or entitlement aggregate owned by a different system — the planner
crosses that boundary via bindings, firing a fresh planning cycle scoped to each
bound aggregate in turn.-->

## Services

The type system and task model describe the *what*. The services describe the
*who*. Trellis is not a monolith, it is a set of composable roles that
different systems can play.

![Service architecture diagram showing two paths to the command engine: the
interactive path through the executor, planner, and protocol services; and the
lifecycle path from HR events through the lifecycle
service](/images/services.svg)

**Mutating services** own aggregates and are the only systems that write to
them. 

**The distributed query and command engine** connects everything else:
queries read aggregate state from replicas; commands are routed to the owning
service. How that read path works across service boundaries is covered in the [query plans
post](@/blog/trellis-query-plans.md). 

**The lifecycle service** handles joiners,
movers, and leavers outside the interactive task model, issuing commands
directly in response to events rather than user interactions. 

**Protocol services** sit at the boundary with existing standards, a WebAuthn relying
party or OIDC provider becomes a factor service that returns typed aggregate
effects, without the rest of the system needing to know which protocol was used.

## Consent, policy, and governance

The same lattice model that handles authentication extends naturally to
everything else identity systems need to reason about.

Consent is just more aggregate state: `{ consented: ["email"] }`. A consent
requirement is a schema: `{ consented: [..., "email"] }`. The unification check
is identical. A task that drives a consent screen merges consent state into the
aggregate, the planner selects it exactly as it would select an authentication
task, with no special-casing.

Identity governance works the same way. Entitlements are aggregate state; role
definitions are schemas; checking whether a user holds a role is unification.
Provisioning gaps, access review drift, and segregation of duties violations all
fall out of the same arithmetic, no separate workflow engine required. [Virtual
properties](@/blog/trellis-virtual-properties.md) let governance policies reason
about derived semantics like `isActiveEmployee` or `levelOfAuthority` without
requiring the underlying aggregates to denormalise their data.

## Trust and visibility

One property runs through all of this: each component sees only what it needs to
do its job, and the architecture enforces this structurally rather than by
policy layered on top.

A mutating service receives a command and applies an effect; it does not observe
the full session or the resource that triggered the request. A factor service
validates a credential and returns a typed effect; it does not know the
planner's goal. The planner reasons over aggregate state obtained from the query
engine; it does not call services directly. The executor issues commands; it
does not interpret the meaning of the effects it applies.

![Three service boxes, Factor Service, Planner, and Session Service, each
showing only the narrow slice of state its role requires, with annotations
marking what each does not know](/images/bounded-visibility.svg)

This is least visibility: the structural property that makes the system
composable across organisational boundaries without any one component becoming a
chokepoint for information it does not need.

## Fitting into existing systems

Trellis is not a replacement for existing identity infrastructure.
[OIDC](https://openid.net/connect/),
[SAML](https://www.oasis-open.org/standard/saml/),
[SCIM](https://simplecloud.info/), [FIDO2](https://fidoalliance.org/fido2/)
these protocols represent enormous investments in interoperability, and Trellis
does not abandon them. Each becomes a protocol service: speaking its standard
outward, producing typed aggregate effects inward. Standards handle the edges;
Trellis handles the coordination in the middle.

## What comes next

The rest of this series takes each piece apart in detail:

- **[The type system](@/blog/trellis-type-system.md)**: the lattice,
  unification, disjunction, subtyping, gap computation, and what the model rules
  out.
- **[Planning](@/blog/trellis-planning.md)**: how the planner builds a subtree
  of viable tasks, how it handles transient failures, and how cross-aggregate
  binding chains compose.
- **[Execution](@/blog/trellis-execution.md)**: the execution loop, task
  selection, affinity groups, the executor's local view of the aggregate, and
  nested execution for bound aggregates.
- **[Task retry semantics](@/blog/trellis-task-retry.md)**: transient vs.
  permanent failures, why the aggregate is the recovery point, disjunction as
  resilience, and session integrity across failures.
- **[Virtual properties](@/blog/trellis-virtual-properties.md)**: computed
  values derived from aggregate state, the schema owner / service owner split,
  cross-aggregate traversal, and schema evolution without migration.
- **[Query plans and distributed queries](@/blog/trellis-query-plans.md)**: how
  the query engine builds a dependency graph, projection pruning, visibility
  within the plan, and the relationship to GraphQL federation.
