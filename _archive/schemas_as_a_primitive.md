+++
title = "Trellis - Schemas as a primitive"
date = 2026-06-20
draft = true
tags = ["trellis", "type-theory", "cue"]

[extra]
series = "trellis"
+++

Trellis takes a lot of inspiration from [CUE](https://cuelang.org/). Just like CUE there is no differentiation between values and datatypes — they all live on the lattice.

![](/images/lattice.svg)

This way of unifying schemas and concrete values into a single primitive allows us to elegantly express both the authentication state (a concrete value) and the authentication requirement (a schema) using the same language and the same operations.

## Top and Bottom

`⊤`: Top is the least constrained value. The result of unification between `⊤` and any concrete value `X` is `X`. A session that has not yet authenticated sits at Top — it is compatible with everything, but also tells you nothing.

`⊥`: Bottom is the most constrained value. No constructable value satisfies it. If unification produces Bottom, the constraint cannot be met.

Between Top and Bottom lies the lattice of all possible values, ordered by how specific they are. A concrete value like `{ mfa: "totp" }` is more constrained than `{ mfa: string }`, which is itself more constrained than `⊤`.

## Operators

**Unification** `&` combines two values, requiring both to hold simultaneously:

```
{ user: string } & { user: "alice" }  =>  { user: "alice" }
```

If two values are incompatible, unification yields `⊥`.

**Disjunction** `|` expresses a set of alternatives:

```
"password" | "passkey" | "totp"
```

This is a value that must be one of those three strings. Disjunction is how Trellis expresses policy flexibility — an authentication requirement might accept any one of several factor types.

## Expressing authentication requirements

By using the lattice as the foundation, authentication requirements become values
you can compute with. A resource policy is a schema. A session's current
authentication state is a value. Satisfying the policy is simply checking whether
the value falls within the schema — whether it unifies without producing `⊥`.

This means policy evaluation, session inspection, and requirement composition all
use the same primitive operations. There is no separate policy engine with its
own language — the lattice is the engine.

```
requirement: { factors: ["passkey"] | ["password", "totp"] }
session:     { factors: ["passkey"] }

session & requirement  =>  { factors: ["passkey"] }  -- satisfied
```

When the session does not satisfy the requirement, Trellis can compute the
difference: what constraints remain unmet, and what steps would move the session
toward satisfying them. This is the foundation for progressive authentication.
