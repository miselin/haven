# C interoperability

The maintained OCaml compiler expands `cimport "header.h";` using Clang's
JSON AST and target integer widths. It does not link the corresponding C
library automatically: supply its object files or linker flags when building
the executable.

## Tested building blocks

- C scalar integers, `float` (32-bit), and `f64` (C `double`, 64-bit), including typedefs.
  Narrow integers use the target's extension convention on declarations,
  definitions, and direct/indirect calls: Apple AArch64 and x86 SysV extend
  at the call boundary; Linux AArch64 leaves extension to the callee.
- Raw pointers, nested pointers, and pointer-to-pointer output parameters.
  Pointer typedefs support arrow field access, including alias chains.
- Fixed-array typedefs and multidimensional arrays, including nested indexing
  through array and pointer aliases such as FFTW's `fftw_complex` (`double[2]`).
  C row-major index order is preserved. Haven's array suffixes build from the
  inside out, so C `double[3][4]` imports as `f64[4][3]` and is still indexed
  as `matrix[row][column]`. Rebuild objects using multidimensional C arrays:
  earlier compilers reversed the dimensions and used incorrect row strides.
- Pointers to fixed arrays in record fields, parameters, and typedefs, including
  multidimensional pointees. C `double (*)[4]` imports as `f64[4]*`, preserving
  its four-double row stride rather than treating it as an array of pointers.
  Pointer typedefs can also be returned by functions. Pointers to incomplete
  arrays and more complex grouped declarators remain unsupported.
- `char *` / `const char *` as `cstr`. Signed and unsigned character buffers
  retain their `i8*` / `u8*` types; a byte buffer is not necessarily a string.
- C function-pointer typedefs and callbacks with scalar signatures.
  Function parameter names may use Haven keywords without affecting imports.
- External C globals. Top-level `const` objects import as immutable `data`,
  including qualified typedefs, arrays, and constant pointer objects. Other
  globals import as mutable `state`; `const char *` is a mutable pointer,
  while `char *const` is an immutable pointer.
- Header-local `static const` integer tables, including TurboJPEG's pixel-size
  and channel-offset arrays. These become private immutable copies, so separately
  compiled Haven objects can import the same header without symbol collisions.
  Supported tables have a direct, one-dimensional builtin integer element type
  and a full initializer of representable integer literals, optionally signed
  or parenthesized. Clang resolves fully specified designated initializers into
  element order. Typedef element/array types, partial initializers, arithmetic
  expressions, wrapping conversions, layout attributes, and thread-local tables
  remain omitted, as do other static objects.
- Complete C enums whose backing integer and ordinary layout Clang can verify,
  including narrow fixed-base enums, signed/unsigned 64-bit values, aliases,
  and implicit enumerators. Standalone anonymous enums also export their
  integer constants, including the operation, algorithm, and option constants
  in macOS CommonCrypto headers. They expose no enum storage type.
- Object-like integer constant macros, including literals, macro references,
  and integer expressions using enum constants, C casts, and `sizeof` with
  builtin type names, header typedefs, or declared struct/union tags. Clang
  determines their values and target integer types, preserving signedness and
  values through 64 bits.
  This includes macOS
  `CLOCKS_PER_SEC`, `CLOCK_MONOTONIC`, `CLOCK_REALTIME`, and `INADDR_LOOPBACK`.
  Private enumerators can back public macros without being exported themselves.
  Exact self-aliases such as `#define XML_STATUS_ERROR XML_STATUS_ERROR` also
  import when the name is a declared enumerator. Direct object-like ASCII string
  literals import as `cstr` constants, including SQLite's `SQLITE_VERSION` and
  `SQLITE_SOURCE_ID`. Clang interprets escapes and joins adjacent ordinary
  literals, preserving control bytes. String aliases, expressions, prefixed
  literals, invalid escapes, embedded NULs, and non-ASCII bytes remain omitted.
  Direct finite floating-point literals also import,
  including `math.h`'s `M_PI` and `M_E`. Clang determines their rounded values:
  `f`/`F` suffixes retain `float`, unsuffixed literals use `f64`, and `l`/`L`
  suffixes require the verified binary64 `long double` target described below.
  Decimal and hexadecimal floating literals are supported, including exponents
  and signed zero. Floating aliases, expressions, non-finite values, character
  macros, and pointer macros remain omitted. Imported constants are immutable.
  Tagged record sizes include opaque unions and bitfield records without
  enabling their field access or by-value ABI. For example, macOS
  `netinet/tcp.h`'s `TCP_MAXOLEN` imports despite using `sizeof(struct tcphdr)`.
  Incomplete record sizes remain omitted. Numeric function-like expansion is
  supported inside object-like constants, including the integer-suffix token
  pasting used by `INTMAX_C` and `UINTMAX_C` in standard integer limits. Pasting
  calls require raw numeric arguments; macro-name arguments are conservatively omitted.
  Function-like macros themselves are not Haven functions. Stringizing, general
  identifier pasting, variadic macros, and context-dependent builtins such as
  `__LINE__` stay excluded.
