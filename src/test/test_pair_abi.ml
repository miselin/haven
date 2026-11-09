open Test_support

let header =
  {|
typedef struct { int x; unsigned int y; } Pair32;
typedef Pair32 (*PairFunction)(Pair32);
Pair32 c_pair(Pair32 p);
Pair32 apply_pair(PairFunction callback, Pair32 p);
int pair_tail(int marker, ...);
Pair32 c_stack(int a, int b, int c, int d, int e, int f, int g, int h, Pair32 p);
|}

let source =
  {|
cimport "api.h";
fn adjust_pair(Pair32 p) -> Pair32 { { p.x + 1, p.y + 2 } }
pub fn haven_pair(Pair32 p) -> Pair32 {
  if p.x < 0 { ret adjust_pair(p); };
  adjust_pair(p)
}
pub impure fn haven_apply(PairFunction callback, Pair32 p) -> Pair32 { callback(p) }
pub fn haven_stack(i32 a, i32 b, i32 c, i32 d, i32 e, i32 f, i32 g, i32 h, Pair32 p) -> Pair32 {
  { p.x + a + b + c + d + e + f + g + h, p.y }
}
type PairOwner = struct { Pair32 value; };
extend PairOwner with {
  construct(Pair32 p) { self->value = p; }
}
pub impure fn sut() -> i32 {
  let Pair32 p = { -17, 4045620583 };
  let a = c_pair(p);
  if a.x != -10 || a.y != 4045620599 { ret 1; };
  let b = apply_pair(haven_pair, p);
  if b.x != -16 || b.y != 4045620585 { ret 2; };
  let c = haven_apply(c_pair, p);
  if c.x != -10 || c.y != 4045620599 { ret 3; };
  if pair_tail(7, p) != 0 { ret 4; };
  let d = c_stack(1,2,3,4,5,6,7,8,p);
  if d.x != 19 || d.y != p.y { ret 5; };
  let owner = rc new! PairOwner(p);
  if owner->value.x != p.x || owner->value.y != p.y { ret 6; };
  let PairFunction callback = haven_pair;
  let e = callback(p);
  if e.x != -16 || e.y != 4045620585 { ret 7; };
  0
}
|}

let harness =
  {|
#include "api.h"
#include <stdarg.h>
extern int sut(void);
extern Pair32 haven_pair(Pair32);
extern Pair32 haven_apply(PairFunction, Pair32);
extern Pair32 haven_stack(int,int,int,int,int,int,int,int,Pair32);
Pair32 c_pair(Pair32 p) { p.x += 7; p.y ^= 16u; return p; }
Pair32 apply_pair(PairFunction callback, Pair32 p) { return callback(p); }
Pair32 c_stack(int a,int b,int c,int d,int e,int f,int g,int h,Pair32 p) {
  p.x += a+b+c+d+e+f+g+h; return p;
}
int pair_tail(int marker, ...) {
  va_list args; va_start(args, marker); Pair32 p=va_arg(args, Pair32); va_end(args);
  return marker != 7 || p.x != -17 || p.y != 4045620583u;
}
int main(void) {
  Pair32 p = {-17,4045620583u};
  Pair32 a = haven_pair(p);
  if (a.x != -16 || a.y != 4045620585u) return 11;
  Pair32 b = haven_apply(c_pair,p);
  if (b.x != -10 || b.y != 4045620599u) return 12;
  Pair32 c = haven_stack(1,2,3,4,5,6,7,8,p);
  if (c.x != 19 || c.y != p.y) return 13;
  return sut();
}
|}

let run () =
  List.iter
    (fun target ->
      assert_true
        ("aggregate guard: " ^ target)
        (not (Haven.Ast.C_abi.supports_pair32 target)))
    [
      "aarch64-unknown-linux-gnu";
      "x86_64-apple-darwin";
      "x86_64-unknown-linux-gnu";
    ];
  assert_true "pair32 exact shape"
    (Haven.Ast.C_abi.is_pair32 [ Some 32; Some 32 ]);
  List.iter
    (fun fields ->
      assert_true "unsupported aggregate shape"
        (not (Haven.Ast.C_abi.is_pair32 fields)))
    [
      [ Some 64 ];
      [ Some 16; Some 32 ];
      [ None; None ];
      [ Some 32; Some 32; Some 32 ];
    ];
  if Haven.Ast.C_abi.supports_pair32 (Llvm_target.Target.default_triple ()) then (
    let ir =
      Test_llvm_ir.emit_ir
        {|
type Pair32 = struct { i32 x; u32 y; };
pub fn identity(Pair32 p) -> Pair32 { p }
|}
    in
    assert_true "Pair32 physical signature"
      (string_contains ir "define i64 @identity(i64");
    Test_ffi.run_native ~header ~name:"pair32" ~source ~harness ())
