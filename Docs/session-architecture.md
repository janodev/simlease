---
type: Architecture Decision
title: Foreground Session Architecture
description: Defines the implemented simlease run lifecycle, ownership invariants, failure semantics, and remaining recovery work.
tags: [architecture, sessions, locking, safety]
timestamp: 2026-07-15T00:00:00Z
status: implemented-v1
implemented: true
---

# User Contract

The safe workflow entry point is:

```bash
simlease run [options] -- <command> [arguments...]
```

`simlease with` is an equivalent alias. A session:

* reuses an available unleased matching simulator by default (preferring an
  already-booted one), or creates a uniquely named disposable simulator when all
  matching simulators are busy or `--fresh` is passed;
* holds a per-UDID kernel lock from acquisition/creation through cleanup;
* waits for Simulator boot readiness before starting the child;
* exports `SIMULATOR_ID`, `SIMULATOR_UDID`, and `SIMLEASE_SESSION_ID`;
* preserves the child's standard input, output, and error streams;
* restores a reused simulator's original name (leaving it warm) or uses checked
  shutdown and deletion for a created disposable simulator before releasing
  ownership; and
* remains independent from every other concurrent run, including runs in the
  same worktree.

# Authority Model

Ownership sources are ordered by strength:

1. A live per-UDID Darwin `flock` is authoritative.
2. Registry session metadata records lifecycle and recovery state.
3. TTL, worktree, agent, label, and simulator name are diagnostic hints.

No metadata condition may displace a live kernel owner. A lockless registered
session is abandoned and must be reconciled (deleting created devices or
restoring reused device names) before its simulator can ever be allocated again.

# Implemented Lifecycle

1. **Acquire or Create** - Under the global registry lock, reconcile abandoned
   and expired leases (refreshing device inventory if any lease was freed),
   resolve the target device type and latest compatible iOS runtime, and either
   lock an available ready (`Booted` or `Shutdown`) matching simulator on that
   runtime (preferring `Booted`) and rename it, or create a uniquely named
   private disposable simulator when none is free or `--fresh` is requested.
2. **Own** - Acquire the per-UDID lock without waiting and persist the session
   in `created` state before renaming a reused simulator or booting a created
   one. On startup failure, restore/delete or retain a `quarantined` recovery
   record if restoration fails.
3. **Boot** - Release the global lock, persist `booting`, execute `boot`, and
   block on `bootstatus <UDID> -b` while retaining the UDID lock.
4. **Run** - Persist `running` and spawn the child via `posix_spawn` with the
   session environment and inherited streams; for reused sessions, also inherit
   the per-UDID kernel lock descriptor into the child so ownership survives
   supervisor `SIGKILL`.
5. **Clean** - Briefly reacquire the global registry lock to persist `cleaning`,
   release it, and either restore a reused simulator's original display name
   (leaving it warm) or perform checked shutdown and deletion for a created
   simulator while the UDID lock remains held. Reacquire the global lock to
   remove the registry record.
6. **Unlock** - Release the UDID lock only after successful cleanup. On cleanup
   failure, persist `quarantined`, report the error, and retain ownership until
   the supervisor ends.

The registry has no completed row: successful cleanup removes the record.

# Safety Invariants

| ID | Implemented invariant |
|---|---|
| S1 | Every `run` holds an exclusive per-UDID kernel lock on either an available matching ready simulator on the latest compatible iOS runtime (default) or a newly created disposable simulator (when busy or `--fresh`); reused devices retain their existing OS/app state and `--fresh` guarantees a wiped disposable device. |
| S2 | The per-UDID lock is acquired before publication, rename/boot, or child launch and remains held through cleanup (and is inherited by the child for reused sessions). |
| S3 | Same-worktree concurrent runs have distinct session IDs and UDIDs. |
| S4 | Lock ownership ends by descriptor close, never by unlinking or age-based stealing. |
| S5 | Allocation-critical `simctl` discovery rejects nonzero status, malformed JSON, unexpected shapes, and missing required identifiers. |
| S6 | The child starts only after checked boot readiness succeeds. |
| S7 | Cleanup or rollback failure retains a quarantined record instead of reporting release success. |
| S8 | GC does not reclaim a lock-held session regardless of TTL or worktree state (including a reused session whose child still holds the inherited lock after supervisor `SIGKILL`). |
| S9 | A lockless registered session is reconciled (created devices deleted; reused devices renamed back to original name) before reuse, never adopted in place. |
| S10 | After creation, all Simulator lifecycle operations use the explicit session UDID; names are presentation hints. |
| S11 | Existing unreadable, corrupt, or unsupported registry data blocks mutation instead of becoming an empty ownership view. |
| S12 | Schema 1 migrates to schema 2 under a brief v1-compatible directory barrier that v2 never steals by age; v2 flock ownership stays on a distinct inode and v1 readers reject schema 2. |

# Kernel Locks

