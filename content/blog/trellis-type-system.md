+++
title = "Trellis - The type system"
date = 2026-06-24
draft = true
description = "A deep dive into the lattice that underpins Trellis: how unification, disjunction, and gap computation replace separate policy engines with a single set of operations."
tags = ["trellis", "identity", "types", "lattice"]

[extra]
series = "trellis"
+++

The [introductory post](@/blog/trellis-introduction.md) described Trellis as being built on a lattice-based type
system inspired by CUE. This post is the deep dive. It covers the structure of
the lattice, what values look like at each level, how unification and
disjunction work, how subtyping falls out of the order relation, and what
happens at the extremes.

No prior knowledge of order theory is required. Everything is introduced from
scratch.

## What is a lattice

A **partial order** is a set of elements with a relation ≤ that is:
- *Reflexive*: `a ≤ a` — every element is related to itself.
- *Antisymmetric*: if `a ≤ b` and `b ≤ a`, then `a = b`.
- *Transitive*: if `a ≤ b` and `b ≤ c`, then `a ≤ c`.

_Partial_ means not every pair of elements needs to be comparable. Two
elements can sit side by side with neither above the other.

A **lattice** is a partial order where every pair of elements has:

- A **greatest lower bound** (meet, written `a ∧ b`): the largest element that
  is ≤ both a and b.
- A **least upper bound** (join, written `a ∨ b`): the smallest element that
  is ≥ both a and b.

A **bounded lattice** adds two special elements:

- `⊤` (top): the greatest element. `a ≤ ⊤` for all a.
- `⊥` (bottom): the least element. `⊥ ≤ a` for all a.

In Trellis, **more constrained values sit lower on the lattice**. A session
that has proven a passkey assertion is more constrained (more specific, more
informative) than a session that holds no evidence. `⊤` is a brand-new session
— it constrains nothing, tells you nothing. `⊥` is the contradiction — no
session state can inhabit it.

**Unification** is the meet (`∧`): it produces the greatest value that is at least
as constrained as both inputs. 

**Disjunction** is the join (`∨`): it produces the
least value that is at most as constrained as both inputs. The lattice gives
these operations a precise meaning.

## Doing away with the type-value split

In most type systems, types and values are categorically distinct. A type
describes a set of values; a value inhabits a type. You cannot add two types
or compare a value with a type using the same operation.

Trellis, following CUE, abolishes this split. **Everything is a value**. A
concrete session state is a value. A policy schema is a value. The integer
`42` is a value. The type `int` is also a value — one that is satisfied by any
integer. The difference between a type and a value is one of specificity, not
kind.

```
-- the type "string" is a value: satisfied by any string
string

-- the type "int ≥ 0" is a value: satisfied by non-negative integers
>=0

-- the concrete value 42 is also a value: satisfied only by 42
42

-- 42 is more constrained than >=0, which is more constrained than int
42 ≤ >=0 ≤ int ≤ ⊤
```

This uniformity is what makes policy evaluation and session inspection the
same operation. A policy is not a predicate applied to a value — it is a
value in the same space. Checking whether a session satisfies a policy is
asking whether the session is at least as constrained as the policy. That is
the order relation, applied directly.

## Records

The primary structure in Trellis is the **record**: a set of named fields,
each of which is itself a value.

```
{ factors: ["passkey"], consented: ["email"] }
```

Records compose field by field. Two records are compared on the lattice
field-by-field: a record **A** is more constrained than a record **B** if every field
in A is more constrained than the corresponding field in B, and A has at least
as many fields.

**Records are open by default.** A record schema describes what must be
present; it says nothing about what else might be there. `{ factors:
[...string] }` means "must have a `factors` field containing strings". Any record with a conforming
`factors` field satisfies it, regardless of what other fields it carries.

```
{ factors: [...string] }   -- must have factors; may have any other fields

-- this session satisfies the schema:
{ id: "s_01HXYZ", factors: ["passkey"], region: "EU" }
```

Openness is the right default for identity. A policy author rarely intends to
say "this session must contain these fields and no others". Closed records, which do
constrain all fields to be exactly as specified, are the exception and require
explicit opt-in. For practical purposes in the rest of this series, assume
records are open unless stated otherwise.

