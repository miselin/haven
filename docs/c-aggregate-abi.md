# C aggregate ABI lowering

## Implemented boundary: Apple AArch64 integer and graphics records

The by-value record classes are intentionally exact:

```c
typedef struct { int x; unsigned int y; } Pair32;
typedef struct { long location; long length; } Int64Pair;
typedef struct { double x; double y; } DoublePair;
typedef struct { DoublePair origin; DoublePair size; } Rect;
typedef struct { double x, y, width, height; } DoubleQuad;
typedef struct { double a, b, c, d, tx, ty; } Transform;
```

Pair32 has two **direct, unqualified** 32-bit integer fields, ordinary layout,
size eight bytes, alignment four bytes. Either signedness is allowed.
Int64Pair has two unqualified 64-bit integer fields, ordinary layout, size
sixteen bytes, alignment eight bytes. Either signedness is allowed, including
mixed signed/unsigned fields. This covers the SDK's `CFRange`.
DoublePair has two unqualified binary64 fields, ordinary layout, size sixteen
bytes, alignment eight bytes. Clang's target macros and LLVM's native target
must both identify Apple AArch64 before `cimport` admits these classes. The
compiler also verifies the LLVM layout size/alignment.

Rect has two ordinary, directly named DoublePair records, giving four doubles
in 32 bytes with eight-byte alignment. This covers the SDK's `CGRect`, whose
fields are `CGPoint` and `CGSize`. A `size` record field is accepted
contextually, without making `size` an ordinary identifier.

DoubleQuad has four ordinary binary64 fields in 32 bytes with eight-byte
alignment, covering Cairo's `cairo_rectangle_t`. Transform has six ordinary
binary64 fields in 48 bytes with eight-byte alignment, covering CoreGraphics
`CGAffineTransform`. It exceeds the four-element HFA limit, so arguments are
passed as pointers to private copies and results use a hidden `sret` pointer.

32-bit integer field typedefs remain excluded. Double and 64-bit integer field
typedefs require an unmodified Clang type-node chain ending at the corresponding
builtin scalar, including every redeclaration of each referenced typedef. This admits the SDK's `CGFloat`, and
therefore `CGPoint`, `CGSize`, and `CGVector`, as well as `CFIndex` in `CFRange`.
Qualified, attributed, vector, and tag-conflicting aliases do not prove these
classes. The importer's general alias
handling can lose alignment and compiler-vector information; desugared type
spelling alone is insufficient. Verified enum storage does not admit enum
fields to these classes. Unmodified record-name aliases are supported.
Packed/aligned records, bitfields, vectors, other nested shapes, other field
counts, and other targets remain guarded. Both levels of the nested shape must
be ordinary records; modified record-name typedefs are excluded. Pointer-based
wrappers remain the portable route.

### One canonical ABI plan

Logical Haven types and in-memory records remain unchanged. A shared plan
selects separate physical argument and result types:

| Class | Argument | Result |
|---|---|---|
| Pair32 | `i64` | `i64` |
| Int64Pair | `[2 x i64]` | `[2 x i64]` |
| DoublePair | `[2 x double]` | ordinary two-double record |
| Rect | `[4 x double]` | ordinary nested record |
| DoubleQuad | `[4 x double]` | ordinary four-double record |
| Transform | pointer to private copy | hidden `sret([6 x double])` pointer, `void` result |

Every regular function boundary consumes this plan:

- declarations and definitions;
- direct calls and function-pointer calls;
- C-to-Haven callbacks and Haven-to-C callbacks;
- constructor arguments and variadic tails;
- explicit and implicit returns.

This is a universal rule for the supported shapes, including internal Haven
functions. Import-only rewriting would be unsound because a function pointer
can lose its declaration provenance. LLVM intrinsic signatures are untouched.

Pack/unpack uses a temporary with the physical type's alignment. The direct
shapes have no padding and equal logical/physical sizes, so this does not
overread a shorter allocation. Identity results need no conversion.
Indirect parameters are loaded into local logical storage at entry. The hidden
result pointer precedes ordinary LLVM parameters and carries `sret` and
8-byte alignment attributes on declarations and direct/indirect calls. Narrow
integer parameter attributes account for this extra parameter. The `sret`
attribute tells AArch64 to use its dedicated result register, leaving ordinary
argument registers available. Broadening the rule to “small structs” is not safe.

