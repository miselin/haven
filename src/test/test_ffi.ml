open Test_support
module Llvm_ir = Haven.Ast.Llvm_ir

let long_double_supported () =
  match String.split_on_char '-' (Llvm_target.Target.default_triple ()) with
  | ("arm64" | "aarch64") :: components -> List.mem "apple" components
  | _ -> false

let variadic_source =
  {|
pub impure fn check_args(i32 marker, *) -> i32;
pub impure fn sut() -> i32 {
  let i8 signed_byte = -117;
  let u8 unsigned_byte = 251;
  let i16 signed_short = -31001;
  let u16 unsigned_short = 65001;
  let float fraction = 1.25;
  check_args(7, signed_byte, unsigned_byte, signed_short, unsigned_short,
             fraction, as<i64>(-123456789))
}
|}

let variadic_harness =
  {|
#include <stdarg.h>
#include <stdint.h>
extern int sut(void);
int check_args(int marker, ...) {
  va_list ap;
  va_start(ap, marker);
  int result = marker != 7;
  if (va_arg(ap, int) != -117) result |= 2;
  if (va_arg(ap, int) != 251) result |= 4;
  if (va_arg(ap, int) != -31001) result |= 8;
  if (va_arg(ap, int) != 65001) result |= 16;
  if (va_arg(ap, double) != 1.25) result |= 32;
  if (va_arg(ap, int64_t) != -123456789) result |= 64;
  va_end(ap);
  return result;
}
int main(void) { return sut(); }
|}

let run_native ?header ?(compiler = "cc") ?(link_args = []) ~name ~source
    ~harness () =
  with_temp_dir ("haven-ffi-" ^ name) (fun temp ->
      let hv = Filename.concat temp "sut.hv" in
      let c = Filename.concat temp "harness.c" in
      let obj = Filename.concat temp "sut.o" in
      let exe = Filename.concat temp "sut" in
      Option.iter (write_file (Filename.concat temp "api.h")) header;
      write_file hv source;
      write_file c harness;
      let runtime = Filename.concat temp "memory.c" in
      write_file runtime Haven.Ast.Memory_runtime.source;
      List.iter
        (fun (opt : Test_rc.opt_case) ->
          Test_rc.compile_case_to_object ~source:hv ~output_path:obj
            opt.opt_level;
          Test_rc.require_success
            (name ^ " link " ^ opt.label)
            (Test_rc.run_command_capture ~prog:compiler
               ~args:
                 ([ c; obj; runtime; "-o"; exe ]
                 @ link_args
                 @
                 if Haven.Ast.Platform_defaults_common.is_linux_host () then
                   [ "-no-pie"; "-lm" ]
                 else []));
          Test_rc.require_success
            (name ^ " run " ^ opt.label)
            (Test_rc.run_command_capture ~prog:exe ~args:[]))
        Test_rc.opt_cases)

let run_variadic () =
  let ir = Test_llvm_ir.emit_ir variadic_source in
  List.iter
    (fun instruction ->
      assert_true
        ("missing C promotion: " ^ instruction)
        (string_contains ir instruction))
    [ "sext i8"; "zext i8"; "sext i16"; "zext i16"; "fpext float" ];
  run_native ~name:"variadic" ~source:variadic_source ~harness:variadic_harness
    ()

let run_static_tables () =
  with_temp_dir "haven-ffi-static-tables" (fun temp ->
      write_file
        (Filename.concat temp "api.h")
        {|
/** Pixel-format lookup, like the tables in turbojpeg.h. */
static const int table[4] = {3, -1, (+4), 0};
extern const int table[4];
static const int ordered[3] = {[2] = 7, [0] = 4, [1] = -1};
static const signed char bytes[2] = {-117, 127};
static const long long signed_wide[2] = {-9223372036854775807LL, 9223372036854775807LL};
static const unsigned long long unsigned_wide[2] = {0, 18446744073709551615ULL};
extern const int external_table[2];
int check_tables(const int *, const signed char *, const long long *,
                 const unsigned long long *);
static int mutable_table[2] = {1, 2};
extern int mutable_table[2];
static const int partial[3] = {1};
static const int designated[3] = {[1] = 7};
static const int expression[2] = {1 + 2, ~0};
static const unsigned char overflow[2] = {255, 256};
static const unsigned int wrapping[2] = {-1U, 1U};
static const int scalar = 7;
static const double floating[2] = {1.0, 2.0};
static const int matrix[1][2] = {{1, 2}};
static const int *const pointers[1] = {table};
static const int aligned[2] __attribute__((aligned(32))) = {1, 2};
static _Thread_local const int tls_table[2] = {1, 2};
static const volatile int observed[2] = {1, 2};
typedef int Pair[2];
static const Pair aliased = {1, 2};
|};
      let hv = Filename.concat temp "sut.hv" in
      let source name =
        Printf.sprintf
          {|
cimport "api.h";
pub impure fn %s(i32 index) -> i32 {
  if check_tables(ref table[0], ref bytes[0], ref signed_wide[0],
                  ref unsigned_wide[0]) != 0 { ret 100; };
  table[index] + ordered[index %% 3] + external_table[index %% 2]
}
|}
          name
      in
      write_file hv (source "sut");
      let pipeline = Analysis.Pipeline.run_cst (Haven.Parser.parse_file hv) in
      assert_no_diagnostics "static table typing" pipeline.typing.diagnostics;
      assert_no_diagnostics "static table semantics"
        pipeline.semantic.diagnostics;
      let globals =
        List.filter_map
          (fun (decl : Core.top_decl) ->
            match decl.value with
            | Core.VDecl var -> Some var.value.name.value
            | _ -> None)
          pipeline.core.program.value.decls
      in
      List.iter
        (fun name ->
          assert_true
            ("unsupported static object imported: " ^ name)
            (not (List.mem name globals)))
        [
          "mutable_table";
          "partial";
          "designated";
          "expression";
          "overflow";
          "wrapping";
          "scalar";
          "floating";
          "matrix";
          "pointers";
          "aligned";
          "tls_table";
          "observed";
          "aliased";
        ];
      let ir = Haven.Ast.Llvm_ir.emit_ir_string pipeline in
      assert_true "header table has private immutable storage"
        (string_contains ir "@table = internal constant [4 x i32]");
      write_file hv
        "cimport \"api.h\"; pub impure fn rejected() -> void { table[0] = 7; }";
      let rejected = Analysis.Pipeline.run_cst (Haven.Parser.parse_file hv) in
      assert_diagnostic_category "static table assignment category"
        Analysis.Semantic rejected.semantic.diagnostics;
      assert_any_diagnostic_message_contains "static table assignment wording"
        "assignment to immutable binding table" rejected.semantic.diagnostics;
      write_file hv (source "sut");
      let peer = Filename.concat temp "peer.hv" in
      write_file peer (source "peer");
      let c = Filename.concat temp "harness.c" in
      write_file c
        {|
#include "api.h"
const int external_table[2] = {7, 251};
int check_tables(const int *a, const signed char *b, const long long *s,
                 const unsigned long long *u) {
  for (int i = 0; i < 4; i++) if (a[i] != table[i]) return 1;
  for (int i = 0; i < 2; i++)
    if (b[i] != bytes[i] || s[i] != signed_wide[i] || u[i] != unsigned_wide[i]) return 2;
  return 0;
}
extern int sut(int), peer(int);
int main(void) {
  for (int i = 0; i < 4; i++)
    if (sut(i) != table[i] + ordered[i % 3] + external_table[i % 2] || peer(i) != sut(i)) return 1;
  return 0;
}
|};
      let obj = Filename.concat temp "sut.o" in
      let peer_obj = Filename.concat temp "peer.o" in
      let runtime = Filename.concat temp "memory.c" in
      write_file runtime Haven.Ast.Memory_runtime.source;
      let exe = Filename.concat temp "sut" in
      List.iter
        (fun (opt : Test_rc.opt_case) ->
          Test_rc.compile_case_to_object ~source:hv ~output_path:obj
            opt.opt_level;
          Test_rc.compile_case_to_object ~source:peer ~output_path:peer_obj
            opt.opt_level;
          Test_rc.require_success
            ("static tables link " ^ opt.label)
            (Test_rc.run_command_capture ~prog:"clang"
               ~args:
                 ([ c; obj; peer_obj; runtime; "-o"; exe ]
                 @
                 if Haven.Ast.Platform_defaults_common.is_linux_host () then
                   [ "-no-pie"; "-lm" ]
                 else []));
          Test_rc.require_success
            ("static tables run " ^ opt.label)
            (Test_rc.run_command_capture ~prog:exe ~args:[]))
        Test_rc.opt_cases)