The session aggregate starts at `⊤`. A brand-new session is an open record
with no constraints at all — it is compatible with every possible schema. As
evidence accumulates, fields are added or refined, and the record moves down
the lattice toward increasingly specific positions. Openness means each new
field narrows the record without invalidating existing state.

## Sets

Where records hold named fields, identity state frequently needs to hold
collections of things. For these, Trellis uses **sets**: unordered collections of values with no
duplicates.

Ordering rarely carries meaning in identity. The order in which a user
completed authentication factors is an audit detail, not a structural property
of their session state. Treating these collections as sets rather than
sequences avoids a class of spurious non-equivalences: `{ factors: ["totp",
"password"] }` and `{ factors: ["password", "totp"] }` are the same session
state, and the type system reflects that.

Sets follow the same lattice rules as every other value. More constrained sets
sit lower; unification produces the most constrained set consistent with both
inputs.

**Open sets** permit additional elements:

```
[...string]    -- any set of strings, including empty
[string, ...]  -- a non-empty set of strings
```

**Closed sets** specify their contents exactly:

```
["passkey"]              -- exactly the set { passkey }
["password", "totp"]     -- exactly the set { password, totp }
```

**Membership constraints** sit between these extremes. An effect like
`[..., "totp"]` expresses a membership constraint: `"totp"` must be in the
set. When unified with a concrete set that does not yet contain `"totp"`,
unification adds it:

```
["password"] & [..., "totp"]  =>  ["password", "totp"]
```

This is how task effects accumulate on a session aggregate. Each effect is a
membership constraint. Unification resolves all constraints against the current
value and produces the most constrained set that satisfies them all. Adding the
same element twice is idempotent — the set does not grow.

## Unification

Unification (`&`) is the meet of the lattice: it produces the most constrained
value consistent with both inputs. It merges constraints rather than relaxing
them.

### Commutativity

```
A & B  =  B & A
```

The order of operands does not matter. Checking `session & requirement` is
equivalent to checking `requirement & session`. This symmetry is why
"checking whether a session satisfies a policy" is the same operation as
"checking whether a policy constrains a session" — there is only one
operation.

### Associativity

```
(A & B) & C  =  A & (B & C)
```

Unification is associative. This means a chain of requirements can be
accumulated in any order and the result is the same. Combining three policies
— authentication, consent, and role — is order-independent.

### Idempotency

```
A & A  =  A
```

Unifying a value with itself returns the same value. Applying the same effect
twice to an aggregate produces the same result as applying it once. This is
the property that makes task retry safe: re-running a committed effect does
not corrupt the aggregate.

### Record unification

Records unify field by field. Fields present in both operands are unified
recursively. Fields present in only one operand are included as-is (since the
other operand is an open record that does not constrain them).

```
{ factors: ["password"], region: "EU" }
  &
{ factors: [..., "totp"], consented: ["email"] }

  =>

{ factors: ["password", "totp"], region: "EU", consented: ["email"] }
```

The `factors` field unifies: `["password"]` gains the constraint `[..., "totp"]`
and becomes `["password", "totp"]`. The `region` field is present only in the
left operand and passes through. The `consented` field is present only in the
right operand and is added.

### Contradiction

If two values cannot be reconciled, their unification is `⊥`:

```
{ canApprove: true } & { canApprove: false }  =>  ⊥
```

`true` and `false` are closed scalar values that share no common refinement.
No session state can satisfy both simultaneously. `⊥` is not an error — it is
a value that represents the contradiction. The system can detect it and reason
about it. A policy check that produces `⊥` means: this session cannot satisfy
this requirement. Not just "not yet" — flatly impossible given the current
constraints.

## Disjunction

Disjunction (`|`) is the join of the lattice: it produces the least constrained
value that is still at least as constrained as both inputs. Concretely, it
expresses alternatives — a value that satisfies at least one branch.

```
{ factors: ["passkey"] } | { factors: ["password", "totp"] }
```

This value sits **above** both branches on the lattice — it is less
constrained than either concrete session state, because it accepts more
sessions. It is more constrained than `⊤` because it requires a `factors`
field with a specific shape.

### Disjunction and unification interact

When a session is unified with a disjunctive requirement, unification is
distributed across the branches:

```
session & (A | B)  =  (session & A) | (session & B)
```

Each branch is evaluated independently. Branches that produce `⊥` are
discarded. What remains is a disjunction of the surviving branches.