- Variadic calls with default promotions: narrow integers become C `int`,
  and Haven `float` becomes C `double` in the variadic tail only. Promotion
  leaves an existing `f64` unchanged. Explicit C `double` parameters and
  returns use Haven `f64`.

Pointer arguments and assignments require exact pointee types, including
integer width and signedness. Callback arguments, assignments, and casts
require the complete signature to match: parameter and return types, arity,
and variadic status. Scalar numeric conversions do not adapt pointer contents
or callback signatures. Use an adapter function with the required signature
and explicit scalar conversions inside it. Explicit raw-pointer casts remain
available; casts between incompatible function signatures are rejected.
Annotate storage passed by reference: use `let mut i32 count = 0;` for a C
`int*` parameter. An inferred integer binding may have a different width.

Pointee qualifiers are not represented in Haven's raw-pointer types. Taking
`ref` or casting a pointer does not grant permission to modify C-owned const
storage. Volatile-qualified global objects are omitted because Haven does not
emit volatile accesses. Records containing const- or volatile-qualified field
objects also remain opaque, including qualified typedefs, array elements, and
constant or volatile pointer objects. Their pointer APIs remain available, but
field access and dependent by-value APIs are omitted. This does not apply to a
mutable pointer field merely pointing at qualified storage: pointee qualifiers
still have the raw-pointer limitation above. Use C accessor functions for
qualified storage.

The `ffi` regression suite links generated Haven objects against actual C
harnesses and runs at `Os`, `O0`, `O1`, `O2`, and `O3`. It checks signed and
unsigned variadic values, floating promotion, output parameters, byte buffers,
callbacks, narrow scalar returns in both directions, double precision,
external globals, private header tables across multiple object files,
integer and floating macro types and values, string macro
bytes, unsigned conversion boundaries, and NaN/signed-zero behavior. Run it
without the slower ownership/native suites:

```sh
cd src
dune exec test/test_src_ml.exe -- ffi imports
```

With no suite arguments, the test executable still runs every suite, as does
`dune runtest`.

## Representation limits

C `double` maps to `f64`, including callbacks, pointer buffers, and ordinary
record fields. On Apple AArch64, C `long double` also maps to `f64` after Clang
verifies matching binary64 size, alignment, precision, and exponent range.
This includes typedefs, callbacks in both directions, globals, arrays, and
variadic arguments. It adds no precision beyond `double` on this target.
For example, `sqrtl` from `math.h` accepts and returns `f64` on Apple Silicon.

On other targets, `long double` remains unsupported; declarations using it
are omitted rather than guessed. Linux AArch64 commonly uses binary128 and
x86-64 commonly uses an 80-bit value in 16-byte storage. Use an explicit C
wrapper converting to/from `double` when that precision is adequate.

C enums import as aliases of their compatible native 8-, 16-, 32-, or 64-bit
integer type after Clang verifies matching size and alignment. This applies to
scalar calls, callbacks, and fields in ordinary pointer-accessed records.
Enumerator constants retain their C integer types; a small positive enum may
have unsigned storage while its constants are signed `int`. Cast a constant
to the imported enum type when Haven's binary signedness rules require it.