let macro_header =
  {|
#include <stdint.h>
#include <stddef.h>
#include <math.h>
enum { __FfiOption = 4, FfiNextOption };
enum { FfiSelf = 7 };
#define FfiSelf FfiSelf
enum { __FfiMinimum = (-9223372036854775807LL - 1) };
enum { __FfiMaximum = 0xffffffffffffffffULL };
enum : unsigned char { __FfiByteEnum = 251 };
enum { FfiShadowed = 1 };
#define FfiShadowed __LINE__
enum { FfiPastedL = 9 };
#define FFI_ENUM_ALIAS __FfiOption
#define FFI_ENUM_FLAGS (FFI_ENUM_ALIAS | (FfiNextOption << 4))
#define FFI_ENUM_FUNCTION FFI_COMBINE(__FfiOption, FfiNextOption)
#define FFI_ENUM_MIN __FfiMinimum
#define FFI_ENUM_MAX __FfiMaximum
#define FFI_ENUM_BYTE __FfiByteEnum
#define FFI_ENUM_PROMOTED (FFI_ENUM_BYTE + 1)
#define FFI_ENUM_SHADOW FfiShadowed
#define FFI_ENUM_PASTED FFI_PASTE_SUFFIX(FfiPasted)
typedef unsigned char FfiByte;
typedef uint64_t FfiMask;
typedef struct { uint8_t tag; uint64_t value; } FfiLayout;
struct FfiTagged { uint8_t tag; uint64_t value; };
union FfiUnion { uint64_t value; uint8_t bytes[17]; };
struct FfiOpaque { unsigned int bits : 3; uint64_t value; };
struct FfiIncomplete;
struct FfiContextTag { int value; };
#define FFI_TAGGED_SIZE sizeof(struct FfiTagged)
#define FFI_UNION_SIZE sizeof(union FfiUnion)
#define FFI_OPAQUE_SIZE sizeof(struct FfiOpaque)
#define FFI_RECORD_BYTES(n) (sizeof(struct FfiTagged) * (n))
#define FFI_TAGGED_ARRAY_SIZE FFI_RECORD_BYTES(3)
#define FFI_INCOMPLETE_SIZE sizeof(struct FfiIncomplete)
#define FfiContextTag __LINE__
#define FFI_CONTEXT_TAG_SIZE sizeof(struct FfiContextTag)
#define FFI_BYTE ((FfiByte)~0U)
#define FFI_SIGNED_BYTE ((signed char)255)
#define FFI_CAST_MAX ((FfiMask)-1)
#define FFI_SIZE sizeof(FfiLayout)
#define FFI_PRIMITIVE_SIZE sizeof(unsigned long)
#define FFI_TYPED_FUNCTION(t, v) ((t)(v))
#define FFI_TYPED_CALL FFI_TYPED_FUNCTION(FfiMask, 0xffffffffffffffffULL)
#define FFI_TYPED_CONTEXT ((FfiMask)__LINE__)
#define FFI_POINTER_INTEGER ((uintptr_t)(void *)0)
typedef int FfiContextType;
#define FfiContextType __LINE__
#define FFI_CONTEXT_SIZE sizeof(FfiContextType)
#define FFI_NEG (-17)
#define FFI_UNSIGNED 0xffffffffU
#define FFI_LONG 2147483648L
#define FFI_ULL 0xffffffffffffffffULL
#define FFI_MIN (-9223372036854775807LL - 1)
#define FFI_BOUNDARY (-4611686018427387904LL)
#define FFI_ALIAS FFI_FLAGS
#define FFI_FLAGS (FFI_UNSIGNED & (3U << 8))
#define __FFI_BASE 012
#define FFI_INTERNAL (__FFI_BASE + 1)
#define FFI_REDEFINED 1
#undef FFI_REDEFINED
#define FFI_REDEFINED 23
#define FFI_REMOVED 42
#undef FFI_REMOVED
#define FFI_STRING "3.51.0"
#define FFI_STRING_ALIAS FFI_STRING
#define FFI_ESCAPED "line\nquote\"back\\\t\a\b\f\r\v\?\'"
#define FFI_CONCAT "two" "parts"
#define FFI_STRING_BYTES "\x41" "2\1013\0123\177"
#define FFI_STRING_EMPTY "" ""
#define FFI_STRING_NUL "\0x"
#define FFI_STRING_NONASCII "\200"
#define FFI_STRING_WIDE L"wide"
#define FFI_STRING_UTF8 u8"utf8"
#define FFI_STRING_INVALID "bad\q"
#define FFI_STRING_EXPRESSION ("offset" + 1)
#define FFI_STRING_CONTEXT "file: " __FILE__
#define FFI_FLOAT 1e3
#define FFI_FLOAT32 1.000000059604644775390626F
#define FFI_FLOAT_HEX 0x1.0000000000001p0
#define FFI_FLOAT_MIN 0x1p-1074
#define FFI_NEGATIVE_ZERO -0.0f
#define FFI_EXTENDED 1.25L
#define FFI_FLOAT_ALIAS FFI_FLOAT
#define FFI_FLOAT_EXPRESSION (1.0 + 2.0)
#define FFI_NONFINITE 1e1000
#define FFI_POINTER ((void (*)(void))-1)
#define FFI_FUNCTION(x) ((x) + 1)
#define FFI_CALL FFI_FUNCTION(4)
#define FFI_COMBINE(a, b) ((a) * 3 + (b))
#define FFI_NESTED FFI_COMBINE(FFI_CALL, FFI_NEG)
#define FFI_U64(v) (v ## ULL)
#define FFI_MAX FFI_U64(18446744073709551615)
#define FFI_CONTEXT_FUNCTION(x) ((x) + __LINE__)
#define FFI_CONTEXT_CALL FFI_CONTEXT_FUNCTION(1)
#define FFI_JOIN(a, b) a ## b
#define FFI_HIDDEN_CONTEXT FFI_JOIN(__LI, NE__)
#define NE__ 2
#define FFI_SUFFIX_PARAMETER(a, L) a ## L
#define FFI_PASTED_CONTEXT FFI_SUFFIX_PARAMETER(__LI, NE__)
#define __LI 1
#define FFI_SUFFIX_NAME 7
#define FFI_SUFFIX_NAMEL __LINE__
#define FFI_PASTE_SUFFIX(x) x ## L
#define FFI_PASTED_ALIAS FFI_PASTE_SUFFIX(FFI_SUFFIX_NAME)
#define FFI_FORWARD_SUFFIX(x) FFI_PASTE_SUFFIX(x)
#define FFI_FORWARDED_MAX FFI_FORWARD_SUFFIX(9223372036854775807)
#define FFI_FORWARDED_ALIAS FFI_FORWARD_SUFFIX(FFI_SUFFIX_NAME)
#define FFI_STRINGIZE(x) #x
#define FFI_STRING_CALL FFI_STRINGIZE(1)
#define FFI_RUNTIME_FUNCTION(x) ((x) + runtime_value())
#define FFI_RUNTIME_CALL FFI_RUNTIME_FUNCTION(1)
#define FFI_FUNCTION_CYCLE(x) FFI_FUNCTION_CYCLE(x)
#define FFI_CYCLIC_CALL FFI_FUNCTION_CYCLE(1)
#define FFI_BAD_ARITY FFI_COMBINE(1)
#define FFI_CYCLE_A FFI_CYCLE_B
#define FFI_CYCLE_B FFI_CYCLE_A
#define FFI_CONTEXT __LINE__
#define FFI_DIVZERO (1 / 0)
#define FFI_BAD_SHIFT (1 << 40)
#define match 7
#define u32 32
#define fvec2 2
#define mat2x2 4
#define _ 0
#define new 1
int check_constants(int neg, unsigned int flags, long wide,
                    unsigned long long maximum, long long minimum, long long boundary,
                    int redefined, int internal, int call, int nested,
                    unsigned long long function_max, intmax_t standard_min,
                    uintmax_t standard_max, ptrdiff_t difference_max);
int check_typed_constants(unsigned char byte, signed char negative,
                          uint64_t maximum, size_t record_size, size_t primitive_size,
                          size_t tagged_size, size_t union_size, size_t opaque_size,
                          size_t array_size);
int check_strings(const char *version, const char *escaped, const char *joined,
                  const char *bytes, const char *empty);
int check_floating_constants(double exponent, float rounded, double hex,
                             double tiny, float signed_zero, double pi, double e);
int check_enum_macros(int alias, int flags, int function, int self,
                      long long minimum, unsigned long long maximum,
                      unsigned char byte, int promoted);
|}