```
session:     { factors: ["password"] }
requirement: { factors: ["passkey"] } | { factors: ["password", "totp"] }

session & requirement
  =  ({ factors: ["password"] } & { factors: ["passkey"] })
   | ({ factors: ["password"] } & { factors: ["password", "totp"] })

  =  ⊥
   | { factors: ["password", "totp"] }

  =  { factors: ["password", "totp"] }
```

The passkey branch collapses to `⊥` — `"password"` and `"passkey"` are
distinct elements and their unification is contradictory. The password+TOTP
branch survives. The result is a single concrete target: the session needs
`"totp"` added to its factors. This is the gap.

### Disjunction does not enumerate flows

A policy expressed as a disjunction is not a list of permitted flows. It is a
constraint on what the final session state must look like. The paths through
the task registry to each branch are derived at runtime by the planner. The
policy author states what is acceptable; the planner finds how to get there.

Adding a new factor type to the registry automatically makes it available as a
path through any policy that would accept it, without any change to the policy
itself.

## Subtyping as lattice order

In most type systems, subtyping is defined by a separate mechanism: interface
implementation, explicit declaration, or nominal hierarchy. In a lattice-based
system, subtyping falls directly out of the order relation.

**A is a subtype of B if and only if A ≤ B** — that is, A is more constrained
than B, or equivalently, A & B = A.

```
{ factors: ["passkey"] }  ≤  { factors: [...string] }
```

Any session satisfying the left schema also satisfies the right, because the
left is more specific. This is Liskov substitutability, expressed as a
position on the lattice.

This matters for delegation and for policy composition. A resource that
accepts `{ factors: [...string] }` accepts any session that has completed any
factor. A resource that requires `{ factors: ["passkey"] }` is more demanding
— it accepts a strict subset. The subtype relationship tells you exactly which
requirements are compatible with which others, without any annotation.

### Checking subsumption

Whether one schema subsumes another is a single unification check:

```
A subsumes B  iff  A & B = B
```

If unifying A with B returns B unchanged, B is at least as constrained as A —
every value satisfying B also satisfies A. This is the check used at
authorisation boundaries: does this session state subsume the policy?

```
session: { factors: ["passkey"], consented: ["email"] }
policy:  { factors: ["passkey"] }

session & policy
  = { factors: ["passkey"], consented: ["email"] } & { factors: ["passkey"] }
  = { factors: ["passkey"], consented: ["email"] }   -- unchanged w.r.t. policy fields
```

The policy fields are unchanged after unification with the session — the
session is at least as constrained as the policy on every dimension the policy
cares about. Authorisation granted.

## Computing the gap

When a session does not yet satisfy a requirement, the unification reveals
exactly what is missing. The result of `session & requirement` is neither the
session nor `⊥` — it is an intermediate value: the minimum state the session
must reach to satisfy the requirement.

```
session:     { factors: ["password"] }
requirement: { factors: ["password", "totp"] }

gap = (session & requirement) \ session
    = { factors: ["password", "totp"] } minus what session already holds
    = { factors: [..., "totp"] }         -- totp must be added
```

The gap is the difference between the unified result and the session's current
position. It is itself a lattice value — a schema the session must reach.
Tasks whose effects unify with the gap are candidates for the planner.

This computation is what allows orchestration to be derived rather than
prescribed. The gap is always computable; it always points at the minimum
remaining work. There is no need to enumerate the paths to each possible
requirement — the lattice arithmetic finds them.

### Partial satisfaction and multiple gaps

A requirement can contain multiple independent dimensions. A session may
satisfy some and not others:

```
session:     { factors: ["passkey"] }
requirement: { factors: ["passkey"], consented: ["email"] }

gap: { consented: ["email"] }  -- factors satisfied; consent missing
```

The planner can work on multiple dimensions in parallel if independent tasks
exist for each. Dependencies between dimensions are expressed through task
preconditions, not through the type system directly.

## Type parameters

Tasks can be generic. A `Challenge<F: string>` task parameterised over the
factor type `F` covers passkeys, TOTP, and hardware tokens without duplicating
the surrounding logic. The type parameter is a lattice value — it is
constrained to be a `string`, but further constrained by the caller to a
specific factor name.

