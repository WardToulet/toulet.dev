+++
title = "Trellis - Execution"
date = 2026-06-24
draft = true
description = "How the executor drives user interactions, calls services, and advances through the plan one committed effect at a time."
tags = ["trellis", "identity", "tasks", "execution"]

[extra]
series = "trellis"
+++

[Planning](@/blog/trellis-planning.md) produces a subtree of viable tasks. Execution is the process of
walking that tree to a state where the aggregate satisfies the goal.

**The executor** is the component that does this walking: it drives user
interactions, calls services, issues commands, and decides what comes next at
each step.

This post describes how the executor works, how it interacts with the planner,
and how it handles the transitions between tasks, bound aggregates, and
completion.

## The executor's inputs

The executor is given three things:

- **The session context** — an identifier for the current session, used to
  fetch aggregate state and to issue commands.
- **The goal** — the target schema the aggregate must satisfy. This may come
  from a resource policy, a calling application, or an upstream planning cycle
  in the case of a bound aggregate.
- **The task registry** — the set of typed tasks available for this context.
  The registry may be scoped: a high-assurance resource may only admit a subset
  of factors.

The executor does not hold a plan. It asks the planner for the current subtree
whenever it needs to know what comes next. The planner is a function, not a
state machine; the executor is its driver.

## The execution loop

The core of execution is a loop:

1. **Query** — fetch the current aggregate state from the [query engine](@/blog/trellis-query-plans.md).
2. **Check** — does the aggregate satisfy the goal? If yes, execution is
   complete.
3. **Plan** — ask the planner for the current subtree given the aggregate state
   and the goal.
4. **Select** — choose the next task to run from the subtree's current frontier.
5. **Interact** — collect the task's inputs, from the user or the calling
   context.
6. **Call** — invoke the task's target service with the inputs.
7. **Handle** — on success, issue the command to apply the effect; on failure,
   handle retry or re-planning (covered in the [retry post](@/blog/trellis-task-retry.md)).
8. **Loop** — return to step 1.

```
view   ← {}   -- executor's local view, built from task effects

loop:
  state  ← query(aggregateId)
  if state & goal ≠ ⊥ and state satisfies goal: return satisfied

  tree   ← plan(state & view, goal, registry)   -- view prunes the frontier
  task   ← select(tree.frontier)
  inputs ← collect(task.inputSchema)             -- from session context or user
  result ← call(task.service, inputs)

  match result:
    Success(effect) → command(aggregateId, effect)
                      view ← view & effect        -- accumulate into local view
                      continue
    Transient(...)  → retry or re-plan; continue
    Permanent(...)  → surface error; re-plan or halt
    Cancelled       → halt
```

Each iteration of the loop commits at most one effect. Progress is always
durable before the next step begins.

![Execution loop flowchart: query aggregate → satisfied check (exits to done) → plan → select task → collect inputs → call service → result branches to success (issue command, update view, loop back to query) or failure (surface error / retry / halt)](/images/execution-loop.svg)

## Selecting from the frontier

The planner's subtree may have multiple tasks at its frontier — tasks whose
preconditions are satisfied and which would each make progress toward the goal.
This happens whenever the policy contains a disjunction with multiple branches
currently open.

The executor must choose one. The selection strategy is pluggable, but the
common cases are:

- **Single option** — only one task is available; select it without prompting.
- **User preference** — present the available options to the user. A user with
  both a passkey and a TOTP authenticator enrolled can choose which factor to
  use.
- **Ranked preference** — the registry or the calling policy declares a
  preference order. Passkey before TOTP; hardware token before software token.
  Select the highest-ranked available task.
- **Context-driven** — device posture, location, or session metadata inform
  the selection. A mobile client favors biometric factors; a server-side call
  may have no user-facing options at all.

The selection logic sits in the executor, not the planner. The planner is
policy-neutral: it exposes what is possible. The executor decides what to
attempt.

## Affinity

Tasks can declare an **affinity group** — a label that marks them as part of
a logical unit. Affinity is a presentation hint for the executor, not a
constraint on the planner. It answers the question: when multiple tasks are
available, which ones belong together from the user's perspective?

The rule is strict: the executor must always surface every available task to
the user. Affinity never hides options. What it does is group related tasks so
the user sees "sign in with magic link" as one coherent choice alongside
"passkey" and "TOTP" — not as a pair of disconnected tasks they must navigate
separately.

```
task CreateMagicLink {
  affinity:     "magic-link"
  precondition: {}                     -- available from the start
  input:        { email: string }
  effect:       { magicLinkSent: true }
}

task AwaitMagicLink {
  affinity:     "magic-link"
  precondition: { magicLinkSent: true }  -- only after the link is sent
  input:        {}                       -- no user input; listens for mutation
  effect:       { factors: [..., "email"] }
}
```

