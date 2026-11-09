open Test_support
module Llvm_ir = Haven.Ast.Llvm_ir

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

let run_native ?header ~name ~source ~harness () =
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
            (Test_rc.run_command_capture ~prog:"cc"
               ~args:
                 ([ c; obj; runtime; "-o"; exe ]
                 @
                 if Haven.Ast.Platform_defaults_common.is_linux_host () then
                   [ "-no-pie" ]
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

let pointer_header =
  {|
typedef int (*Transform)(int);
int get_value(int **out);
unsigned char *get_bytes(void);
int apply(Transform transform, int value);
typedef struct { unsigned char tag; int value; float fraction; } Sample;
int check_sample(Sample *sample);
|}

let pointer_source =
  {|
cimport "api.h";
fn twice(i32 x) -> i32 { x * 2 }
pub impure fn sut() -> i32 {
  let mut i32* value = nil;
  if get_value(ref value) != 0 { ret 1; };
  if value[0] != 1234 { ret 2; };
  let u8* bytes = get_bytes();
  if bytes[0] != 251 { ret 3; };
  if apply(twice, 21) != 42 { ret 4; };
  let mut Sample sample = { 251, 42, 1.25 };
  if check_sample(ref sample) != 0 { ret 5; };
  if sample.value != 73 { ret 6; };
  0
}
|}

let pointer_harness =
  {|
#include "api.h"
extern int sut(void);
int get_value(int **out) { static int value = 1234; *out = &value; return 0; }
unsigned char *get_bytes(void) { static unsigned char value[] = {251, 0}; return value; }
int apply(Transform transform, int value) { return transform(value); }
int check_sample(Sample *sample) {
  if (sample->tag != 251 || sample->value != 42 || sample->fraction != 1.25f) return 1;
  sample->value = 73;
  return 0;
}
int main(void) { return sut(); }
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
typedef struct { double value; } Wide;
typedef struct { int x; int y; } Point;
int wrong_point(Point value);
Point wrong_point_result(void);
typedef int (*PointCallback)(Point value);
int wrong_callback(PointCallback callback);
int inspect_point(Point *value);
double wrong_double(double value);
long double wrong_long_double(long double value);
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
          "wrong_point";
          "wrong_point_result";
          "wrong_callback";
          "wrong_double";
          "wrong_long_double";
          "wrong_bits";
          "wrong_packed";
          "wrong_aligned";
          "wrong_flexible";
          "wrong_wide";
        ];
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

let run () =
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
  run_native ~header:pointer_header ~name:"pointers" ~source:pointer_source
    ~harness:pointer_harness ();
  unsupported_layouts ()