Packed, specially aligned, mode-modified, incomplete, Boolean-backed, and
unsupported-width enums remain opaque. Conflicting C tag/typedef names also
remain opaque. Their pointer APIs can be imported, while scalar APIs
and dependent record layouts are omitted. Clang enum-overflow diagnostics are
import errors rather than guessed or wrapped values. Use C wrappers exposing
explicit integer types for these cases.

Rebuild objects exposing C enum types: earlier compilers assumed signed C
`int`, which can have a different physical ABI and record layout. Enum fields
remain excluded from the integer aggregate-by-value classes below.

Unions, bitfields, flexible-array members, and explicitly packed/aligned
records cannot be represented as ordinary Haven structs. They remain opaque:
pointer-taking APIs can be imported, but by-value APIs and field access are
unavailable. Use C accessor functions or a wrapper instead. The same applies
to records containing unsupported field types.

Ordinary C records can be used through pointers. Fields named `size`, `state`,
`map`, or `data` are accessible even though these words are reserved elsewhere
in Haven. This includes zlib's `z_stream`, Potrace's bitmap and curve records,
and FreeType's face and glyph records. On Apple AArch64, these exact classes
also support by-value parameters and returns:

- **Pair32:** two direct 32-bit unqualified C integer fields, with ordinary
  8-byte size and 4-byte alignment. Signed and unsigned fields may be mixed.
- **Int64Pair:** two unqualified 64-bit C integer fields, with ordinary
  16-byte size and 8-byte alignment. Signed and unsigned fields may be mixed.
  Plain integer typedef chains verified from Clang's type nodes are supported,
  including `CFIndex`. CoreFoundation `CFRange` therefore imports by value.
- **DoublePair:** two unqualified binary64 fields, with ordinary 16-byte size
  and 8-byte alignment. Plain-double typedef chains verified from Clang's type
  nodes are supported, including the SDK's `CGFloat`. CoreGraphics `CGPoint`,
  `CGSize`, and `CGVector` therefore import by value.
- **DoubleQuad:** four unqualified binary64 fields, with ordinary 32-byte
  size and 8-byte alignment. This covers Cairo's `cairo_rectangle_t`.
- **Transform:** six unqualified binary64 fields, with ordinary 48-byte size
  and 8-byte alignment. CoreGraphics `CGAffineTransform` imports by value,
  including framework functions returning transforms and taking transforms.
- **Rect:** two direct DoublePair records, with ordinary 32-byte size and
  8-byte alignment. CoreGraphics `CGRect` imports by value. Its `size` field
  is accessible as a record field even though `size` is also a Haven keyword.

32-bit integer field typedefs, qualified or modified scalar aliases, enum fields,
nested records of other shapes, vectors, special alignment/packing, and all
other shapes remain excluded. Other targets still reject all C aggregate-by-value
imports.

This rule is applied consistently to Haven internal/public functions,
callbacks, lifecycle arguments, and variadic tails, not just direct C calls.
Rebuild all Haven objects using these interfaces: Pair32 now uses a single
64-bit physical value, Int64Pair uses a two-element 64-bit integer array for
arguments and results, and two-double records use an LLVM double-array argument
with an ordinary record result. Nested pair records and flat four-double records
use a four-double array argument and ordinary record result. Six-double records use a private argument
copy passed by pointer and a hidden result pointer, consistently including
callbacks and indirect calls. See
[C aggregate ABI lowering](c-aggregate-abi.md) for evidence, tests, and the
roadmap for broader support. Manually declaring a foreign function
does not verify that its signature matches the C declaration.

`cimport` is not a complete C binding generator. C++ ABI, arbitrary calling
conventions, and compiler-specific vector types are not supported. Missing
names can mean a declaration was deliberately omitted, including dependencies
of an unsupported type. `HAVEN_CIMPORT_DEBUG=1` prints the generated Haven
binding source to help diagnose that boundary.

Raw pointers do not transfer ownership. C must not retain a pointer into a
managed allocation beyond its explicit lease; use the `unsafe with` rules in
[collections and memory](collections-and-memory.md) when crossing that boundary.

