+++
title = "Trellis - Progressive Authentication"
date = 2026-06-20
draft = true
tags = ["trellis", "authentication", "identity"]

[extra]
series = "trellis"
+++

In most identity systems, authentication is a gate. You jump through the required
hoops and receive an artefact — a token, a cookie, a session — that proves you
cleared the bar. Before that point you are unauthenticated; after it you are
authenticated. The line is sharp and the system treats nothing before it as
meaningful.

But this framing is an oversimplification. Authentication was never really
binary.

## Sessions from the start

Trellis does away with the pre/post-authentication split entirely. Every
interaction starts a session. A brand-new session knows nothing about the user —
it is at the least constrained point on the lattice — but it is a real session
with an identity, a state, and a history.

As the user provides evidence — a password, a passkey, a TOTP code, an email
link — the session accumulates that state. Each step moves it toward a more
constrained, more trustworthy position on the lattice. There is no threshold
event where "unauthenticated" flips to "authenticated". There is only a session
making progress.

This is progressive authentication, analogous to progressive profiling in
marketing: rather than demanding everything upfront, you collect what you need
when you need it.

## Step-up authentication

Because authentication is continuous state rather than a one-time gate, step-up
becomes natural. A user may have authenticated enough to browse, but not enough
to initiate a wire transfer. When they attempt the sensitive action, Trellis
computes the gap between their current session state and the requirement, and
orchestrates exactly the steps needed to close it — no more, no less.

This avoids a common friction trap: forcing users to re-authenticate from scratch
when they already hold partial evidence that is still valid. Trellis treats
existing session state as an asset to build on, not a state to discard.

## Reducing friction

One of the clearest wins of progressive authentication is the elimination of
unnecessary steps. Traditional flows tend to be static — the same factors
required every time, regardless of context. With Trellis, a returning user on a
trusted device with a recent passkey assertion may need nothing further. A new
device, an unusual location, or a sensitive target resource can each raise the
requirement dynamically.

The session carries the evidence it has. The resource policy states what it
needs. The orchestration layer finds the shortest path between the two. Users
only see friction when it is genuinely warranted.