let run_macros () =
  with_temp_dir "haven-ffi-macro-import" (fun temp ->
      write_file (Filename.concat temp "api.h") macro_header;
      let path = Filename.concat temp "sut.hv" in
      write_file path "cimport \"api.h\";";
      let pipeline = Analysis.Pipeline.run_cst (Haven.Parser.parse_file path) in
      assert_no_diagnostics "macro imports typing" pipeline.typing.diagnostics;
      let constants =
        List.filter_map
          (fun (decl : Core.top_decl) ->
            match decl.value with
            | Core.VDecl var -> Some (var.value.name.value, var.value.ty)
            | _ -> None)
          pipeline.core.program.value.decls
      in
      List.iter
        (fun name ->
          assert_true
            ("unsupported macro imported: " ^ name)
            (not (List.mem_assoc name constants)))
        [
          "FFI_REMOVED";
          "FFI_STRING_ALIAS";
          "FFI_STRING_NUL";
          "FFI_STRING_NONASCII";
          "FFI_STRING_WIDE";
          "FFI_STRING_UTF8";
          "FFI_STRING_INVALID";
          "FFI_STRING_EXPRESSION";
          "FFI_STRING_CONTEXT";
          "FFI_FLOAT_ALIAS";
          "FFI_FLOAT_EXPRESSION";
          "FFI_NONFINITE";
          "FFI_POINTER";
          "FFI_POINTER_INTEGER";
          "FFI_TYPED_CONTEXT";
          "FFI_CONTEXT_SIZE";
          "FFI_INCOMPLETE_SIZE";
          "FFI_CONTEXT_TAG_SIZE";
          "FFI_FUNCTION";
          "FFI_CONTEXT_CALL";
          "FFI_HIDDEN_CONTEXT";
          "FFI_PASTED_CONTEXT";
          "FFI_PASTED_ALIAS";
          "FFI_FORWARDED_ALIAS";
          "FFI_STRING_CALL";
          "FFI_RUNTIME_CALL";
          "FFI_CYCLIC_CALL";
          "FFI_BAD_ARITY";
          "FFI_COMBINE";
          "FFI_U64";
          "FFI_CYCLE_A";
          "FFI_CYCLE_B";
          "FFI_CONTEXT";
          "FFI_DIVZERO";
          "FFI_BAD_SHIFT";
          "FFI_ENUM_SHADOW";
          "FfiShadowed";
          "FFI_ENUM_PASTED";
          "__FfiOption";
          "__FFI_BASE";
          "_LP64";
          "match";
          "u32";
          "fvec2";
          "mat2x2";
          "_";
          "new";
        ];
      List.iter
        (fun (name, signedness, bits) ->
          match List.assoc_opt name constants with
          | Some { value = Core.NumericType numeric; _ } ->
              assert_true
                ("macro integer type: " ^ name)
                (numeric.signedness = signedness && numeric.bits = bits)
          | _ -> failwith ("missing integer macro: " ^ name))
        [
          ("FFI_NEG", Haven.Token.Signed, 32);
          ("FFI_BYTE", Haven.Token.Unsigned, 8);
          ("FFI_SIGNED_BYTE", Haven.Token.Signed, 8);
          ("FFI_CAST_MAX", Haven.Token.Unsigned, 64);
          ("FFI_TYPED_CALL", Haven.Token.Unsigned, 64);
          ("FFI_SIZE", Haven.Token.Unsigned, Sys.word_size);
          ("FFI_PRIMITIVE_SIZE", Haven.Token.Unsigned, Sys.word_size);
          ("FFI_TAGGED_SIZE", Haven.Token.Unsigned, Sys.word_size);
          ("FFI_UNION_SIZE", Haven.Token.Unsigned, Sys.word_size);
          ("FFI_OPAQUE_SIZE", Haven.Token.Unsigned, Sys.word_size);
          ("FFI_TAGGED_ARRAY_SIZE", Haven.Token.Unsigned, Sys.word_size);
          ("FFI_UNSIGNED", Haven.Token.Unsigned, 32);
          ("FFI_ALIAS", Haven.Token.Unsigned, 32);
          ("FFI_ULL", Haven.Token.Unsigned, 64);
          ("FFI_MIN", Haven.Token.Signed, 64);
          ("FFI_CALL", Haven.Token.Signed, 32);
          ("FFI_NESTED", Haven.Token.Signed, 32);
          ("FFI_ENUM_ALIAS", Haven.Token.Signed, 32);
          ("FFI_ENUM_FLAGS", Haven.Token.Signed, 32);
          ("FFI_ENUM_FUNCTION", Haven.Token.Signed, 32);
          ("FfiSelf", Haven.Token.Signed, 32);
          ("FFI_ENUM_MIN", Haven.Token.Signed, 64);
          ("FFI_ENUM_MAX", Haven.Token.Unsigned, 64);
          ("FFI_ENUM_BYTE", Haven.Token.Unsigned, 8);
          ("FFI_ENUM_PROMOTED", Haven.Token.Signed, 32);
          ("FFI_MAX", Haven.Token.Unsigned, 64);
          ("FFI_FORWARDED_MAX", Haven.Token.Signed, 64);
          ("INTMAX_MIN", Haven.Token.Signed, 64);
          ("UINTMAX_MAX", Haven.Token.Unsigned, 64);
          ("PTRDIFF_MAX", Haven.Token.Signed, 64);
        ];
      List.iter
        (fun name ->
          assert_true
            ("sizeof must not expose an unsupported record: " ^ name)
            (List.exists
               (fun (decl : Core.top_decl) ->
                 match decl.value with
                 | Core.TDecl ty ->
                     ty.value.name.value = name
                     && ty.value.data = Core.TypeDeclForward
                 | _ -> false)
               pipeline.core.program.value.decls))
        [ "FfiUnion"; "FfiOpaque" ];
      List.iter
        (fun name ->
          assert_true
            ("string macro type: " ^ name)
            (match List.assoc_opt name constants with
            | Some
                { value = Core.CustomType { name = { value = "cstr"; _ } }; _ }
              ->
                true
            | _ -> false))
        [
          "FFI_STRING";
          "FFI_ESCAPED";
          "FFI_CONCAT";
          "FFI_STRING_BYTES";
          "FFI_STRING_EMPTY";
        ];
      List.iter
        (fun (name, ty) ->
          assert_true
            ("floating macro type: " ^ name)
            (match List.assoc_opt name constants with
            | Some actual -> actual.value = ty
            | None -> false))
        [
          ("FFI_FLOAT", Core.F64Type);
          ("FFI_FLOAT32", Core.FloatType);
          ("FFI_FLOAT_HEX", Core.F64Type);
          ("FFI_FLOAT_MIN", Core.F64Type);
          ("FFI_NEGATIVE_ZERO", Core.FloatType);
          ("M_PI", Core.F64Type);
        ];
      assert_true "long double macro follows the verified target boundary"
        (List.mem_assoc "FFI_EXTENDED" constants = long_double_supported ());
      write_file path
        "cimport \"api.h\"; pub impure fn rejected() -> void { M_PI = 0.0; }";
      let rejected = Analysis.Pipeline.run_cst (Haven.Parser.parse_file path) in
      assert_diagnostic_category "floating macro assignment category"
        Analysis.Semantic rejected.semantic.diagnostics;
      assert_any_diagnostic_message_contains "floating macro assignment wording"
        "assignment to immutable binding M_PI" rejected.semantic.diagnostics);
  run_native ~compiler:"clang" ~header:macro_header ~name:"macros"
    ~source:
      {|
cimport "api.h";
pub impure fn sut() -> i32 {
  if FFI_UNSIGNED / 2 != 2147483647 { ret 1; };
  if FFI_FORWARDED_MAX != INTMAX_MAX { ret 2; };
  if FFI_TYPED_CALL != FFI_CAST_MAX { ret 3; };
  if check_enum_macros(FFI_ENUM_ALIAS, FFI_ENUM_FLAGS, FFI_ENUM_FUNCTION,
                       FfiSelf, FFI_ENUM_MIN, FFI_ENUM_MAX,
                       FFI_ENUM_BYTE, FFI_ENUM_PROMOTED) != 0 { ret 7; };
  if check_strings(FFI_STRING, FFI_ESCAPED, FFI_CONCAT,
                   FFI_STRING_BYTES, FFI_STRING_EMPTY) != 0 { ret 5; };
  if check_floating_constants(FFI_FLOAT, FFI_FLOAT32, FFI_FLOAT_HEX,
                              FFI_FLOAT_MIN, FFI_NEGATIVE_ZERO, M_PI, M_E) != 0 { ret 6; };
  if check_typed_constants(FFI_BYTE, FFI_SIGNED_BYTE, FFI_CAST_MAX,
                           FFI_SIZE, FFI_PRIMITIVE_SIZE, FFI_TAGGED_SIZE,
                           FFI_UNION_SIZE, FFI_OPAQUE_SIZE,
                           FFI_TAGGED_ARRAY_SIZE) != 0 { ret 4; };
  check_constants(FFI_NEG, FFI_ALIAS, FFI_LONG, FFI_ULL, FFI_MIN, FFI_BOUNDARY,
                  FFI_REDEFINED, FFI_INTERNAL, FFI_CALL, FFI_NESTED, FFI_MAX,
                  INTMAX_MIN, UINTMAX_MAX, PTRDIFF_MAX)
}
|}
    ~harness:
      {|
#include "api.h"
#include <string.h>
extern int sut(void);
int check_enum_macros(int alias, int flags, int function, int self,
                      long long minimum, unsigned long long maximum,
                      unsigned char byte, int promoted) {
  return alias != FFI_ENUM_ALIAS || flags != FFI_ENUM_FLAGS
      || function != FFI_ENUM_FUNCTION || self != FfiSelf
      || minimum != FFI_ENUM_MIN || maximum != FFI_ENUM_MAX
      || byte != FFI_ENUM_BYTE || promoted != FFI_ENUM_PROMOTED;
}
int check_strings(const char *version, const char *escaped, const char *joined,
                  const char *bytes, const char *empty) {
  return memcmp(version, FFI_STRING, sizeof(FFI_STRING))
      || memcmp(escaped, FFI_ESCAPED, sizeof(FFI_ESCAPED))
      || memcmp(joined, FFI_CONCAT, sizeof(FFI_CONCAT))
      || memcmp(bytes, FFI_STRING_BYTES, sizeof(FFI_STRING_BYTES))
      || memcmp(empty, FFI_STRING_EMPTY, sizeof(FFI_STRING_EMPTY));
}
int check_floating_constants(double exponent, float rounded, double hex,
                             double tiny, float signed_zero, double pi, double e) {
  return exponent != FFI_FLOAT || rounded != FFI_FLOAT32 || hex != FFI_FLOAT_HEX
      || tiny != FFI_FLOAT_MIN || signed_zero != 0.0f || !signbit(signed_zero)
      || pi != M_PI || e != M_E;
}
int check_constants(int neg, unsigned int flags, long wide,
                    unsigned long long maximum, long long minimum, long long boundary,
                    int redefined, int internal, int call, int nested,
                    unsigned long long function_max, intmax_t standard_min,
                    uintmax_t standard_max, ptrdiff_t difference_max) {
  return neg != FFI_NEG || flags != FFI_FLAGS || wide != FFI_LONG
      || maximum != FFI_ULL || minimum != FFI_MIN || boundary != FFI_BOUNDARY
      || redefined != FFI_REDEFINED || internal != FFI_INTERNAL
      || call != FFI_CALL || nested != FFI_NESTED || function_max != FFI_MAX
      || standard_min != INTMAX_MIN || standard_max != UINTMAX_MAX
      || difference_max != PTRDIFF_MAX;
}
int check_typed_constants(unsigned char byte, signed char negative,
                          uint64_t maximum, size_t record_size, size_t primitive_size,
                          size_t tagged_size, size_t union_size, size_t opaque_size,
                          size_t array_size) {
  return byte != FFI_BYTE || negative != FFI_SIGNED_BYTE || maximum != FFI_CAST_MAX
      || record_size != FFI_SIZE || primitive_size != FFI_PRIMITIVE_SIZE
      || tagged_size != FFI_TAGGED_SIZE || union_size != FFI_UNION_SIZE
      || opaque_size != FFI_OPAQUE_SIZE || array_size != FFI_TAGGED_ARRAY_SIZE;
}
int main(void) { return sut(); }
|}
    ()

