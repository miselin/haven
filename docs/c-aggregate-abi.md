# C aggregate ABI lowering

## Implemented boundary: Apple AArch64 Pair32

The first by-value record class is intentionally exact:

```c
typedef struct { int x; unsigned int y; } Pair32;
```

Two **direct, unqualified** 32-bit integer fields, ordinary layout, size eight
bytes, alignment four bytes. Either signedness is allowed. Clang's target macros
and LLVM's native target must both identify Apple AArch64 before `cimport`
admits this class. The compiler also verifies the LLVM layout size/alignment.

Field typedefs are deliberately excluded for now. The importer's general
alias handling can lose alignment and compiler-vector information;
a supposedly integer alias is not adequate proof of the C representation.
Verified enum storage does not admit enum fields to this aggregate class.
Record-name aliases such as the `Pair32` typedef above are supported.
Packed/aligned records, bitfields, vectors, nested aggregates, other field
counts, and other targets remain guarded. Pointer-based wrappers remain the
portable route.

### One canonical physical signature

Logical Haven types and in-memory records remain unchanged. Every regular
function boundary for this shape uses physical `i64` parameters/returns:

- declarations and definitions;
- direct calls and function-pointer calls;
- C-to-Haven callbacks and Haven-to-C callbacks;
- constructor arguments and variadic tails;
- explicit and implicit returns.

This is a universal rule for the supported shape, including internal Haven
functions. Import-only rewriting would be unsound because a function pointer
can lose its declaration provenance. LLVM intrinsic signatures are untouched.

Pack/unpack uses an aligned eight-byte temporary. The exact shape has no
padding, and the physical value has the same size, so this does not overread
a shorter allocation. Broadening the rule to “small structs” is not safe.

**Rebuild all dependent Haven object files.** Pair32 interfaces produced by
older compilers used raw LLVM aggregate signatures and are not binary-compatible
with this corrected rule.

## Validation

```sh
cd src
dune exec test/test_src_ml.exe -- pair-abi ffi
```

The native C harness runs at `Os`, `O0`, `O1`, `O2`, and `O3`. It exercises
arguments and returns in both C directions, callbacks in both directions,
ordinary Haven internal and indirect calls, arguments after eight fixed integer
arguments (forcing stack transport), variadic arguments, and constructor
arguments. Signed negative and high-bit unsigned field values check the entire
64-bit payload. IR checks require the physical `i64` signature. Separate import
negatives cover packed/aligned, typedef-hidden alignment, enums, compiler
vectors, floating/mixed fields, nesting, and other sizes.

Executable validation currently covers macOS Apple Silicon. The tests assert
that Linux AArch64 and both x86-64 targets remain disabled; an observed matching
signature alone is not authorization to enable a target.

## Evidence for the remaining work

With Apple Clang 21.0.0, compiling these definitions using
`clang -target TARGET -S -emit-llvm -O0 probe.c -o -` shows why one generic LLVM
struct signature is insufficient:

```c
typedef struct { int x, y; } Pair;
typedef struct { double x, y; } Hfa;
typedef struct { double x; int y; } Mixed;
typedef struct { long long x, y, z; } Large;
Pair pair(Pair p) { return p; }
Hfa hfa(Hfa p) { return p; }
Mixed mixed(Mixed p) { return p; }
Large large(Large p) { return p; }
```

| Shape | Apple AArch64 | x86-64 Darwin / Linux |
|---|---|---|
| Pair | `i64 (i64)` | `i64 (i64)` |
| Hfa | record return, `[2 x double]` argument | `{double,double}` return, two scalar arguments |
| Mixed | `[2 x i64]` return/argument | `{double,i32}` return, split scalar arguments |
| Large | hidden `sret` pointer plus indirect argument | hidden `sret` pointer plus `byval` argument |

Linux AArch64 shares several shapes but also emits an `alignstack(8)` attribute
on the Hfa argument. These cross-target IR observations are not execution tests
on those targets.

### Next architecture step

Before expanding, replace the single-value shape rule with an explicit ABI
plan describing logical arguments, physical pieces, hidden return parameters,
coercion offsets, alignment, and attributes. Both call emission and function
entry/exit must consume the same plan, including callbacks and lifecycle calls.
Use authoritative source layouts rather than reconstructing C layout from
lossy imported aliases. Add native differential C harnesses per target and
shape, including register exhaustion, padding, nested records, and HFA rules.
Until that machinery is in place, unsupported imports stay omitted rather
than receiving guessed signatures.
