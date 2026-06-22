+++
title = "Trellis - Task retry semantics"
date = 2026-06-24
draft = true
description = "Task failure is routine. How the executor handles transient failures, permanent failures, and re-planning without losing progress or surprising the user."
tags = ["trellis", "identity", "tasks"]

[extra]
series = "trellis"
+++

The [introductory post](@/blog/trellis-introduction.md) described tasks as executions the [executor](@/blog/trellis-execution.md) carries out
towards a service: if the service call succeeds, the aggregate is mutated to
reflect the effect. That framing covers the happy path. This post covers what
happens when it does not.

Failures in a task chain are not exceptional — they are a routine part of
execution. Services go unavailable. Users abandon flows. Credentials are
wrong. Networks time out. A system that handles only success is not a system;
it is a demo. The executor's failure model is what makes the task abstraction
usable in production.

## Task outcomes

A task execution has four possible outcomes:

- **Success** — the service call completed and the effect was applied to the
  aggregate. The executor advances to the next task in the plan.
- **Transient failure** — the service call failed in a way that may not repeat:
  a timeout, a temporary unavailability, a rate limit. The task has not applied
  its effect. The aggregate is unchanged.
- **Permanent failure** — the service call failed in a way that will not
  resolve by retrying: a bad credential, a revoked token, a hard policy
  rejection. Retrying the same task is pointless.
- **User cancellation** — the user abandoned the interaction mid-task. The
  effect has not been applied. From the system's perspective this is similar
  to a permanent failure for the current session context, though the session
  itself remains intact.

```
outcome VerifyTOTP =
  | Success      { effect: { factors: [..., "totp"] } }
  | Transient    { reason: string, retryAfter?: duration }
  | Permanent    { reason: string }
  | Cancelled
```

The executor's behavior branches on which outcome it receives. This branching
is the core of the retry model.

## The aggregate as recovery point

The key property that makes retry tractable is that effects are commit points.
An effect is applied to the aggregate only on success — atomically, by the
command that the executor issues to the mutating service. A task that fails
transiently has produced no side-effect on the aggregate. The aggregate state
is exactly what it was before the attempt.

This means the executor can retry a transient failure without any compensating
logic. The task's preconditions are still satisfied (the aggregate hasn't
changed), its inputs are still available, and its effect is still the right
next step. Retry is safe because it is idempotent with respect to the
aggregate.

```
-- before VerifyTOTP attempt
{ id: "s_01HXYZ", factors: ["password"] }

-- after transient failure (timeout)
{ id: "s_01HXYZ", factors: ["password"] }   -- unchanged

-- safe to retry
```

If the retry succeeds, the effect is applied and the chain advances. If it
fails again, the executor applies its backoff policy and tries once more, up to
a configured limit.

Idempotency extends further: because effects are lattice values merged into the
aggregate via unification, applying the same effect twice produces the same
result as applying it once. `{ factors: ["password"] } & { factors: [...,
"totp"] }` yields `{ factors: ["password", "totp"] }` whether or not `"totp"`
was already present. The aggregate does not drift if a command is delivered more
than once.

## Retry within a task versus re-planning

Retry addresses transient failures within a single task. But some failures are
not transient — and even transient failures, after enough retries, become
effectively permanent for the current execution. When a task cannot succeed,
the executor does not re-run it. It hands control back to the [planner](@/blog/trellis-planning.md).

The planner does not maintain a plan across time. It derives the plan from the
current aggregate state and the target schema each time it is called. After a
task failure, the planner is asked for the next step given the aggregate's
current position on the lattice — which is exactly the same position it was in
before the failed task ran, because no effect was applied.

This is not a special failure-handling path. It is the same computation the
planner performs on every step. The planner does not know a task failed; it
only knows the current state and the goal.

```
-- planner re-derives after VerifyTOTP permanently fails
current: { factors: ["password"] }
target:  { factors: ["passkey"] | ["password", "totp"] }

-- VerifyTOTP is still in the registry, but the executor marks it unavailable
-- for this session after exhausting retries. The planner sees:
available tasks: [ ChallengePasskey ]
-- passkey preconditions may not be met; planner may return: no path
```

If the planner finds an alternative path — a different task or branch — the
executor follows it. If no path exists, the chain is exhausted and the
executor surfaces the failure to the caller.

## Disjunction as resilience