The global registry lock and per-UDID locks are persistent regular files opened
with `O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW`, mode `0600`, and held with
Darwin `flock`. Acquisition uses a monotonic deadline and retries interrupted
system calls. Only `EWOULDBLOCK` and `EAGAIN` mean contention.

Lock files stay in place after release. This prevents split-inode ownership,
where one process retains an old inode while another locks a replacement at the
same path. Close-on-exec keeps `simctl` helpers and disposable-session children
from inheriting lock descriptors. For reused sessions, `posix_spawn` explicitly
passes only the per-UDID lock descriptor into the supervised child via
`posix_spawn_file_actions_addinherit_np` (with `POSIX_SPAWN_CLOEXEC_DEFAULT`),
so kernel ownership remains held until any surviving child exits even if the
supervisor receives `SIGKILL`.

The global lock covers registry transitions, reconciliation, device resolution,
creation, and initial publication. Foreground-session final cleanup releases it
before boot, child work, shutdown, and deletion so independent sessions can
proceed on separate per-device locks. That cleanup uses short global-lock
transactions before and after the checked Simulator commands; a focused test
probes the lock during shutdown. Legacy cleanup and abandoned-session
reconciliation still perform their Simulator commands under the global lock.

# Process and Exit Semantics

The child runs through `/usr/bin/env` with ordinary terminal streams attached.
When it exits normally, its status is returned after successful cleanup. If it
dies from an uncaught signal, the supervisor returns `128 + signal`.

The supervisor installs dispatch signal sources for `SIGINT` and `SIGTERM`,
forwards those signals to the active child, remembers the first forwarded
signal, waits for the child, cleans the simulator, then returns `128 + signal`.
There is currently no grace deadline or forced escalation for a child that
ignores a forwarded signal.

If setup and cleanup both fail, diagnostics retain the setup error and also emit
the cleanup warning. If a child exits nonzero and cleanup then fails, the child
status remains the process result while the cleanup warning and quarantined
registry state preserve the infrastructure failure. Tests cover this precedence.

# Recovery Semantics

| Failure | Implemented response |
|---|---|
| Setup fails before child launch | Skip the child and attempt checked cleanup while the lock remains held. |
| Child exits nonzero | Attempt cleanup and preserve the child status; report any cleanup failure separately and retain quarantine state. |
| Catchable termination | Forward to the child, wait, clean, and return the signal-derived status. |
| Supervisor crash or `SIGKILL` after publication | For a reused simulator, the child inherits the per-UDID kernel lock descriptor, so the simulator stays locked until the surviving child exits; afterward, the next mutating reconciliation restores its original name and removes the lease without deleting the simulator. For a created disposable simulator, kernel ownership drops immediately and the next mutating reconciliation shuts down and deletes it. |
| Existing registry path is unreadable, cannot decode, or uses an unsupported schema | Retain corrupt bytes where applicable and fail closed for lifecycle mutation. |
| Cleanup fails | Persist `quarantined` plus failure detail; exclude the simulator from allocation until reconciliation retries restoration (reused) or deletion (created). |
| TTL expires during a live session | Ignore expiry while its UDID lock is held. |

# Compatibility Boundary

Registry schema 2 fences the foreground-session fields from schema-1 binaries.
The new reader accepts schema 1 and every save writes schema 2. Before the first
v2 mutation, a short migration takes v1's removable-directory barrier at
`~/.simlease/lock`, rereads, and writes the fence. Normal v2 transactions remain
on the distinct persistent `~/.simlease/registry.lock` inode, which a v1 stale
lock cannot unlink. A v1 reader then rejects schema 2. Replace the CLI and menu
app together to avoid repeated compatibility errors.

If the legacy directory does not disappear before the migration deadline, v2
fails closed without unlinking it or changing schema 1. This distinguishes an
unknown live v1 transaction from a path that is merely old.

`claim`, `renew`, and `release` remain cooperative legacy commands. They do not
inherit foreground-session guarantees. Legacy allocation must still exclude
active, quarantined, abandoned, and visibly locked session simulators.

See [current architecture](current-architecture.md) for operational tradeoffs.

# Remaining Design Work

The implemented lifecycle does not yet persist intent before `simctl create`.
Therefore, a crash between creation and registry publication can leave a locked-
name simulator that is safely excluded from allocation but cannot be proven safe
for automatic deletion. A future intent journal or conservative name-to-intent
reconciler must close this window.

The following remain future work:

* a broker or Unix-domain-socket service for reconnectable sessions across
  unrelated invocations;
* bounded signal grace periods and explicit escalation policy;
* reconciliation that retains safe per-UDID authority without holding the global
  lock across legacy or abandoned-session Simulator cleanup;
* per-UDID cancel, forced recovery, and cleanup history beyond the menubar app's
  current error presentation and global-GC retry; and
* stronger recovery testing around persistence failures and real Simulator
  partial-operation boundaries.

Track delivery in [roadmap and decisions](roadmap-and-decisions.md) and evidence
in [testing strategy](testing-strategy.md).
