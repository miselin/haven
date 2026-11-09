# Explicit allocation contracts

Run the maintained compiler from the repository root:

```sh
(cd src && dune build bin/haven.exe)
src/_build/default/bin/haven.exe --O2 examples/memory/contracts.hv -o /tmp/haven-memory-contracts
/tmp/haven-memory-contracts
```

The program checks real GC cycle collection, RC field ownership with a weak
back-link, move aliases, multi-object leases, failed weak upgrade and a manual
typed allocation array. Allocation failure is checked before every dereference.
The classifier remains a value-only computation and needs no managed allocator.
The cube uses manual `new` with `defer free`; the camera leases a GC framebuffer
across its existing raw renderer calls.

See `docs/language.md` for the implemented restrictions. The runtime is a
non-moving single-mutator collector plus atomic RC; collections, arenas, heap
bridges, custom lifecycle methods and managed enum payloads are deferred.