## Try a real C library

[`examples/ffi/double_math.hv`](../examples/ffi/double_math.hv) imports the C
math and stdio headers, calls `sqrt(double)`, and prints the difference between
32-bit and 64-bit precision. Build it with `haven examples/ffi/double_math.hv
-o /tmp/double_math` on macOS; add `--Xl -lm` on Linux.

[`examples/ffi/sqlite.hv`](../examples/ffi/sqlite.hv) opens an in-memory SQLite
database, binds an integer and an `f64` to a prepared statement, and iterates
over two result rows containing numbers and text. It uses imported
`SQLITE_OK`, `SQLITE_ROW`, and `SQLITE_DONE` constants and checks both the
returned values and completion status. Install SQLite's development headers
(`sqlite3.h`) and library, then build and run it:

```sh
haven examples/ffi/sqlite.hv --Xl -lsqlite3 -o /tmp/haven-sqlite
/tmp/haven-sqlite
```

Expected output, with exit status zero:

```text
id=7, value=1.25, text scalars=3
id=8, value=2.50, text scalars=4
copied text after finalize: 3 scalars, middle=U+0000
```

SQLite owns the database and prepared statement; Haven holds raw pointers.
The example registers `defer` cleanup after each allocation attempt, so ordinary
returns finalize the statement before closing the database. SQLite accepts
null pointers in both cleanup calls, including on an allocation failure.

For each row, call `sqlite3_column_text` before `sqlite3_column_bytes`, then
pass the returned `u8*` and byte count to `rc_str_from_utf8(bytes, count)`.
The conversion copies exactly that range synchronously; it does not scan for
a NUL terminator. The first row includes `A`, U+0000, and `é`: four UTF-8
bytes become three native scalars. The example checks the owned copy after
advancing the row and finalizing the statement, using length and scalar
indexing because text `==` compares identity.

SQLite's pointer must remain readable and stable through the conversion call;
do not save it across `sqlite3_step`, `sqlite3_reset`, or `sqlite3_finalize`.
The owned result no longer depends on SQLite's storage. A null pointer returns
`nil` even with a zero count, preserving SQL NULL; a nonnull pointer with a
zero count produces owned empty text. Malformed or truncated UTF-8, allocation
failure, and counts above `PTRDIFF_MAX` also return `nil`. Check SQLite's column
type and error status when those cases need to be distinguished from SQL NULL.

[`examples/ffi/sqlite_callback.hv`](../examples/ffi/sqlite_callback.hv) uses
`sqlite3_exec` with a callback of type
`(void*, i32, cstr[1]*, cstr[1]*) -> i32`. The callback reads C-string arrays
as `values[i][0]`, sums numeric values, and prints text. An RC-owned context
holds its counters; `unsafe with` exposes the raw context only during each
synchronous call. SQLite does not retain this context after `sqlite3_exec`
returns. Callback strings are borrowed and must not be retained after the
callback returns.

```sh
haven examples/ffi/sqlite_callback.hv --Xl -lsqlite3 -o /tmp/haven-sqlite-callback
/tmp/haven-sqlite-callback
```

The first execution processes both rows. The second callback returns the
nonzero C `int` value 256 after one row, and the example checks `SQLITE_ABORT`.
Expected output, with exit status zero:

```text
number=7 text=hello
number=8 text=world
completed: rows=2, total=15
number=7 text=hello
cancelled: rows=1, total=7
```

[`examples/ffi/zlib.hv`](../examples/ffi/zlib.hv) compresses and decompresses
1,024 binary bytes using zlib. The payload contains every byte value, including
embedded NULs and high-bit bytes, and has no NUL terminator. Use existing zlib
development headers and the library (both are included in the macOS SDK):

```sh
haven examples/ffi/zlib.hv --Xl -lz -o /tmp/haven-zlib
/tmp/haven-zlib
```

Success exits with status zero and prints the compressed byte count, for example:

```text
round trip: 1024 -> 286 -> 1024 bytes
rejected: short compression/output buffers, corrupt/truncated streams
streaming: 1024 -> 286 -> 1024 bytes, 17/23-byte output windows
```