The disjunction in policy schemas is not only about user choice — it is also
what gives the system resilience in the face of service failures.

A policy of `{ factors: ["passkey"] | ["password", "totp"] }` has two branches.
If the passkey service is unavailable, the executor exhausts its retries on
`ChallengePasskey` and marks that path as blocked. The planner recomputes and,
if the session already holds a password factor, routes to `VerifyTOTP` instead.
The disjunction absorbs the outage without any administrator intervention.

```
-- passkey service down, transient failure exhausted
blocked: ChallengePasskey

-- planner recomputes: password branch open?
current: { factors: ["password"] }
         -- yes: VerifyTOTP preconditions met

-- executor routes to VerifyTOTP, chain continues
```

This falls out of the model naturally. Policy authors do not write fallback
logic — they express requirements. The lattice arithmetic and the planner's
re-derivation do the rest.

## Partial chains and chain-level recovery

A task chain may have progressed several steps before a failure occurs. Because
the aggregate accumulates committed effects at each step, the chain does not
restart from the beginning. The planner re-derives from wherever the aggregate
currently sits.

Consider a three-step chain: `VerifyPassword → VerifyTOTP → RequestConsent`.
If `RequestConsent` fails transiently after the first two tasks have committed
their effects, the aggregate holds `{ factors: ["password", "totp"] }`. The
planner derives a one-step plan: `RequestConsent` only. The user is not asked
to re-enter their password or TOTP code.

```
-- after VerifyPassword and VerifyTOTP committed
{ factors: ["password", "totp"] }

-- RequestConsent fails transiently
-- planner re-derives from current aggregate:

remaining gap: { consented: [..., "email"] }
next task:     RequestConsent   -- only step remaining
```

This is the advantage of making the aggregate the source of truth for chain
progress rather than a separate checkpoint store. Progress is implicitly
durable — it is the aggregate state itself.

## Permanent failures and user visibility

When a task fails permanently — a bad TOTP code, a cancelled passkey ceremony
— the executor does not silently re-plan. It surfaces the failure to the user
before requesting the next step.

The reason is that a re-plan in this context can produce surprising behavior.
If the user enters a wrong TOTP code and the executor silently pivots to
requesting a passkey, the user receives a challenge for a factor they did not
expect. From their perspective the system behaved unpredictably.

The executor applies a policy: on permanent failure, report the outcome to the
user or the calling layer before presenting any new challenge. This may be as
simple as an error message before re-prompting for the same factor (if the task
is retryable in principle, just not idempotent on input), or a fuller
re-presentation of the available options if the executor is pivoting to a
different branch.

```
-- VerifyTOTP: permanent failure (wrong code)
outcome: Permanent { reason: "invalid_otp" }

-- executor: surface error, then re-present options
error_to_user: "The code was incorrect. Please try again."

-- re-prompt for same task (not a re-plan)
```

The distinction between a transient failure (retry silently) and a permanent
failure (report before continuing) is what keeps the UX coherent across
retries and re-plans.

## Session integrity across failures

A session that has experienced failures remains a valid session. Its aggregate
state reflects only committed effects; failed attempts leave no trace. The
session can be resumed, handed to a different executor instance, or picked up
by the user on a different device.

This is a consequence of the same design that makes retry safe: because
progress is the aggregate state, and because the aggregate is owned and
persisted by the mutating service, the executor is stateless with respect to
chain progress. Any executor instance can derive the current plan from the
aggregate and continue where another left off.

```
-- session picked up on new device after failure
query SessionState("s_01HXYZ") => { factors: ["password"] }

-- planner re-derives from scratch, same result as before
next: VerifyTOTP   -- chain continues seamlessly
```

This property is also what enables horizontal scaling of the executor: executor
instances do not share state with each other. They share the aggregate, via the
query and command engine, and that is sufficient.

## What the model does not cover

These semantics apply to the interactive task path — the executor driving a
user-facing authentication or consent flow. The lifecycle service, which handles
joiner, mover, and leaver events, operates on different timing constraints and
may require different retry and compensation strategies. That path is covered in
a later post.

Similarly, the model above treats the command that applies an effect as
atomic and reliable once issued. In a distributed system, command delivery
itself can fail. How the command engine handles at-least-once delivery and
how mutating services achieve idempotency at the command layer — rather than
just at the lattice level — is a topic for when we get to the infrastructure
details of the command engine.
