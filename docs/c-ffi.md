# C interoperability

The maintained OCaml compiler expands `cimport "header.h";` using Clang's
JSON AST and target integer widths. It does not link the corresponding C
library automatically: supply its object files or linker flags when building
the executable.

## Tested building blocks

- C scalar integers and `float` (32-bit), including integer typedefs.
  Narrow integers use the target's extension convention on declarations,
  definitions, and direct/indirect calls: Apple AArch64 and x86 SysV extend
  at the call boundary; Linux AArch64 leaves extension to the callee.
- Raw pointers, nested pointers, and pointer-to-pointer output parameters.
- `char *` / `const char *` as `cstr`. Signed and unsigned character buffers
  retain their `i8*` / `u8*` types; a byte buffer is not necessarily a string.
- C function-pointer typedefs and callbacks with scalar signatures.
- Variadic calls with default promotions: narrow integers become C `int`,
  and Haven `float` becomes C `double` in the variadic tail only. This does
  not make an explicitly declared `double` parameter supported.

The `ffi` regression suite links generated Haven objects against actual C
harnesses and runs at `Os`, `O0`, `O1`, `O2`, and `O3`. It checks signed and
unsigned variadic values, floating promotion, output parameters, byte buffers,
callbacks, and narrow scalar returns in both directions. Run it without the slower ownership/native suites:

```sh
cd src
dune exec test/test_src_ml.exe -- ffi imports
```

With no suite arguments, the test executable still runs every suite, as does
`dune runtest`.

## Representation limits

`double` and `long double` are not Haven's 32-bit `float`. Declarations using
those types are omitted rather than silently emitted with an incompatible
signature. Use a small C wrapper accepting/returning `float`, with the explicit
precision conversion in the wrapper, when that precision is adequate.

Unions, bitfields, flexible-array members, and explicitly packed/aligned
records cannot be represented as ordinary Haven structs. They remain opaque:
pointer-taking APIs can be imported, but by-value APIs and field access are
unavailable. Use C accessor functions or a wrapper instead. The same applies
to records containing unsupported field types.

Ordinary C records can be used through pointers. Functions and callbacks
passing or returning records by value are omitted: these require target-specific
ABI coercions, not LLVM's ordinary aggregate types. For example, Apple AArch64
passes a pair of C `int` fields in one 64-bit register. Use pointer-based wrapper
functions until this ABI lowering is implemented. Manually declaring a foreign function
does not verify that its signature matches the C declaration.

`cimport` is not a complete C binding generator. C++ ABI, arbitrary calling
conventions, and compiler-specific vector types are not supported. Missing
names can mean a declaration was deliberately omitted, including dependencies
of an unsupported type. `HAVEN_CIMPORT_DEBUG=1` prints the generated Haven
binding source to help diagnose that boundary.

Raw pointers do not transfer ownership. C must not retain a pointer into a
managed allocation beyond its explicit lease; use the `unsafe with` rules in
[collections and memory](collections-and-memory.md) when crossing that boundary.