For the one-shot calls, source and restored bytes live in GC allocations; the
compressed bytes live in an RC allocation. Typed `unsafe with ... as u8*` leases pin the GC payloads
and retain all owners during each synchronous zlib call. zlib does not retain
these pointers. Haven releases the leases and managed owners on early returns
as well as success; zlib manages its internal temporary allocations.

Lengths are byte counts, never C-string lengths. The example checks
`compressBound` against a fixed allocation capacity, uses imported `uLong` and
`uLongf` storage for C's length parameters, and passes the returned compressed
length to `uncompress`. Before retrying a failed call it resets the destination
capacity. It checks every restored byte and an untouched guard byte, then
rejects undersized destinations, a corrupt header and a truncated stream.
Allocated Haven arrays have no language-visible length or automatic bounds
checks, so the example tracks capacities explicitly.

The streaming portion uses zero-initialized `z_stream` records and the exported
`deflateInit_` / `inflateInit_` entry points. The usual initialization names are
C function-like macros, so the example supplies `ZLIB_VERSION` and
`size<z_stream>` explicitly. zlib verifies this version and record size before
initializing either stream. Compression and decompression refill small output
windows until `Z_STREAM_END`, checking progress, totals, every restored byte and
an untouched guard byte.

These streams point into fixed stack arrays, which stay alive until their
matching `deflateEnd` / `inflateEnd` cleanup. Each stream and its `defer` are in
one scope, so cleanup also runs on an early return. Do not store a managed raw
lease in a stream across calls: the synchronous lease-call contract does not
allow C to retain that pointer. Neither portion allocates arrays from a runtime
size.

[`examples/ffi/fftw_filter.hv`](../examples/ffi/fftw_filter.hv) removes a
high-frequency interference tone from 1,024 real samples using FFTW's forward
and inverse transforms. It imports `fftw_complex` as an array typedef and
accesses its real and imaginary components with `spectrum[bin][0]` and
`spectrum[bin][1]`. Use an existing FFTW installation with its development
headers and double-precision library. For Homebrew:

```sh
haven examples/ffi/fftw_filter.hv -I /opt/homebrew/opt/fftw/include \
  --Xl -L/opt/homebrew/opt/fftw/lib --Xl -lfftw3 -o /tmp/haven-fftw-filter
/tmp/haven-fftw-filter
```

On Linux, adjust the paths and add `--Xl -lm`. Success prints the measured
amplitudes, 0.75 and 0.2, then the maximum reconstruction error, checked below
0.000000000001. The example also checks guard elements after each buffer.

FFTW's real transform stores 513 complex bins; the negative-frequency half is
implicit. The example zeroes bins above 16 and divides the inverse output by
1,024 because FFTW does not normalize it. Both plans use `FFTW_ESTIMATE`.
Plans retain their buffer pointers across calls, so these buffers are fixed
stack arrays, not managed raw leases. Deferred plan destruction runs before
the arrays leave scope, including on early returns.

[`examples/ffi/lcms_hdr.hv`](../examples/ffi/lcms_hdr.hv) adds an MHC2 HDR
calibration tag to an sRGB ICC profile using Little CMS 2. It fills the public
`cmsMHC2Type` record, including its `double[3][4]` matrix, saves the profile to a
fixed stack buffer and reopens it. Use an existing Little CMS 2 installation
with MHC2 tag support and development headers. For Homebrew:

```sh
haven examples/ffi/lcms_hdr.hv -I /opt/homebrew/opt/little-cms2/include \
  --Xl -L/opt/homebrew/opt/little-cms2/lib --Xl -llcms2 -o /tmp/haven-lcms-hdr
/tmp/haven-lcms-hdr
```

Adjust the paths for other installations. Success prints the calibration range,
0.125 to 1,000 nits, and the encoded profile size. The example checks all 12
matrix values and both entries of each curve after reopening. It also checks
the matrix's big-endian fixed-point representation in the serialized tag,
independently verifying the four-double C row stride. It does not install or
apply the profile to a display, and writes no files.

