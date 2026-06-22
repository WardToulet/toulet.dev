+++
title = "Trellis - Planning"
date = 2026-06-24
draft = true
description = "How the planner derives a subtree of viable tasks from the current aggregate state and a target schema — no scripts, no stored workflows, always current."
tags = ["trellis", "identity", "tasks", "planning"]

[extra]
series = "trellis"
+++

The [previous post](@/blog/trellis-introduction.md) described tasks as the unit of execution and the aggregate
as the unit of state. Planning is the computation that connects them: given
where the aggregate is and where it needs to be, what can the executor do next?

The answer is not a single next step. The planner produces a **subtree** —
the full set of viable task executions, organised by what they require and
what they produce. The executor walks that tree. This post describes how the
tree is built and what its structure means.

## What the planner produces

A plan is not a script. A script is a sequence of steps determined in
advance; deviating from it requires a new script. A plan in Trellis is a
subtree of the task registry rooted at the current aggregate state, with each
node representing a task the executor could run next and each edge representing
"after this effect is applied, these tasks become available."

```
current: { factors: ["password"] }
target:  { factors: ["passkey"] | ["password", "totp"] }

plan subtree:

  [VerifyTOTP]              -- preconditions met; effect closes the gap directly
    └─ (satisfied)

  [ChallengePasskey]        -- preconditions NOT met: no enrolled passkey
     (pruned)
```

The subtree contains every task that could make progress toward the goal from
the current state. Tasks whose preconditions are not satisfied are excluded.
Tasks whose effects would not move the aggregate closer to the goal are
excluded. Everything else is in the tree.

As a task's effect is applied and the aggregate advances, the planner
recomputes. The subtree is always derived from the current aggregate state —
it is never stored, never stale, never in need of invalidation.

## Depth and branching

The subtree can have depth. A task's effect may satisfy the preconditions of
further tasks, making them available at the next level. A session starting
from `⊤` with a target of `{ factors: ["password", "totp"] }` produces a
two-level tree:

```
current: {}   (at ⊤)
target:  { factors: ["password", "totp"] }

level 1 — tasks available now:
  [VerifyPassword]
    effect: { factors: ["password"] }
    └─ level 2 — tasks available after VerifyPassword:
         [VerifyTOTP]
           effect: { factors: [..., "totp"] }
           └─ (satisfied)
```

The tree expresses what is possible, not what is required. In a richer policy
— one using disjunction — multiple branches may be open simultaneously, each
representing a different path to the goal:

```
target: { factors: ["passkey"] | ["password", "totp"] }

level 1:
  [ChallengePasskey]        -- if enrolled passkey exists
    └─ (satisfied)
  [VerifyPassword]
    └─ [VerifyTOTP]
         └─ (satisfied)
```

Both paths lead to satisfaction. The executor picks one; the user may have
input into which. If one path becomes blocked, the other remains. The
disjunction in the policy is the disjunction in the tree.

## Transient failures stay in the tree

A task that failed transiently has not applied its effect. The aggregate is
unchanged. The task's preconditions are still met. It remains in the subtree.

This is deliberate. Removing a task from the plan on a transient failure would
cause the planner to route around it — potentially routing the user through a
longer or less appropriate path — on the basis of a temporary condition. The
[executor handles retry](@/blog/trellis-task-retry.md) within the task; the planner does not need to know.

Only two conditions prune a task from the tree: its preconditions are not
satisfied by the current aggregate state, or the executor has exhausted its
retry budget for that task and marked it as blocked for this execution.
Blocking is local to the current execution; it does not affect the registry
or future plans.

## Planning is scoped to an aggregate

A plan is always computed relative to a single aggregate. The planner holds
the task registry, receives the current aggregate state from the query engine,
and computes the subtree against the target schema. It does not look across
aggregate boundaries.

This scoping is intentional. An aggregate is an ownership boundary: one
service owns it, one domain model describes it, one set of commands mutates
it. A planner that crossed aggregate boundaries would need to reason about
the internal models of services it does not own. The indirection of binding
preserves that encapsulation.

## Cross-aggregate planning via binding

Some goals cannot be expressed within a single aggregate. A session aggregate
needs to assert a user's identity, but the identity claim may reside in a
user-profile aggregate owned by a different service. An entitlement check
requires reading from an entitlement aggregate. The session aggregate does not
own that data.

Binding is how the planner crosses this boundary without violating it. A
binding is a relationship between two aggregates: aggregate A can draw on
state from aggregate B, but only through a declared binding that names the
condition and the relationship.

When the planner encounters a goal that requires a binding, it treats the
binding condition itself as the target for the current aggregate:

```
current:  { id: "s_01HXYZ", factors: ["password", "totp"] }
target:   { factors: [...], userId: bound(UserProfile, { verified: true }) }

planner sees: binding condition not yet satisfied
next goal:    establish UserProfile binding for this session
```

This produces a binding task — a task whose effect is not an addition to the
session's own state, but the establishment of a reference to the bound
aggregate:

```
task BindUserProfile {
  precondition: { factors: [string, ...] }   -- must be partially authenticated
  input:        { userId: string }
  effect:       { profileBinding: UserProfileId }
}
```

Once the executor runs `BindUserProfile` and the binding is committed to the
session aggregate, the goal that triggered it — `userId: bound(UserProfile, {
verified: true })` — can be evaluated. The planner now fires a new planning
cycle, this time scoped to the bound `UserProfile` aggregate, with the bound
condition as the target.

## Recursive composition

After the binding is established, the [executor](@/blog/trellis-execution.md) fires a fresh plan on the bound
aggregate. That plan is computed by the planner in exactly the same way: task
registry, current state of the bound aggregate, target schema derived from the
binding condition.

```
-- new planning cycle on UserProfile aggregate
current:  { id: "up_alice", verified: false }
target:   { verified: true }

plan subtree:
  [VerifyEmailAddress]
    effect: { verified: true }
    └─ (satisfied)
```

The executor drives that sub-plan to completion. When the bound aggregate
satisfies the binding condition, control returns to the original planning cycle.
The session aggregate's binding is now resolved, and the plan for the session
aggregate can proceed.

This composition is unbounded. A binding condition on the bound aggregate may
itself require a further binding, producing a chain of planning cycles across
as many aggregates as the goal requires. Each cycle is scoped to one aggregate.
Each knows only the current state of that aggregate and the goal it has been
given. No cycle needs to understand the full chain.

```
session ──bind──▶ UserProfile ──bind──▶ IdentityProvider
   plan A              plan B                plan C
   (session             (profile              (external
    aggregate)           aggregate)            aggregate)
```

The depth of the chain follows from the data model, not from any special
planning logic. The planner is the same component at each level. The executor
is the same component at each level. The aggregate changes; the machinery does
not.

## What the plan is not

A plan is not a transaction. The executor may run tasks from a plan over an
extended period — a user may be idle between steps, the session may span
minutes or hours. The aggregate accumulates effects as they commit; there is
no plan-level atomicity.

A plan is not a workflow definition. It is not authored by an administrator,
not stored, not versioned. It is derived at runtime from the task registry,
the aggregate state, and the target schema. Changing the registry or the
policy changes the plan for future executions automatically.

A plan is not a guarantee. If the aggregate state changes externally — another
session commits an effect, a lifecycle event modifies an entitlement — the plan
is re-derived. The subtree always reflects the current reality.