```
task Challenge<F: string> {
  precondition: { factors: [] }
  input:        { factorType: F }
  effect:       { factors: [..., F] }
}

-- instantiated for passkey:
Challenge<"passkey">
  precondition: { factors: [] }
  input:        { factorType: "passkey" }
  effect:       { factors: [..., "passkey"] }
```

Type parameters are resolved at [planning time](@/blog/trellis-planning.md). The planner selects tasks from
the registry and resolves their type parameters against the current aggregate
state and the goal. The instantiated task — with concrete type arguments — is
what the executor receives.

Generic tasks interact with the lattice in the expected way. A task
parameterised over `F: "passkey" | "totp"` accepts either factor type but no
other. The constraint on `F` is a lattice value; it can be unified, restricted,
or composed like any other.

## ⊥ in practice

`⊥` appears in three situations:

**Contradiction in requirements.** Two constraints that cannot both be
satisfied produce `⊥` when unified. Segregation of duties policies are
expressed this way: roles whose combined constraint is `⊥` cannot be held
simultaneously.

```
initiator & approver  =>  ⊥
```

This is not a runtime error. It is a static property of the role definitions.
An IGA system can detect SoD violations by checking whether any pair of
granted roles unifies to `⊥` without ever running a workflow.

**No remaining branch.** When a disjunctive requirement is unified with a
session and every branch collapses, the result is `⊥`. The session cannot
satisfy the requirement — not because it lacks state, but because the state it
holds is incompatible with all branches.

```
session:     { factors: ["sms-otp"] }   -- deprecated factor
requirement: { factors: ["passkey"] } | { factors: ["password", "totp"] }

session & requirement  =>  ⊥   -- sms-otp satisfies neither branch
```

The system can surface this as a specific failure: not "authentication
incomplete" but "the evidence you hold is incompatible with this requirement".

**Explicit impossibility.** A value of `⊥` can appear in a schema
deliberately, to express that a field must never be set or that a type is
intentionally uninhabited. This is rare in identity contexts but useful for
expressing hard prohibitions.

## Composing policies

Policies are values. They compose with the same operations that apply to any
other value.

**Stricter by unification.** Two independent requirements combined with `&`
produce a requirement that must satisfy both:

```
authRequirement  &  consentRequirement
  =>  { factors: ["passkey"], consented: ["email"] }
```

This is how layered access control is expressed: a base authentication
requirement combined with a per-resource consent requirement. The result is a
single lattice value the planner can work toward.

**More permissive by disjunction.** Two requirements combined with `|` produce
a requirement that either suffices:

```
adminPolicy  |  ownerPolicy
  =>  { role: "admin" } | { ownerId: currentUser }
```

Either being an admin or being the resource owner satisfies the combined
policy. The planner explores both branches and chooses whichever is reachable
from the current session state.

**Policy inheritance.** If policy A ≤ policy B (A is more constrained), any
session satisfying A also satisfies B. This is the basis for policy inheritance
in hierarchical access models: a resource at a deeper level can have a stricter
policy, and any session cleared for the deeper level is automatically cleared
for all parent levels.

## What this rules out

The lattice model is deliberately constrained. Some things that are
expressible in other policy languages are not expressible here, and that
exclusion is intentional.

**Negation.** There is no `NOT` operator. You cannot express "authenticated
with any factor except SMS OTP". You can express "authenticated with passkey
or password+TOTP" — a positive requirement — but not a negative exclusion over
an open set. This keeps the lattice well-founded: negation in a lattice
produces a complemented lattice, which introduces significant complexity and
loses the clean gap-computation property.

Negative constraints are instead expressed structurally: the deprecated factor
simply does not appear in any branch of a valid policy. The exclusion is
implicit in the policy's positive statement of what is acceptable.

**Temporal constraints.** "Authenticated within the last 15 minutes" is not
a lattice value — it is a predicate over time. Trellis handles this by
treating `{ stepUpAt: timestamp }` as a concrete field on the session
aggregate, with the resource policy specifying `{ stepUpAt: >=cutoff }` where
the cutoff is computed at evaluation time. The lattice value is the timestamp;
the freshness check is a constraint on that value.

**Dynamic secrets.** A session cannot hold `{ code: "123456" }` as evidence —
the TOTP code itself should never appear in the aggregate. The aggregate holds
what was proven (`{ factors: ["totp"] }`), not the secret that proved it.
Protocol services validate secrets and return effects; the effect is the
aggregate state. The secret never enters the lattice.