Little CMS owns both profiles and the decoded tag; deferred profile cleanup
releases that storage. The source curves and encoded bytes are fixed stack
arrays whose scope encloses all library calls and profile cleanup. No managed
raw lease is retained by C.

[`examples/ffi/cairo_landscape.hv`](../examples/ffi/cairo_landscape.hv) renders a
1200 × 900 ridgeline poster to PNG using Cairo's public API. Haven computes the
ridge paths; Cairo handles gradients, clipping, antialiasing, text and PNG
encoding. It uses the imported `cairo_rectangle_t` by value and checks Cairo's
status codes. This example currently requires macOS Apple Silicon, the verified
target for that record ABI, and an existing Cairo installation with PNG support.
For a Homebrew Cairo installation:

```sh
haven examples/ffi/cairo_landscape.hv --O2 \
  -I /opt/homebrew/opt/cairo/include/cairo \
  --Xl -L/opt/homebrew/opt/cairo/lib --Xl -lcairo \
  -o /tmp/haven-cairo-landscape
/tmp/haven-cairo-landscape /tmp/haven-landscape.png
```

Adjust the include and library paths for other installations. The optional
argument selects the output path; without it, the program writes
`haven-landscape.png` in the current directory. Success prints the path and
image dimensions. Drawing or file errors print Cairo's error message and exit
with status one.

Cairo owns its surfaces, drawing contexts and patterns. The example uses raw
pointers and `defer` to release each reference, including Cairo's nonnull error
objects. The context is destroyed before its surface. Setting a source retains
the pattern, so releasing the local pattern reference after drawing is safe.

[`examples/ffi/fftw_cairo_spectrogram.hv`](../examples/ffi/fftw_cairo_spectrogram.hv)
combines FFTW and Cairo to render a spectrogram of a synthetic chirp and two
steady tones. With existing Homebrew installations of both libraries:

```sh
haven examples/ffi/fftw_cairo_spectrogram.hv --O2 \
  -I /opt/homebrew/opt/fftw/include \
  -I /opt/homebrew/opt/cairo/include/cairo \
  --Xl -L/opt/homebrew/opt/fftw/lib --Xl -lfftw3 \
  --Xl -L/opt/homebrew/opt/cairo/lib --Xl -lcairo \
  -o /tmp/haven-spectrogram
/tmp/haven-spectrogram /tmp/haven-spectrogram.png
```

The optional argument selects the PNG path; the default is
`haven-spectrogram.png`. The program checks the measured chirp peaks at three
times and both stationary-tone amplitudes before writing its 1200 × 850 image.
The horizontal axis shows each window's start time, the vertical axis shows
frequency from 0 to 3,072 Hz, and color shows amplitude from -75 to 0 dBFS.
On Linux, adjust the library paths and add `--Xl -lm`.

[`examples/ffi/potrace_cairo.hv`](../examples/ffi/potrace_cairo.hv) traces a packed
128 × 128 monochrome bitmap with Potrace, then renders the original pixels and
the fitted vector contours side by side using Cairo. It reads Potrace's
`potrace_dpoint_t (*c)[3]` field directly as `curve.c[segment][point]`, including
both cubic Bézier and corner segments. With existing Homebrew installations:

```sh
haven examples/ffi/potrace_cairo.hv --O2 \
  -I /opt/homebrew/opt/potrace/include \
  -I /opt/homebrew/opt/cairo/include/cairo \
  --Xl -L/opt/homebrew/opt/potrace/lib --Xl -lpotrace \
  --Xl -L/opt/homebrew/opt/cairo/lib --Xl -lcairo \
  -o /tmp/haven-potrace
/tmp/haven-potrace /tmp/haven-potrace.png
```

Adjust the paths for other installations. The optional argument selects the
1200 × 760 PNG path; the default is `haven-potrace.png`. The program checks
Potrace's status, the three expected contours, both segment kinds, and the
control-point bounds before writing. Cairo's even-odd fill preserves the hole
inside the ring. No C wrapper or aggregate-by-value ABI is needed.

