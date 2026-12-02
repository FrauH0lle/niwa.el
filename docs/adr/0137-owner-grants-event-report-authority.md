# Only the owner grants standing event report authority

Status: accepted.

## Decision

An unattended event report runs only under a mandate approved on a workspace
Schedule card. Trusted host code can claim a thread and start a run from that
standing approval, but neither a model nor an event can create or widen a
mandate. Full Access and the automatic permission reviewer do not settle the
card. As with [timed workspace schedules](0135-wake-sessions-through-schedules.md),
granting standing authority is a separate decision from executing an invocation.

The gateway publishes evidence. The dispatcher checks the stored mandate against
forge instance, repository, event kind and stable author ID; comments must also meet the
mention and edit checks to trigger. The first request separates the approved
prompt and code-computed event facts from the untrusted snapshots in `EVENT`
mail. Being delivered as background mail does not make source prose trusted.

Approving an assignment binds the instance name, kind and HTTPS base URL.
An endpoint change pauses the old approval; it does not move its authority or
queued work. Legacy approvals are limited to the built-in GitHub.com instance.

## Rationale

A model coordinator that reads source text cannot safely decide whether that text
deserves new authority: an injected request could influence its own grant.
Instructions alone are not a ceiling either. Code checks the match and launch,
and the host's read policy and process confinement enforce the run's ordinary
tool scope independently of model behavior.

## Consequences

- A **report** mandate does not grant permission to change the source.
  The run cannot lift its read restriction. A separate owner-only exception for
  live Eval or an unconfined call authorizes that invocation, not the next one
  or a wider mandate. Guarded web access, if approved on the assignment, is
  limited to the active root run and checked by the transport at each hop.
- Standing forge writes require separate device-signed authorization for one
  operation. The gateway checks its own publication and operation ledgers;
  neither the reported event text nor the host's write grant supplies consent.
- An uncovered event can surface as a notice. Starting a suggestion is a separate
  owner action, not an unattended run or approval of a standing assignment.
- Only authenticated owners get the notice list or its content-free wake.
  A workspace owner lobby lists that workspace's notices. The separate host
  link lists notices across workspaces and can open lobbies in the restore list.

See [event assignments](../tools.md#event-assignments), the
[read restriction](../permissions.md#restricted-child-processes), and
[lobby notices](../collaboration.md#the-lobby) for the operating contracts.