let run_clocks () =
  run_native ~name:"clocks"
    ~source:
      {|
cimport "time.h";
pub impure fn sut() -> i32 {
  let mut timespec now = { 0, 0 };
  let mut timespec resolution = { 0, 0 };
  if clock_gettime(CLOCK_REALTIME, ref now) != 0 || now.tv_sec <= 0 { ret 1; };
  if clock_gettime(CLOCK_MONOTONIC, ref now) != 0 || now.tv_sec < 0 ||
     now.tv_nsec < 0 || now.tv_nsec >= 1000000000 { ret 2; };
  if clock_getres(CLOCK_MONOTONIC, ref resolution) != 0 ||
     resolution.tv_sec < 0 || resolution.tv_nsec < 0 ||
     resolution.tv_nsec >= 1000000000 { ret 3; };
  0
}
|}
    ~harness:"extern int sut(void); int main(void) { return sut(); }" ()

let pointer_header =
  {|
typedef int (*Transform)(int);
int get_value(int **out);
unsigned char *get_bytes(void);
int apply(Transform transform, int value);
int keyword_parameters(int, int p0, int type, const int *data, int _, int fvec2);
typedef int (*Visit)(void *context, int columns, char **values, char **names);
int visit_rows(Visit callback, void *context);
typedef struct { unsigned char tag; int value; float fraction; void *state; void *data; } Sample;
typedef Sample *SamplePointer;
typedef SamplePointer SampleHandle;
int check_sample(Sample *sample, unsigned long long haven_size);
typedef double Complex[2];
typedef Complex ComplexAlias;
typedef ComplexAlias *ComplexPointer;
ComplexPointer mutate_complex(ComplexAlias *values);
typedef double Matrix[3][4];
typedef double (*RowPointer)[4];
typedef struct {
  double direct[3][4];
  Matrix aliased;
  int cube[2][3][4];
  double (*map)[4];
  int (*planes)[3][4];
  int guard;
} ArrayRecord;
int check_arrays(ArrayRecord *record, unsigned long long haven_size);
RowPointer mutate_rows(double (*rows)[4]);
extern const int frozen_global;
typedef const int ReadonlyInt;
extern ReadonlyInt aliased_global;
extern const int frozen_values[2];
extern const Sample frozen_sample;
extern int counter_global;
extern const char *borrowed_global;
extern char *const fixed_global;
|}

let pointer_source =
  {|
cimport "api.h";
fn twice(i32 x) -> i32 { x * 2 }
fn wide(i64 x) -> i64 { x }
fn adapter(i32 x) -> i32 { as<i32>(wide(x)) }
type Context = struct { i32 rows; i32 total; };
impure fn receive(void* opaque, i32 columns, cstr[1]* values, cstr[1]* names) -> i32 {
  let mut Context* context = as<Context*>(opaque);
  if columns != 2 || names[0][0][0] != 110 { ret 1; };
  let cstr number = values[0][0];
  if number == nil { ret 2; };
  if context->rows == 0 && values[1][0] == nil { ret 3; };
  if context->rows == 1 && values[1][0] != nil { ret 4; };
  context->total = context->total + as<i32>(number[0]) - 48;
  context->rows = context->rows + 1;
  if context->rows == 2 { ret 256; };
  0
}
pub impure fn sut() -> i32 {
  let mut i32* value = nil;
  if get_value(ref value) != 0 { ret 1; };
  if value[0] != 1234 { ret 2; };
  let u8* bytes = get_bytes();
  if bytes[0] != 251 { ret 3; };
  if apply(twice, 21) != 42 { ret 4; };
  if apply(adapter, 256) != 256 { ret 7; };
  let context = rc new! Context;
  unsafe with context as void* raw {
    if visit_rows(receive, raw) != 0 { ret 8; };
  };
  if context->rows != 2 || context->total != 15 { ret 9; };
  let mut Sample sample = { 251, 42, 1.25, nil, nil };
  if check_sample(ref sample, size<Sample>) != 0 { ret 5; };
  if sample.value != 73 { ret 6; };
  let SampleHandle sample_ptr = ref sample;
  if sample.state == nil || as<i32*>(sample_ptr->state)[0] != 42 { ret 15; };
  sample_ptr->data = sample_ptr->state;
  if as<i32*>(sample.data)[0] != 42 { ret 22; };
  if frozen_global != 42 || aliased_global != -117 { ret 10; };
  if frozen_values[0] != 7 || frozen_values[1] != 251 { ret 11; };
  if fixed_global[0] != 102 { ret 12; };
  if frozen_sample.tag != 251 || frozen_sample.value != 73 { ret 13; };
  counter_global = frozen_global;
  borrowed_global = fixed_global;
  let i32 pixel = 73;
  if keyword_parameters(7, -117, 5121, ref pixel, 251, 42) != 0 { ret 14; };
  let mut ComplexAlias[3] spectrum = zero;
  spectrum[0][0] = 16777217.0;
  spectrum[1][1] = -1.25;
  spectrum[2][0] = 73.0;
  let mut ComplexPointer bins = mutate_complex(ref spectrum[0]);
  if bins == nil || bins[1][0] != 16777218.0 || spectrum[1][1] != 2.5 ||
      spectrum[2][0] != 73.0 { ret 16; };
  bins[0][1] = -4.0;
  if spectrum[0][1] != -4.0 { ret 17; };
  let mut ArrayRecord arrays = zero;
  arrays.direct[1][0] = 17.0;
  arrays.direct[2][3] = 42.0;
  arrays.aliased[1][0] = -17.0;
  arrays.aliased[2][3] = -42.0;
  arrays.cube[1][0][0] = -73;
  arrays.cube[1][2][3] = 1234;
  arrays.map = ref arrays.direct[0];
  arrays.planes = ref arrays.cube[0];
  arrays.guard = 251;
  if check_arrays(ref arrays, size<ArrayRecord>) != 0 { ret 18; };
  if arrays.direct[0][3] != 1.25 || arrays.aliased[2][0] != -1.25 ||
      arrays.cube[0][2][3] != -117 || arrays.guard != 251 { ret 19; };
  let mut RowPointer rows = mutate_rows(arrays.map);
  if rows == nil || rows[2][3] != 73.0 || arrays.direct[2][3] != 73.0 { ret 20; };
  rows[1][2] = -251.0;
  arrays.planes[1][2][1] = 65001;
  if arrays.direct[1][2] != -251.0 || arrays.cube[1][2][1] != 65001 { ret 21; };
  0
}
|}

