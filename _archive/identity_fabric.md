+++
title = "Identity Fabric"
date = 2026-06-20
draft = true
tags = ["identity", "trellis", "distributed-systems"]

[extra]
series = "trellis"
+++

One of the more recent terms in identity security is the Identity Fabric. This
signals a more holistic, systematic approach to thinking about identity security.
Rather than treating authentication, authorization, and identity management as
separate point solutions, the Identity Fabric frames them as interconnected
capabilities that together form a coherent whole.

Traditional identity stacks tend to grow organically — an SSO provider here, a
legacy directory there, a homegrown MFA solution bolted on later. The Identity
Fabric reframes this as a deliberate architecture: a set of composable services
that can be orchestrated to satisfy any identity use case across an organization.

The core challenge Trellis addresses is exactly this: how do you mutate data
across multiple aggregates that may be owned by different systems in the fabric,
without tightly coupling those systems together? To achieve this, a distributed
command and query system is required.

## CQRS

Command Query Responsibility Segregation is central to the Trellis design. In
short: reads and writes follow separate paths. This separation matters because
the requirements for querying identity state (low latency, read replicas,
denormalized views) are fundamentally different from the requirements for
mutating it (consistency, auditability, ordering guarantees).

In Trellis, commands express intent — "authenticate this user", "elevate this
session", "revoke this credential". Queries return current state — "what is the
authentication level of this session?", "what factors has this user completed?".
Because these paths are separate, each can be optimized independently and
federated across the systems that own the underlying data.

## Event Sourcing

Tying CQRS together with the distributed nature of the Identity Fabric is event
sourcing. Rather than storing current state directly, Trellis stores the sequence
of events that produced it. This gives a few key properties:

- **Auditability**: every change to identity state is recorded with full context.
- **Replayability**: any system in the fabric can reconstruct a consistent view of session state by consuming the event log.
- **Decoupling**: producing systems emit events; consuming systems react to them. Neither needs direct knowledge of the other.

This is what allows Trellis to span system boundaries without requiring a single
authoritative identity store.