**Rebuild all dependent Haven object files.** Older compilers used raw LLVM
aggregate signatures for Pair32, two-64-bit-integer records, two-double Haven
records, nested pair records, and flat four- or six-double records. Their
interfaces are not binary-compatible with the corrected rules.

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
64-bit payload. The CoreGraphics harness imports actual SDK geometry records
and links the framework's `CGPointEqualToPoint` function. It exercises all three
geometry types, calls/returns and callbacks in both directions, internal and
indirect calls, constructors, variadic tails, and a two-double argument after
seven floating arguments followed by another scalar. This forces the entire
HFA onto the stack rather than splitting it across register and stack. Exact
negative-zero and quiet-NaN payloads check bit preservation.
The CGRect harness checks the SDK's actual nested record layout and uses
`CGRectContainsPoint`. It also checks calls/returns and callbacks in both
directions, an argument that spills after five floating arguments, variadic
tails, constructor arguments, and exact negative-zero/NaN payloads.

The CoreFoundation harness imports the actual SDK `CFRange` and calls
`CFStringFind` (record result) and `CFStringCompareWithOptions` (record argument).
It checks callbacks in both directions, internal/indirect and constructor calls,
variadic tails, and a record after seven integer arguments followed by another
integer. Values beyond 32 bits, negative signed fields, and high-bit unsigned
fields in mixed and unsigned-only records check the complete payload.

The transform harness imports the actual SDK `CGAffineTransform` and calls
`CGAffineTransformMake`, `CGAffineTransformInvert`,
`CGAffineTransformEqualToTransform`, and `CGPointApplyAffineTransform`. It checks
hidden results and indirect arguments through internal calls, callbacks in both
directions, constructors, variadic tails, and arguments after eight integers.
Narrow signed/unsigned arguments after the hidden result test attribute indices,
and negative-zero/NaN payloads check all 48 bytes. C callees modify their argument
copies while the Haven caller's original value remains unchanged.

IR checks require the physical `i64`, `[2 x i64]`, asymmetric HFA signatures,
and typed hidden results with correctly indexed narrow argument attributes.
Separate import negatives cover packed/aligned records, typedef-hidden alignment,
qualified and tag-conflicting scalar aliases, modified record-name aliases,
enums, compiler vectors, float/mixed fields, other nesting, and other sizes.

Executable validation currently covers macOS Apple Silicon. The tests assert
that Linux AArch64 and both x86-64 targets remain disabled; an observed matching
signature alone is not authorization to enable a target.

## Evidence for the remaining work

With Apple Clang 21.0.0, compiling these definitions using
`clang -target TARGET -S -emit-llvm -O0 probe.c -o -` shows why one generic LLVM
struct signature is insufficient:

```c
typedef struct { int x, y; } Pair;
typedef struct { long location, length; } Int64Pair;
typedef struct { double x, y; } Hfa;
typedef struct { Hfa origin, size; } Rect;
typedef struct { double x; int y; } Mixed;
typedef struct { long long x, y, z; } Large;
Pair pair(Pair p) { return p; }
Int64Pair int64_pair(Int64Pair p) { return p; }
Hfa hfa(Hfa p) { return p; }
Rect rect(Rect r) { return r; }
Mixed mixed(Mixed p) { return p; }
Large large(Large p) { return p; }
```

| Shape | Apple AArch64 | x86-64 Darwin / Linux |
|---|---|---|
| Pair | `i64 (i64)` | `i64 (i64)` |
| Int64Pair | `[2 x i64]` return/argument | `{i64,i64}` return, two scalar arguments |
| Hfa | record return, `[2 x double]` argument | `{double,double}` return, two scalar arguments |
| Rect | record return, `[4 x double]` argument | hidden `sret` result, `byval` pointer argument |
| Mixed | `[2 x i64]` return/argument | `{double,i32}` return, split scalar arguments |
| Large | hidden `sret` pointer plus indirect argument | hidden `sret` pointer plus `byval` argument |

Linux AArch64 shares several shapes but also emits an `alignstack(8)` attribute
on Hfa and Rect arguments. These cross-target IR observations are not execution
tests on those targets.

### Further expansion

The current plans retain one physical LLVM value per logical argument and
support hidden results for the exact six-double class. Shapes requiring split
arguments, padding, or other indirect/attribute rules need a richer plan consumed
by both call emission and function entry/exit, including callbacks and lifecycle
calls.
Use authoritative source layouts rather than reconstructing C layout from
lossy imported aliases, and add native differential C harnesses per target
and shape. Unsupported imports stay omitted rather than receiving guessed
signatures.