let pointer_harness =
  {|
#include "api.h"
#include <stddef.h>
extern int sut(void);
const int frozen_global = 42;
ReadonlyInt aliased_global = -117;
const int frozen_values[2] = { 7, 251 };
const Sample frozen_sample = { 251, 73, 1.25f, NULL, NULL };
int counter_global = 0;
const char *borrowed_global = "borrowed";
char *const fixed_global = "fixed";
int get_value(int **out) { static int value = 1234; *out = &value; return 0; }
unsigned char *get_bytes(void) { static unsigned char value[] = {251, 0}; return value; }
int apply(Transform transform, int value) { return transform(value); }
int keyword_parameters(int unnamed, int p0, int type, const int *data, int _, int fvec2) {
  return unnamed != 7 || p0 != -117 || type != 5121 || *data != 73 || _ != 251 || fvec2 != 42;
}
int visit_rows(Visit callback, void *context) {
  char *names[] = {"number", "text"};
  char *first[] = {"7", "present"};
  char *second[] = {"8", NULL};
  if (callback(context, 2, first, names) != 0) return 1;
  return callback(context, 2, second, names) != 256;
}
int check_sample(Sample *sample, unsigned long long haven_size) {
  static int state = 42;
  if (sizeof(*sample) != haven_size || sample->tag != 251 || sample->value != 42 ||
      sample->fraction != 1.25f || sample->state != NULL || sample->data != NULL) return 1;
  sample->value = 73;
  sample->state = &state;
  return 0;
}
int check_arrays(ArrayRecord *record, unsigned long long haven_size) {
  if (haven_size != sizeof(*record) || record->direct[1][0] != 17.0 ||
      record->direct[2][3] != 42.0 || record->aliased[1][0] != -17.0 ||
      record->aliased[2][3] != -42.0 || record->cube[1][0][0] != -73 ||
      record->cube[1][2][3] != 1234 || record->map != record->direct ||
      record->planes != record->cube || record->guard != 251) return 1;
  record->direct[0][3] = 1.25;
  record->aliased[2][0] = -1.25;
  record->cube[0][2][3] = -117;
  return 0;
}
RowPointer mutate_rows(double (*rows)[4]) {
  if (rows[1][0] != 17.0 || rows[2][3] != 42.0) return NULL;
  rows[2][3] = 73.0;
  return rows;
}
ComplexPointer mutate_complex(ComplexAlias *values) {
  if (values[0][0] != 16777217.0 || values[0][1] != 0.0 ||
      values[1][0] != 0.0 || values[1][1] != -1.25) return NULL;
  values[1][0] = values[0][0] + 1.0;
  values[1][1] = 2.5;
  return values;
}
int main(void) {
  int result = sut();
  return result ? result : counter_global != 42 || borrowed_global != fixed_global;
}
|}

let enum_header =
  {|
enum { StreamRead = 1, StreamWrite = 2, StreamReadWrite = StreamRead | StreamWrite };
enum { StreamError = -17, StreamNextError, StreamMinimum = (-9223372036854775807LL - 1) };
enum { StreamMaximum = 0xffffffffffffffffULL };
int check_stream_options(unsigned int flags, int error, int next_error,
                         long long minimum, unsigned long long maximum);
typedef enum { SmallZero, SmallOne, SmallExplicit = 7, SmallNext } Small;
typedef enum {
  WideBase = 0xffffffffU, WideNext, WideMax = 0xffffffffffffffffULL
} Wide;
typedef Wide WideAlias;
typedef enum SignedWide {
  SignedMinimum = (-9223372036854775807LL - 1), SignedNext,
  SignedPositive = 0x100000001LL
} SignedWide;
typedef enum SignedByte : signed char { ByteNegative = -117 } SignedByte;
typedef enum UnsignedByte : unsigned char { BytePositive = 251 } UnsignedByte;
typedef enum SignedShort : short { ShortNegative = -31001 } SignedShort;
typedef enum UnsignedShort : unsigned short { ShortPositive = 65001 } UnsignedShort;
typedef WideAlias (*WideCallback)(WideAlias);
typedef SignedWide (*SignedCallback)(SignedWide);
WideAlias enum_wide(WideAlias value);
SignedWide enum_signed(SignedWide value);
SignedByte enum_signed_byte(SignedByte value);
UnsignedByte enum_unsigned_byte(UnsignedByte value);
SignedShort enum_signed_short(SignedShort value);
UnsignedShort enum_unsigned_short(UnsignedShort value);
WideAlias apply_wide(WideCallback callback, WideAlias value);
SignedWide apply_signed(SignedCallback callback, SignedWide value);
typedef struct {
  unsigned char tag;
  WideAlias wide;
  SignedWide signed_value;
  Small small;
  UnsignedByte byte;
  SignedShort tail;
} EnumRecord;
EnumRecord *make_enum_record(void);
int check_enum_record(EnumRecord *record, unsigned long long haven_size);
void release_enum_record(EnumRecord *record);
|}

let enum_source =
  {|
cimport "api.h";
pub fn haven_wide(WideAlias value) -> WideAlias {
  if value == WideMax { WideNext } else { value }
}
pub fn haven_signed(SignedWide value) -> SignedWide {
  if value == SignedMinimum { SignedPositive } else { value }
}
pub fn haven_signed_byte(SignedByte value) -> SignedByte { value }
pub fn haven_unsigned_byte(UnsignedByte value) -> UnsignedByte { value }
pub fn haven_signed_short(SignedShort value) -> SignedShort { value }
pub fn haven_unsigned_short(UnsignedShort value) -> UnsignedShort { value }
pub impure fn relay_wide(WideCallback callback, WideAlias value) -> WideAlias {
  callback(value)
}
pub impure fn relay_signed(SignedCallback callback, SignedWide value) -> SignedWide {
  callback(value)
}
pub impure fn sut() -> i32 {
  if check_stream_options(StreamReadWrite, StreamError, StreamNextError,
                          StreamMinimum, StreamMaximum) != 0 { ret 11; };
  if SmallZero != 0 || SmallOne != 1 || SmallNext != 8 { ret 1; };
  if WideBase != 4294967295 || WideNext != 4294967296 ||
      WideMax != as<u64>(-1) { ret 2; };
  let i64 minimum = as<i64>(as<u64>(1) << 63);
  if SignedMinimum != minimum || SignedNext != minimum + 1 ||
      SignedPositive != 4294967297 { ret 3; };
  if enum_wide(WideMax) != WideMax || enum_wide(WideNext) != WideNext { ret 4; };
  if enum_signed(SignedMinimum) != SignedMinimum ||
      enum_signed(SignedPositive) != SignedPositive { ret 5; };
  if enum_signed_byte(ByteNegative) != -117 ||
      enum_unsigned_byte(BytePositive) != 251 ||
      enum_signed_short(ShortNegative) != -31001 ||
      enum_unsigned_short(ShortPositive) != 65001 { ret 6; };
  if apply_wide(haven_wide, WideMax) != WideNext ||
      apply_signed(haven_signed, SignedMinimum) != SignedPositive { ret 7; };
  let record = make_enum_record();
  if record == nil { ret 8; };
  defer release_enum_record(record);
  if record->tag != 251 || record->wide != WideMax ||
      record->signed_value != SignedMinimum || record->small != as<Small>(SmallNext) ||
      record->byte != BytePositive || record->tail != ShortNegative { ret 9; };
  record->tag = 17;
  record->wide = WideNext;
  record->signed_value = SignedPositive;
  record->small = SmallOne;
  record->byte = 7;
  record->tail = -7;
  if check_enum_record(record, size<EnumRecord>) != 0 { ret 10; };
  0
}
|}

let enum_harness =
  {|
#include "api.h"
#include <stdlib.h>
extern int sut(void);
extern WideAlias haven_wide(WideAlias);
extern SignedWide haven_signed(SignedWide);
extern SignedByte haven_signed_byte(SignedByte);
extern UnsignedByte haven_unsigned_byte(UnsignedByte);
extern SignedShort haven_signed_short(SignedShort);
extern UnsignedShort haven_unsigned_short(UnsignedShort);
extern WideAlias relay_wide(WideCallback, WideAlias);
extern SignedWide relay_signed(SignedCallback, SignedWide);
static int live_records;
int check_stream_options(unsigned int flags, int error, int next_error,
                         long long minimum, unsigned long long maximum) {
  return flags != (StreamRead | StreamWrite) || error != StreamError ||
    next_error != StreamNextError || minimum != StreamMinimum || maximum != StreamMaximum;
}
WideAlias enum_wide(WideAlias value) { return value; }
SignedWide enum_signed(SignedWide value) { return value; }
SignedByte enum_signed_byte(SignedByte value) { return value; }
UnsignedByte enum_unsigned_byte(UnsignedByte value) { return value; }
SignedShort enum_signed_short(SignedShort value) { return value; }
UnsignedShort enum_unsigned_short(UnsignedShort value) { return value; }
WideAlias apply_wide(WideCallback callback, WideAlias value) { return callback(value); }
SignedWide apply_signed(SignedCallback callback, SignedWide value) { return callback(value); }
static WideAlias c_wide(WideAlias value) {
  return value == WideMax ? WideNext : WideBase;
}
static SignedWide c_signed(SignedWide value) {
  return value == SignedMinimum ? SignedNext : SignedPositive;
}
EnumRecord *make_enum_record(void) {
  EnumRecord *record = calloc(1, sizeof(*record));
  if (record) {
    ++live_records;
    record->tag = 251; record->wide = WideMax;
    record->signed_value = SignedMinimum; record->small = SmallNext;
    record->byte = BytePositive; record->tail = ShortNegative;
  }
  return record;
}
int check_enum_record(EnumRecord *record, unsigned long long haven_size) {
  return haven_size != sizeof(*record) || record->tag != 17 ||
    record->wide != WideNext || record->signed_value != SignedPositive ||
    record->small != SmallOne || record->byte != 7 || record->tail != -7;
}
void release_enum_record(EnumRecord *record) {
  if (record) { --live_records; free(record); }
}
int main(void) {
  if (haven_wide(WideMax) != WideNext ||
      haven_signed(SignedMinimum) != SignedPositive) return 20;
  if (relay_wide(c_wide, WideMax) != WideNext ||
      relay_signed(c_signed, SignedMinimum) != SignedNext) return 21;
  if (haven_signed_byte(ByteNegative) != -117 ||
      haven_unsigned_byte(BytePositive) != 251 ||
      haven_signed_short(ShortNegative) != -31001 ||
      haven_unsigned_short(ShortPositive) != 65001) return 22;
  int result = sut();
  return live_records ? 23 : result;
}
|}

