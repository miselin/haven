# Collections and memory: design decisions

Status: the maintained OCaml compiler implements a restricted explicit-allocation
prototype for objects, growable lists and immutable `str`/`cstr`. The
[programmer reference](language.md#strings) is the executable contract. Maps,
arenas, general escape analysis and user-defined destructor expansion are deferred.

## Agreed collection direction

- **Fixed arrays:** keep existing `T[N]` inline value arrays unchanged.
- **`str`:** immutable, length-bearing UTF-32 storage containing valid Unicode
  scalar values. Indexing a scalar is O(1); a scalar is not a grapheme cluster.
  Conversion is needed at external encoding boundaries. This is now the implemented scalar representation.
- **`cstr`:** immutable NUL-terminated bytes with no prescribed encoding. String
  literals default to `str`; an expected `cstr` context can select the C form.
  Contextual literals are implemented. Zero-copy `u8[N]` casts are rejected;
  lifetime, terminator and mutable-alias proofs remain deferred.
- **Lists:** contiguous growable storage, explicit raw/RC/GC owners and no SBO.
  Copies share mutable identity; explicit owner constructors shallow-clone into
  a selected personality. `append`/`reserve`/`set`, value indexing and checked
  `get_or` are implemented. Failure preserves existing storage/contents.
- **Dictionary maps:** hash-based, with native hashable core key types rather
  than structs/user-defined types. No traits mechanism is part of this choice.
  The exact key whitelist and equality/hash rules remain open, including float
  NaNs and signed zero, and `cstr` content versus identity semantics.
- **Representation boundaries:** list/map layouts and algorithms are opaque and
  owned by the runtime. There is no implicit or direct conversion to another
  representation; access or export uses explicit runtime operations with a
  defined contract. A map is not a C-compatible contiguous pointer to entries.
- **Runtime dependency:** arrays and static literals need no runtime memory
  machinery. Dynamic operations link the helpers they use; they do not require
  every program to link an unused collection runtime.

Storage and reclamation remain separate from the existing `iter`, `map` and
`fold` expression roles. Choosing a collection does not by itself define its
traversal, transformation or dictionary key-rewriting semantics.

## Lifetime goal

The intended safety goal is to prevent returning or stashing references to
expired local backing storage. An escaping value must carry its own copied
payload, transfer a genuine owner, or refer to storage explicitly persisted for
its required lifetime. The mechanisms and enforcement are still open.

Returning a fixed inline array by value can safely copy/move its inline payload
into the caller's value. Copying or moving a pointer/length descriptor only
transfers metadata: it does not extend the backing object's lifetime. Pointer
or handle elements inside an inline array likewise retain their own lifetime
requirements. These distinctions must also hold when stashing a value in a
longer-lived owner or exporting a pointer to C.

Today's raw pointers do not implement this rejection rule. The earlier native
probe accepted a descriptor pointing into a callee's local array; its dangling
function was compiled and IR-inspected, never called.

## Memory personalities to explore

These are candidate program needs, not a selected GC, arena API or syntax:

- Ordinary programs: a typical Go-like garbage-collected personality.
- Graphics: frame/epoch reclamation.
- Intensive work: preallocated arenas.

For each, distinguish **placement/allocation** (where storage comes from),
**ownership/reclamation** (who keeps it alive and when it can be released), and
**access discipline** (which aliases may read or mutate it). An allocator choice
alone does not make a borrowed view safe. Placement and transfer should be
understandable; avoid silently adopting Go-style escape-dependent placement.

Frame age alone is not evidence that storage is reclaimable. Completion and
liveness matter, including asynchronous GPU work that may still hold resources.
The contracts for reset, release and outstanding borrows must account for this
before a frame/epoch personality can promise safety.

## Next questions

1. What lifetime, aliasing and reclamation contracts does each personality offer,
   and which guarantees are checked at compile time versus runtime?
2. How are personalities selected, and how much placement/reset control is
   exposed in syntax or explicit operations without surprising hidden behavior?
3. How do owners and borrows cross personalities? When is transfer valid, when
   does promotion/copy allocate, and who handles failure and reclamation?
4. What proves that an arena/epoch may reset, including outstanding C pointers
   and asynchronous GPU work, and how are escaping stack-backed views rejected?
5. After those contracts are settled, what literal/conversion and native-key
   equality rules complete `str`, `cstr`, list and map semantics?

## Explicit allocation prototype

The maintained compiler now implements `gc new T`, `rc new T`, `new T`, `free`,
initialized `new (value)` / `gc new (value)` / `rc new (value)` and constructor `rc new T(args)` forms,
constant-count typed allocation arrays, qualified pointer types, strong handle
copies/arguments/returns, `move`, scoped `with` / `unsafe with`, and `weak rc T*`
with `downgrade` and `upgrade`. See [the implemented contract](language.md#explicit-allocation-and-managed-pointers)
for exact supported forms and diagnostics.

GC values are stable, opaque handles; payloads are movable by contract. Scoped
leases and implicit dereference guards retain owners and pin exposed payloads.
The production collector remains nonmoving mark-and-sweep; a test-only relocation
hook moves unpinned payloads to validate handle copies, heap edges and leases. Active handles are external
roots; same-heap GC fields are typed tracing edges, so unrooted cycles collect.
It is single-mutator, synchronous and threshold-triggered, with explicit
`gc_collect()`. RC strong and weak counts are atomic; strong field drops and weak
control-block lifetime are implemented. This does not provide synchronized
payload mutation, production moving collection, pause guarantees or a complete memory-safety proof.

This prototype deliberately rejects mixed managed heaps, managed globals and
foreign managed signatures, managed enum payloads, GC/manual lifecycle
methods, dynamic-index moves and managed-binding shadowing. New raw allocations
cannot contain managed fields. Unknown C retention remains the programmer's
proof obligation inside `unsafe with`; obvious scoped raw escapes remain errors.
Zero initialization is the default. `new` returns `nil` on allocation failure;
`new!` uses an allocation-free fixed diagnostic and aborts after partial allocator
and acquired-argument cleanup. This policy is independent of raw/GC/RC lifetime.
Abort does not unwind user defers. Nil dereference aborts before the RHS. Managed
destinations are retained/pinned before index/RHS evaluation, so source removal,
rebind, move, collection or relocation cannot destroy/redirect an in-flight write.
Nonescape summaries for native calls remain a separate deferred task. RC supports recursive
member initialization and destructor hooks; GC finalizers remain deferred.
Former box syntax and lowering have been removed; see the reference migration guide.

`with new` is not selected. Manual cleanup remains `defer free object`.
`arena<ref> new T`, production moving collection, heap bridges and maps remain
deferred. Current list and text headers/backing independently maintain lifetime
and pins. Tests move either GC allocation independently and exercise failure
before publication. Raw aliases remain manual; this does not claim general
escape analysis or complete safety for arbitrary C retention.