The bitmap uses native `potrace_word` storage with most-significant-bit-first
pixels, not byte-packed image data. Its fixed stack buffer stays alive through
tracing and cleanup. Potrace owns the linked paths, segment tags, and control
points; `potrace_state_free` releases them after drawing. Cairo objects and
Potrace's default parameter object also use deferred cleanup. Potrace's library
is GPL-licensed; account for its license when distributing linked applications.

[`examples/ffi/freetype_cairo.hv`](../examples/ffi/freetype_cairo.hv) loads a
scalable font with FreeType, rasterizes ASCII text at three sizes, and copies
its eight-bit glyph coverage into Cairo alpha masks. It reads `FT_Face` and
`FT_GlyphSlot` pointer typedefs directly, including bearings, 26.6 fixed-point
advances, and kerning. FreeType's `FT_Generic.data` field is imported as part
of the containing records. No C wrapper is required. With existing Homebrew
installations:

```sh
haven examples/ffi/freetype_cairo.hv --O2 \
  -I /opt/homebrew/opt/freetype/include/freetype2 \
  -I /opt/homebrew/opt/cairo/include/cairo \
  --Xl -L/opt/homebrew/opt/freetype/lib --Xl -lfreetype \
  --Xl -L/opt/homebrew/opt/cairo/lib --Xl -lcairo \
  -o /tmp/haven-freetype
/tmp/haven-freetype /System/Library/Fonts/Supplemental/Baskerville.ttc \
  /tmp/haven-freetype.png
```

Pass a readable scalable font file as the first argument; the example uses
face zero for font collections. Adjust font and library paths on other systems.
The optional second argument selects the 1200 × 760 PNG path; the default is
`haven-freetype.png`. Success checks for antialiased coverage in all three text
runs and prints the edge-pixel count. Bitmap-only fonts, missing characters,
and formats other than top-down 256-level gray are rejected. This is an ASCII
rasterization example, not a Unicode shaping or bidirectional text engine.

FreeType owns its face and reusable glyph bitmap. Haven copies each bitmap
before loading the next glyph, honoring FreeType's pitch and Cairo's separate
stride. Cairo owns the mask storage; it is flushed before writing and marked
dirty afterward. Deferred cleanup destroys each temporary mask, then the drawing
context and output surface, then the font face and library. No managed raw lease
is retained by either library.

[`examples/ffi/turbojpeg_cairo.hv`](../examples/ffi/turbojpeg_cairo.hv) compares
TurboJPEG quality 15 and 90 against a synthetic 128 × 128 BGR source. It indexes
the header's `static const` pixel-size and channel-offset arrays directly to
pack pixels and convert them to Cairo's native RGB24 words. No C wrapper is
required. With existing Homebrew installations of TurboJPEG 3 and Cairo:

```sh
haven examples/ffi/turbojpeg_cairo.hv --O2 \
  -I /opt/homebrew/opt/jpeg-turbo/include \
  -I /opt/homebrew/opt/cairo/include/cairo \
  --Xl -L/opt/homebrew/opt/jpeg-turbo/lib --Xl -lturbojpeg \
  --Xl -L/opt/homebrew/opt/cairo/lib --Xl -lcairo \
  -o /tmp/haven-jpeg
/tmp/haven-jpeg /tmp/haven-jpeg.png
```

Adjust library paths on other systems; Linux also requires `--Xl -lm`.
The optional argument selects the 1200 × 660 PNG path; the default is
`haven-jpeg.png`. The contact sheet shows the original and both decoded images,
with compressed sizes and mean absolute byte errors. Full 4:4:4 color sampling
keeps the comparison focused on quantization. Nearest-neighbor enlargement
keeps the decoded pixels visible.

Before writing, the program checks decoded dimensions, guard bytes around both
image buffers, finite error bounds, and that quality 90 produces a larger JPEG
with lower error. It prints each JPEG's byte count and measured error. The two
fixed stack buffers use about 96 KiB together. TurboJPEG owns its compressed
output buffers, released with `tj3Free`; deferred cleanup also destroys codec
handles and Cairo objects. Neither library retains a managed raw lease.