let unsupported_layouts () =
  with_temp_dir "haven-ffi-layout" (fun temp ->
      write_file
        (Filename.concat temp "api.h")
        {|
typedef struct { unsigned int flag : 1; int value; } Bits;
typedef struct __attribute__((packed)) { char tag; int value; } Packed;
typedef struct __attribute__((aligned(32))) { int value; } Aligned;
typedef struct { int length; char bytes[]; } Flexible;
typedef double (*IncompleteRows)[];
int wrong_incomplete_rows(IncompleteRows value);
typedef struct { double value; } Wide;
typedef struct { int x; int y; } Point;
int pair_argument(Point value);
Point pair_result(void);
typedef int (*PointCallback)(Point value);
int pair_callback(PointCallback callback);
int inspect_point(Point *value);
int f64(int value);
Point wrong_swift(Point p) __attribute__((swiftcall));
typedef struct __attribute__((packed)) { int x; int y; } PackedPair;
typedef struct __attribute__((aligned(16))) { int x; int y; } AlignedPair;
typedef struct { float x; float y; } FloatPair;
typedef struct { int x; float y; } MixedPair;
typedef struct { long long x; } Single64;
typedef struct { int x; int y; int z; } Triple32;
typedef struct { Point nested; } NestedPair;
typedef struct { double x; double y; } DoublePair;
DoublePair double_pair(DoublePair p);
typedef double PlainDouble;
typedef PlainDouble DoubleChain;
typedef struct { DoubleChain x; PlainDouble y; } DoubleAliasPair;
DoubleAliasPair double_alias_pair(DoubleAliasPair p);
typedef double AlignedDouble __attribute__((aligned(16)));
typedef AlignedDouble AlignedDoubleChain;
typedef struct { AlignedDoubleChain x; AlignedDoubleChain y; } AlignedDoublePair;
AlignedDoublePair wrong_aligned_double(AlignedDoublePair p);
typedef double VectorDouble __attribute__((vector_size(16)));
typedef struct { VectorDouble x; VectorDouble y; } VectorDoublePair;
VectorDoublePair wrong_vector_double(VectorDoublePair p);
typedef const double ConstDouble;
typedef struct { ConstDouble x; ConstDouble y; } ConstDoublePair;
ConstDoublePair wrong_const_double(ConstDoublePair p);
typedef struct __attribute__((packed)) { double x; double y; } PackedDoublePair;
PackedDoublePair wrong_packed_double(PackedDoublePair p);
typedef struct { double x; double y; double z; } DoubleTriple;
DoubleTriple wrong_double_triple(DoubleTriple p);
typedef struct { DoublePair value; } NestedDouble;
NestedDouble wrong_nested_double(NestedDouble p);
typedef struct { DoublePair first; DoubleAliasPair second; } NestedDoublePairs;
NestedDoublePairs nested_double_pairs(NestedDoublePairs p);
typedef struct __attribute__((packed)) { DoublePair first; DoublePair second; } PackedNestedDoublePairs;
PackedNestedDoublePairs wrong_packed_nested_double(PackedNestedDoublePairs p);
typedef struct { AlignedDoublePair first; DoublePair second; } ModifiedNestedDoublePairs;
ModifiedNestedDoublePairs wrong_modified_nested_double(ModifiedNestedDoublePairs p);
struct AlignedTagPair { double x, y; };
typedef struct AlignedTagPair AlignedTagPair __attribute__((aligned(32)));
typedef struct { AlignedTagPair first; DoublePair second; } AlignedTagNestedPair;
AlignedTagNestedPair wrong_aligned_tag_nested(AlignedTagNestedPair p);
struct QualifiedTagPair { double x, y; };
typedef const struct QualifiedTagPair QualifiedTagPair;
typedef struct { QualifiedTagPair first; DoublePair second; } QualifiedTagNestedPair;
QualifiedTagNestedPair wrong_qualified_tag_nested(QualifiedTagNestedPair p);
typedef struct { double a, b, c, d; } FlatDoubleQuad;
FlatDoubleQuad flat_double_quad(FlatDoubleQuad p);
typedef struct { PlainDouble a,b,c,d,tx,ty; } FlatTransform;
FlatTransform flat_transform(FlatTransform p);
typedef struct __attribute__((packed)) { double a,b,c,d,tx,ty; } PackedTransform;
PackedTransform wrong_packed_transform(PackedTransform p);
typedef struct __attribute__((aligned(16))) { double a,b,c,d,tx,ty; } AlignedTransform;
AlignedTransform wrong_aligned_transform(AlignedTransform p);
typedef struct { ConstDouble a,b,c,d,tx,ty; } ConstTransform;
ConstTransform wrong_const_transform(ConstTransform p);
typedef struct { double a,b,c,d,tx; int ty; } MixedTransform;
MixedTransform wrong_mixed_transform(MixedTransform p);
typedef struct { double a,b,c,d,tx,ty,extra; } SevenDoubles;
SevenDoubles wrong_seven_doubles(SevenDoubles p);
struct DoubleNameClash { double value; };
typedef double DoubleNameClash;
typedef DoubleNameClash ClashAlias;
typedef struct { ClashAlias x; ClashAlias y; } DoubleClashPair;
DoubleClashPair wrong_double_clash(DoubleClashPair p);
typedef double RedeclaredDouble;
typedef RedeclaredDouble EarlyDoubleAlias;
typedef double RedeclaredDouble __attribute__((aligned(16)));
typedef struct { RedeclaredDouble x; RedeclaredDouble y; } RedeclaredDoublePair;
RedeclaredDoublePair wrong_redeclared_double(RedeclaredDoublePair p);
typedef struct { EarlyDoubleAlias x; EarlyDoubleAlias y; } EarlyDoublePair;
EarlyDoublePair wrong_early_double(EarlyDoublePair p);
PackedPair wrong_packed_pair(PackedPair p);
AlignedPair wrong_aligned_pair(AlignedPair p);
FloatPair wrong_float_pair(FloatPair p);
MixedPair wrong_mixed_pair(MixedPair p);
Single64 wrong_single64(Single64 p);
Triple32 wrong_triple32(Triple32 p);
NestedPair wrong_nested_pair(NestedPair p);
typedef int PlainAlias;
typedef struct { PlainAlias x; PlainAlias y; } AliasPair;
AliasPair wrong_alias_pair(AliasPair p);
typedef int Aligned32 __attribute__((aligned(8)));
typedef struct { Aligned32 x; Aligned32 y; } AliasAlignedPair;
AliasAlignedPair wrong_alias_aligned(AliasAlignedPair p);
typedef struct { int x; int y; } TypedefAlignedPair __attribute__((aligned(16)));
TypedefAlignedPair wrong_typedef_aligned(TypedefAlignedPair p);
typedef enum { __BigValue = 0x100000000ULL } BigEnum;
typedef struct { BigEnum x; unsigned int y; } EnumPair;
EnumPair wrong_enum_pair(EnumPair p);
typedef int Vector32 __attribute__((vector_size(8)));
typedef struct { Vector32 x; Vector32 y; } VectorAliasPair;
VectorAliasPair wrong_vector_alias(VectorAliasPair p);
typedef struct { int x __attribute__((vector_size(4))); int y __attribute__((vector_size(4))); } DirectVectorPair;
DirectVectorPair wrong_direct_vector(DirectVectorPair p);
typedef long Plain64;
typedef Plain64 Plain64Chain;
typedef struct { Plain64Chain x; unsigned long y; } Int64Pair;
Int64Pair int64_pair(Int64Pair p);
typedef struct { long x; long y; } Direct64Pair;
Direct64Pair direct64_pair(Direct64Pair p);
typedef const long Const64;
typedef struct { Const64 x; Const64 y; } Const64Pair;
Const64Pair wrong_const64(Const64Pair p);
typedef volatile long Volatile64;
typedef struct { Volatile64 x; Volatile64 y; } Volatile64Pair;
Volatile64Pair wrong_volatile64(Volatile64Pair p);
typedef long Aligned64 __attribute__((aligned(16)));
typedef Aligned64 Aligned64Chain;
typedef struct { Aligned64Chain x; Aligned64Chain y; } Aligned64Pair;
Aligned64Pair wrong_aligned64(Aligned64Pair p);
typedef long Vector64 __attribute__((vector_size(8)));
typedef struct { Vector64 x; Vector64 y; } Vector64Pair;
Vector64Pair wrong_vector64(Vector64Pair p);
typedef long Redeclared64;
typedef Redeclared64 Early64;
typedef long Redeclared64 __attribute__((aligned(16)));
typedef struct { Early64 x; Early64 y; } Early64Pair;
Early64Pair wrong_redeclared64(Early64Pair p);
struct Int64Clash { long value; };
typedef long Int64Clash;
typedef Int64Clash Int64ClashAlias;
typedef struct { Int64ClashAlias x; Int64ClashAlias y; } Int64ClashPair;
Int64ClashPair wrong_int64_clash(Int64ClashPair p);
typedef enum : long { __Int64Option = 1 } Int64Enum;
typedef struct { Int64Enum x; Int64Enum y; } Int64EnumPair;
Int64EnumPair wrong_int64_enum(Int64EnumPair p);
typedef struct __attribute__((packed)) { long x; long y; } Packed64Pair;
Packed64Pair wrong_packed64(Packed64Pair p);
typedef struct { long x; unsigned int y; } MixedWidthPair;
MixedWidthPair wrong_mixed_width(MixedWidthPair p);
typedef long constint;
typedef struct { constint x; constint y; } QualifierNamePair;
QualifierNamePair qualifier_name_pair(QualifierNamePair p);
typedef long __attribute__int;
typedef struct { __attribute__int x; __attribute__int y; } AttributeNamePair;
AttributeNamePair attribute_name_pair(AttributeNamePair p);
double wrong_double(double value);
long double long_double_api(long double value);
int wrong_bits(Bits value);
int wrong_packed(Packed value);
int wrong_aligned(Aligned value);
int wrong_flexible(Flexible value);
int wrong_wide(Wide value);
int inspect_bits(Bits *value);
int inspect_packed(Packed *value);
|};
      let source = Filename.concat temp "sut.hv" in
      write_file source "cimport \"api.h\";";
      let pipeline =
        Analysis.Pipeline.run_cst (Haven.Parser.parse_file source)
      in
      assert_no_diagnostics "opaque foreign records typing"
        pipeline.typing.diagnostics;
      let names =
        List.filter_map
          (fun (decl : Core.top_decl) ->
            match decl.value with
            | Core.FDecl fn -> Some fn.value.name.value
            | _ -> None)
          pipeline.core.program.value.decls
      in
      List.iter
        (fun name ->
          assert_true
            ("unsafe declaration imported: " ^ name)
            (not (List.mem name names)))
        [
          "wrong_packed_pair";
          "wrong_aligned_pair";
          "wrong_float_pair";
          "wrong_mixed_pair";
          "wrong_single64";
          "wrong_triple32";
          "wrong_nested_pair";
          "wrong_aligned_double";
          "wrong_vector_double";
          "wrong_const_double";
          "wrong_packed_double";
          "wrong_double_triple";
          "wrong_packed_transform";
          "wrong_aligned_transform";
          "wrong_const_transform";
          "wrong_mixed_transform";
          "wrong_seven_doubles";
          "wrong_nested_double";
          "wrong_packed_nested_double";
          "wrong_modified_nested_double";
          "wrong_aligned_tag_nested";
          "wrong_qualified_tag_nested";
          "wrong_double_clash";
          "wrong_redeclared_double";
          "wrong_early_double";
          "wrong_alias_pair";
          "wrong_alias_aligned";
          "wrong_typedef_aligned";
          "wrong_enum_pair";
          "wrong_vector_alias";
          "wrong_direct_vector";
          "wrong_const64";
          "wrong_volatile64";
          "wrong_aligned64";
          "wrong_vector64";
          "wrong_redeclared64";
          "wrong_int64_clash";
          "wrong_int64_enum";
          "wrong_packed64";
          "wrong_mixed_width";
          "f64";
          "wrong_swift";
          "wrong_bits";
          "wrong_packed";
          "wrong_aligned";
          "wrong_flexible";
          "wrong_incomplete_rows";
          "wrong_wide";
        ];
      List.iter
        (fun name ->
          assert_true
            ("aggregate import guard: " ^ name)
            (List.mem name names
            = Haven.Ast.C_abi.supports_aggregates
                (Llvm_target.Target.default_triple ())))
        [
          "pair_argument";
          "pair_result";
          "pair_callback";
          "double_pair";
          "double_alias_pair";
          "nested_double_pairs";
          "flat_double_quad";
          "flat_transform";
          "int64_pair";
          "direct64_pair";
          "qualifier_name_pair";
          "attribute_name_pair";
        ];
      assert_true "long double representation guard"
        (List.mem "long_double_api" names = long_double_supported ());
      List.iter
        (fun name ->
          assert_true ("opaque pointer API lost: " ^ name) (List.mem name names))
        [ "inspect_bits"; "inspect_packed"; "inspect_point" ])