The two tasks share the `"magic-link"` affinity. `CreateMagicLink` is on the
frontier immediately — its precondition is empty. `AwaitMagicLink` is not on
the frontier yet, but the executor knows it is next in the affinity group
because it would become available after `CreateMagicLink`'s effect is applied.
The executor surfaces the whole group as one option.

When the user selects "magic link", the executor drives the group in sequence:

1. **CreateMagicLink** — the executor collects the user's email address, calls
   the service, which dispatches the link and commits `{ magicLinkSent: true }`
   to the session aggregate. The user sees a "check your email" screen.

2. **AwaitMagicLink** — the precondition is now satisfied. The executor
   advances to this task immediately, without prompting the user again.
   `AwaitMagicLink` has no inputs; it opens a subscription on the aggregate
   via the query engine and waits.

The subscription is the interesting part. Clicking the magic link on another
device or tab causes a separate request to validate the token and commit
`{ factors: [..., "email"] }` to the aggregate. The `AwaitMagicLink` task
resolves when that mutation arrives — the executor's waiting call returns with
the effect, the command is issued, and the chain continues as if the task had
completed synchronously. From the execution loop's perspective, nothing is
special: the service call took longer than usual, and it happened to be driven
by an event rather than by user input in the current session.

```
-- original session: waiting
{ id: "s_01HXYZ", magicLinkSent: true }

-- user clicks link on phone; separate request commits:
{ id: "s_01HXYZ", magicLinkSent: true, factors: ["email"] }

-- AwaitMagicLink task resolves; executor issues command, loop continues
```

Meanwhile, the user on the original device can see the other available options
— passkey, TOTP — at any time. Affinity groups a set of tasks for presentation
but does not start an exclusive mode. If the user decides not to wait for the
email and picks a passkey instead, the executor abandons the `AwaitMagicLink`
subscription and drives the passkey flow. The `{ magicLinkSent: true }` state
on the aggregate is inert — it satisfies no goal on its own and will eventually
be cleaned up by the lifecycle service.

## Collecting inputs

Each task declares an input schema. Before calling the task's service, the
executor must obtain a value that satisfies that schema. How it does so depends
on the task:

- **User-facing tasks** — the executor renders an appropriate prompt (a
  password field, a passkey ceremony, a TOTP input, a consent dialog) and waits
  for the user's response. The response is validated against the input schema
  before the service call is made.
- **Silent tasks** — some tasks take inputs that are already available in the
  session context, such as a `userId` carried on the session from the outset.
  No user interaction is needed, and no aggregate query is required beyond
  what the execution loop already performs.
- **Protocol tasks** — tasks backed by protocol services (WebAuthn, OIDC)
  initiate an exchange that may involve browser redirects or device interaction.
  The executor orchestrates the initiation and awaits the callback.

```
task ChallengePasskey {
  precondition: { factors: [], enrolledPasskey: true }
  input:        { credentialId: string, clientDataJSON: bytes }
  effect:       { factors: [..., "passkey"] }
}

-- executor:
challenge ← webauthn.beginAssertion(session.enrolledCredentials)
response  ← await user.completeAssertion(challenge)
inputs    ← { credentialId: response.id, clientDataJSON: response.clientDataJSON }
```

The executor does not know the protocol details. It knows the input schema and
the service endpoint. The protocol service translates between them.

## Issuing commands

When the service call succeeds and returns an effect, the executor issues a
command to the mutating service that owns the aggregate:

```
command ApplyEffect {
  target:  "s_01HXYZ"
  effect:  { factors: [..., "passkey"] }
  causedBy: taskExecution("ChallengePasskey", executionId: "te_9QRST")
}
```

The `causedBy` field is an audit reference: it links the aggregate mutation to
the specific task execution that produced it. The aggregate's history is a
sequence of committed effects, each traceable to the task that caused it. This
supports audit, debugging, and governance — who added which factor, when, via
which task.

The command is issued to the command engine, which routes it to the owning
mutating service. The executor does not call the mutating service directly. It
does not need to know which service owns the aggregate or where it runs.

## The executor's view of the aggregate

When a service call succeeds it returns the effect that was applied — the
concrete lattice value the mutating service committed. This is not a
confirmation receipt; it is structured data the executor can reason about.

The executor accumulates these returned effects into a local view: a lattice
value built by unifying each effect as it arrives. This view is not the
aggregate state. It is a partial picture constructed entirely from what the
tasks in the current execution have produced. The two may differ: the actual
aggregate may hold state from prior sessions, lifecycle events, or other
processes that ran concurrently. The view holds only what this execution has
witnessed.

