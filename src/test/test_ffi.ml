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

let run_native ~name ~source ~harness =
  with_temp_dir ("haven-ffi-" ^ name) (fun temp ->
      let hv = Filename.concat temp "sut.hv" in
      let c = Filename.concat temp "harness.c" in
      let obj = Filename.concat temp "sut.o" in
      let exe = Filename.concat temp "sut" in
      write_file hv source;
      write_file c harness;
      List.iter
        (fun (opt : Test_rc.opt_case) ->
          Test_rc.compile_case_to_object ~source:hv ~output_path:obj
            opt.opt_level;
          Test_rc.require_success
            (name ^ " link " ^ opt.label)
            (Test_rc.run_command_capture ~prog:"cc" ~args:[ c; obj; "-o"; exe ]);
          Test_rc.require_success
            (name ^ " run " ^ opt.label)
            (Test_rc.run_command_capture ~prog:exe ~args:[]))
        Test_rc.opt_cases)

let run () =
  let ir = Test_llvm_ir.emit_ir variadic_source in
  List.iter
    (fun instruction ->
      assert_true
        ("missing C promotion: " ^ instruction)
        (string_contains ir instruction))
    [ "sext i8"; "zext i8"; "sext i16"; "zext i16"; "fpext float" ];
  run_native ~name:"variadic" ~source:variadic_source ~harness:variadic_harness