let narrow_source =
  {|
pub fn narrow_i8(i32 value) -> i8 { as<i8>(value) }
pub fn narrow_u8(i32 value) -> u8 { as<u8>(value) }
pub fn narrow_i16(i32 value) -> i16 { as<i16>(value) }
pub fn narrow_u16(i32 value) -> u16 { as<u16>(value) }
pub impure fn call_narrow(Function<(i8) -> i8> callback, i8 value) -> i8 { callback(value) }
pub impure fn echo_i8(i8 value) -> i32;
pub impure fn echo_u8(u8 value) -> i32;
pub impure fn sut() -> i32 {
  let i8 negative = -5;
  let u8 positive = 251;
  if echo_i8(negative) != -5 { ret 1; };
  if echo_u8(positive) != 251 { ret 2; };
  0
}
|}

let narrow_harness =
  {|
#include <stdint.h>
extern int8_t narrow_i8(int value);
extern uint8_t narrow_u8(int value);
extern int16_t narrow_i16(int value);
extern uint16_t narrow_u16(int value);
extern int8_t call_narrow(int8_t (*callback)(int8_t), int8_t value);
static int8_t identity(int8_t value) { return value; }
extern int sut(void);
int echo_i8(int8_t value) { return value; }
int echo_u8(uint8_t value) { return value; }
int main(void) {
  if (narrow_i8(251) != -5) return 11;
  if (narrow_u8(511) != 255) return 12;
  if (narrow_i16(65531) != -5) return 13;
  if (narrow_u16(131071) != 65535) return 14;
  if (call_narrow(identity, -5) != -5) return 15;
  return sut();
}
|}

let double_header =
  {|
typedef double (*DoubleCallback)(double);
double check_double(double value);
double apply_double(DoubleCallback callback, double value);
int check_double_tail(int marker, ...);
typedef struct { unsigned char tag; double value; float narrow; } DoubleRecord;
int mutate_double(DoubleRecord *record);
|}