```
-- after VerifyPassword succeeds, service returns:
effect: { factors: ["password"], passwordLastUsed: "2026-06-24T09:12:00Z" }

-- executor view:
view ← { factors: ["password"], passwordLastUsed: "2026-06-24T09:12:00Z" }

-- after VerifyTOTP succeeds:
effect: { factors: ["password", "totp"] }

view ← view & { factors: ["password", "totp"] }
     = { factors: ["password", "totp"], passwordLastUsed: "2026-06-24T09:12:00Z" }
```

This view serves one purpose: keeping the planner's input current without
depending entirely on the query engine.

**Plan pruning.** The planner is given the aggregate state obtained from the
query engine. But the view may be ahead of what the query engine has
propagated — read replicas can lag behind committed writes. By passing the
conjunction of the queried state and the local view to the planner, the
executor ensures the plan reflects the most recent known progress, not a
stale replica snapshot.

```
tree ← plan(queryState & view, goal, registry)
```

If the view already shows that a factor is present, the planner excludes tasks
that would add it redundantly. The frontier is pruned to what is genuinely
still needed.

Importantly, the view is not a side-channel for passing data between tasks.
A value committed to the aggregate by one task and needed by the next is
expressed as a precondition — the downstream service reads it from the
aggregate directly, not from the executor. Routing aggregate state through the
executor would violate the trust boundary: the executor has no business
inspecting a `credentialRef` or any other domain value just because it
happened to pass through its execution chain. It sees effects in the shape
tasks declared them, uses that shape to prune the plan, and nothing more.

**Need-to-know structure.** The view contains only what task effects have
explicitly returned — nothing more. A task that validates a TOTP code returns
`{ factors: [..., "totp"] }`; it does not expose the code itself, the seed, or
any internal state of the authenticator service. The executor sees what is
needed to check progress. It does not see what is needed to do the work. That
distinction is structural: it follows from tasks declaring their effects
precisely, not from access control rules layered on top.

As a result, the executor's knowledge of the aggregate is always bounded and
always purposeful. It accumulates exactly the state that the chain of tasks has
produced for it, in the shape those tasks declared, and uses it to drive the
plan forward — no more.

When the plan requires satisfying a binding condition, the executor does not
hand off to a different system. It fires a nested execution: a new call to the
execution loop, with a new goal (the binding condition), a new aggregate
identifier (the bound aggregate), and a new task registry (the tasks available
for that aggregate type).

```
-- outer loop: session aggregate, goal = full auth + profile binding
task BindUserProfile succeeds → effect: { profileBinding: "up_alice" }

-- executor fires nested execution:
execute(
  aggregate: UserProfile("up_alice"),
  goal:      { verified: true },            -- derived from binding condition
  registry:  userProfileTasks
)

-- nested loop runs to completion
-- outer loop resumes: binding condition now satisfied
-- planner recomputes; session aggregate plan continues
```

The nested execution follows the same loop. It may itself trigger further
nested executions if the bound aggregate has its own binding conditions. The
recursion terminates when every binding condition is satisfied and every
aggregate in the chain has reached its goal.

The executor maintains a call stack of active executions. The depth of the
stack corresponds to the depth of the binding chain. Each frame holds its own
aggregate identifier, goal, and current position in the plan. Frames are
independent: a failure in a nested execution surfaces up to the calling frame,
which applies its own retry and re-planning logic.

```
execution stack:

  frame 0: session "s_01HXYZ"
    goal: { factors: [...], profileBinding: bound(UserProfile) }
    └─ frame 1: profile "up_alice"
         goal: { verified: true }
         └─ (running VerifyEmailAddress)
```

## Completion

Execution completes when the outer aggregate satisfies the goal. At that point
the executor returns the final aggregate state to the caller — a resource
server, an application, a gateway. The caller does not see the plan, the
subtree, or the steps that were taken. It receives the state, checks it against
the policy it cares about, and proceeds.

```
result ← execute(session, goal, registry)

-- caller:
if result & resourcePolicy ≠ ⊥ and result satisfies resourcePolicy:
  grant access
else:
  deny
```

The executor does not make access decisions. It drives state toward a goal.
Whether the resulting state is sufficient is the caller's determination, using
the same unification check the planner used at each step.

## What the executor does not do

The executor does not persist plan state. Between iterations of the loop, no
plan-level data is stored. The aggregate is the record of progress; the plan
is re-derived each time.

The executor does not own the interaction surface. It knows input schemas and
selection strategies. The rendering of a password prompt, the choreography of
a WebAuthn ceremony, the layout of a consent dialog — these are the
responsibility of the protocol service and the client. The executor calls the
service; the service handles the user.

The executor does not enforce policy. It drives toward a goal. Whether the
goal was the right one — whether the resource policy was correctly specified,
whether the calling application is entitled to request this level of
authentication — is outside its scope. Those are questions for the components
that set the goal.