let double_source =
  {|
cimport "api.h";
cimport "math.h";
data f64 precise_constant = 0.123456789012345;
data f64 unsigned_constant = as<f64>(as<u8>(255));
data f64 narrowed_constant = as<f64>(as<float>(16777217.0));
data f64 widened_constant = as<float>(16777217.0);
data u64 unsigned_upper = as<u64>(as<f64>(9223372036854777856.0));
data f64[2] constant_values = { as<float>(1.25), 16777217.0 };
type ConstantRecord = struct { f64 value; i32 marker; };
data ConstantRecord constant_record = { as<float>(1.25), 7 };
type SingleDouble = struct { f64 value; };
data SingleDouble single_constant = { as<float>(1.25) };
fn make_single() -> float { 2.5 }
data SingleDouble single_runtime = { make_single() };
fn twice_double(f64 value) -> f64 { value * 2.0 }
pub fn haven_double(f64 value) -> f64 { value + precise_constant }
pub fn double_ne(f64 x, f64 y) -> u1 { x != y }
pub fn double_eq(f64 x, f64 y) -> u1 { x == y }
pub fn double_less(f64 x, f64 y) -> u1 { x < y }
pub fn double_truth(f64 x) -> i32 { if x { 1 } else { 0 } }
pub fn float_ne(float x, float y) -> u1 { x != y }
pub fn float_truth(float x) -> i32 { if x { 1 } else { 0 } }
pub impure fn sut() -> i32 {
  let f64 precise = 16777217.0;
  if check_double(precise) != 16777218.0 { ret 1; };
  if apply_double(twice_double, precise) != 33554434.0 { ret 2; };
  if check_double_tail(7, precise) != 0 { ret 3; };
  let mut DoubleRecord record = { 251, precise, 1.25 };
  if mutate_double(ref record) != 0 { ret 4; };
  if record.value != 16777219.0 { ret 5; };
  let float narrowed = as<float>(precise);
  if as<f64>(narrowed) != 16777216.0 { ret 6; };
  if precise + as<float>(0.5) != 16777217.5 { ret 7; };
  if as<i32>(as<f64>(42)) != 42 { ret 8; };
  if as<f64>(as<u64>(-1)) != 18446744073709551616.0 { ret 9; };
  if -precise != -16777217.0 { ret 10; };
  if precise / 2.0 != 8388608.5 { ret 11; };
  if precise % 2.0 != 1.0 { ret 12; };
  if unsigned_constant != 255.0 { ret 13; };
  if narrowed_constant != 16777216.0 { ret 14; };
  let f64[3] values = { 16777217.0, 1.0, 2.0 };
  let f64 total = fold each value of values with f64 acc = 0.0 { acc + value };
  if total != 16777220.0 { ret 15; };
  let f64 contextual = (16777217.0 + 1.0) - 1.0;
  if contextual != 16777217.0 { ret 16; };
  if size<f64> != 8 || size<float> != 4 { ret 17; };
  let u64 expected_upper = (as<u64>(1) << 63) + 2048;
  if unsigned_upper != expected_upper { ret 18; };
  let f64 upper = 9223372036854777856.0;
  if as<u64>(upper) != expected_upper { ret 19; };
  if sqrt(4.0) != 2.0 || cos(0.0) != 1.0 { ret 20; };
  if constant_values[0] != 1.25 || constant_values[1] != 16777217.0 { ret 21; };
  if constant_record.value != 1.25 { ret 22; };
  if as<f64>(16777217.0) != 16777217.0 { ret 23; };
  if as<f64>(1 / 2) != 0.0 { ret 24; };
  if widened_constant != 16777216.0 { ret 25; };
  if single_constant.value != 1.25 || single_runtime.value != 2.5 { ret 26; };
  0
}
|}

let double_harness =
  {|
#include "api.h"
#include <stdarg.h>
#include <math.h>
extern int sut(void);
extern double haven_double(double value);
extern _Bool double_ne(double x, double y);
extern _Bool double_eq(double x, double y);
extern _Bool double_less(double x, double y);
extern int double_truth(double x);
extern _Bool float_ne(float x, float y);
extern int float_truth(float x);
double check_double(double value) { return value == 16777217.0 ? value + 1.0 : 0.0; }
double apply_double(DoubleCallback callback, double value) { return callback(value); }
int check_double_tail(int marker, ...) {
  va_list ap; va_start(ap, marker);
  double value = va_arg(ap, double);
  va_end(ap); return marker != 7 || value != 16777217.0;
}
int mutate_double(DoubleRecord *record) {
  if (record->tag != 251 || record->value != 16777217.0 || record->narrow != 1.25f) return 1;
  record->value += 2.0; return 0;
}
int main(void) {
  if (fabs(haven_double(1.0) - 1.123456789012345) > 1e-15) return 30;
  if (!double_ne(NAN, NAN) || double_eq(NAN, NAN) || double_less(NAN, 0.0)) return 31;
  if (!double_truth(NAN) || !double_truth(INFINITY) || double_truth(-0.0)) return 32;
  if (!double_eq(-0.0, 0.0) || double_ne(-0.0, 0.0)) return 33;
  if (!float_ne(NAN, NAN) || !float_truth(NAN) || float_truth(-0.0f)) return 34;
  return sut();
}
|}

let run_long_double () =
  if long_double_supported () then
    run_native ~name:"long-double"
      ~header:
        {|
typedef long double Extended;
typedef Extended (*ExtendedCallback)(Extended);
typedef struct { unsigned char tag; Extended values[2]; float narrow; } ExtendedRecord;
extern Extended extended_global;
Extended check_extended(Extended value);
Extended apply_extended(ExtendedCallback callback, Extended value);
int check_extended_tail(int marker, ...);
int mutate_extended(Extended *values);
int mutate_extended_record(ExtendedRecord *record, unsigned long long haven_size);
|}
      ~source:
        {|
cimport "api.h";
cimport "math.h";
fn shift_extended(Extended value) -> Extended { value + 1.0 }
pub fn haven_extended(Extended value) -> Extended { value }
pub impure fn relay_extended(ExtendedCallback callback, Extended value) -> Extended {
  callback(value)
}
pub impure fn sut() -> i32 {
  let Extended precise = 16777217.0;
  if check_extended(precise) != 16777218.0 { ret 1; };
  if apply_extended(shift_extended, precise) != 16777218.0 { ret 2; };
  if check_extended_tail(7, precise) != 0 { ret 3; };
  let mut Extended[2] values = { precise, -precise };
  if mutate_extended(ref values[0]) != 0 || values[1] != 16777219.0 { ret 4; };
  let mut ExtendedRecord record = { 251, { precise, -precise }, 1.25 };
  if mutate_extended_record(ref record, size<ExtendedRecord>) != 0 { ret 5; };
  if record.values[1] != 16777220.0 { ret 6; };
  if extended_global != 16777217.0 { ret 7; };
  extended_global = precise + 4.0;
  if sqrtl(4.0) != 2.0 || size<Extended> != 8 { ret 8; };
  0
}
|}
      ~harness:
        {|
#include "api.h"
#include <math.h>
#include <stdarg.h>
extern int sut(void);
extern Extended haven_extended(Extended value);
extern Extended relay_extended(ExtendedCallback callback, Extended value);
Extended extended_global = 16777217.0L;
Extended check_extended(Extended value) { return value == 16777217.0L ? value + 1.0L : 0.0L; }
Extended apply_extended(ExtendedCallback callback, Extended value) { return callback(value); }
int check_extended_tail(int marker, ...) {
  va_list ap; va_start(ap, marker);
  Extended value = va_arg(ap, Extended);
  va_end(ap); return marker != 7 || value != 16777217.0L;
}
int mutate_extended(Extended *values) {
  if (values[0] != 16777217.0L || values[1] != -16777217.0L) return 1;
  values[1] = 16777219.0L; return 0;
}
int mutate_extended_record(ExtendedRecord *record, unsigned long long haven_size) {
  if (haven_size != sizeof(*record) || record->tag != 251 ||
      record->values[0] != 16777217.0L || record->values[1] != -16777217.0L ||
      record->narrow != 1.25f) return 1;
  record->values[1] = 16777220.0L; return 0;
}
int main(void) {
  if (haven_extended(16777217.0L) != 16777217.0L ||
      relay_extended(check_extended, 16777217.0L) != 16777218.0L) return 20;
  if (!isnan(haven_extended(NAN)) || !isinf(haven_extended(INFINITY)) ||
      !signbit(haven_extended(-0.0L)) || haven_extended(0x1p-1074L) != 0x1p-1074L) return 21;
  int result = sut();
  return result ? result : extended_global != 16777221.0L;
}
|}
      ()

let run () =
  let double_ir =
    Test_llvm_ir.emit_ir
      {|
pub fn wide(f64 x, float small) -> f64 { x + as<f64>(small) }
pub fn narrow(f64 x) -> float { as<float>(x) }
|}
  in
  List.iter
    (fun needle ->
      assert_true
        ("f64 LLVM representation: " ^ needle)
        (string_contains double_ir needle))
    [
      "define double @wide(double";
      "define float @narrow(double";
      "fpext float";
      "fptrunc double";
      "fadd double";
    ];
  run_native ~header:double_header ~name:"double" ~source:double_source
    ~harness:double_harness ();
  run_long_double ();
  List.iter
    (fun (triple, expected) ->
      assert_true
        ("narrow integer ABI policy: " ^ triple)
        (Llvm_ir.c_abi_extends_narrow_integers triple = expected))
    [
      ("arm64-apple-macosx26.0.0", true);
      ("aarch64-unknown-linux-gnu", false);
      ("x86_64-unknown-linux-gnu", true);
      ("x86_64-apple-darwin", true);
    ];
  (if
     Llvm_ir.c_abi_extends_narrow_integers
       (Llvm_target.Target.default_triple ())
   then
     let ir = Test_llvm_ir.emit_ir narrow_source in
     List.iter
       (fun needle ->
         assert_true ("narrow ABI IR: " ^ needle) (string_contains ir needle))
       [
         "define signext i8 @narrow_i8";
         "define zeroext i8 @narrow_u8";
         "declare i32 @echo_i8(i8 signext)";
         "call i32 @echo_i8(i8 signext";
       ]);
  run_native ~name:"narrow" ~source:narrow_source ~harness:narrow_harness ();
  run_variadic ();
  run_static_tables ();
  run_macros ();
  run_clocks ();
  run_native ~header:pointer_header ~name:"pointers" ~source:pointer_source
    ~harness:pointer_harness ();
  run_native ~compiler:"clang" ~header:enum_header ~name:"enums"
    ~source:enum_source ~harness:enum_harness ();
  unsupported_layouts ()
