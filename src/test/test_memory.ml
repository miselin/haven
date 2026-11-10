open Test_support
module Analysis = Haven.Ast.Analysis
module Llvm_ir = Haven.Ast.Llvm_ir

let errors text =
  let p = Analysis.Pipeline.run_cst (Haven.Parser.parse_string text) in
  Test_rc.pipeline_errors p

let expect_error label needle text =
  let diagnostics = errors text in
  assert_true
    (label ^ " missing ownership diagnostic")
    (List.exists
       (fun (d : Analysis.diagnostic) ->
         d.category = Analysis.Ownership && string_contains d.message needle)
       diagnostics)

let prefix =
  {|type Node = struct { i32 value; rc Node* child; weak rc Node* parent; };
|}

let body b = prefix ^ "pub impure fn sut() -> i32 { " ^ b ^ " 0 }"

let negatives () =
  List.iter
    (fun (name, needle, b) -> expect_error name needle (body b))
    [
      ("zero array", "positive constant count", "let p = rc new i32[0];");
      ( "function signature hole",
        "allocated function values require a concrete signature",
        "let p = rc new Function<(fvec?) -> fvec?>;" );
      ( "use after move",
        "use after move",
        "let p = rc new Node; let q = move p; p->value;" );
      ( "move join",
        "use after move",
        "let p = rc new Node; if 1 == 1 { let q = move p; }; p->value;" );
      ( "deferred use",
        "use after move",
        "let p = rc new Node; defer { p->value = 1; }; let q = move p;" );
      ( "lease store",
        "escapes through a store",
        "let p = rc new Node; let mut Node* escaped = nil; with p as raw { \
         escaped = raw; };" );
      ( "unsafe store",
        "escapes through a store",
        "let p = rc new Node; let mut Node* escaped = nil; unsafe with p as \
         raw { escaped = raw; };" );
      ( "derived raw store",
        "escapes through a store",
        "let p = rc new Node; let mut i32* out = nil; unsafe with p as raw { \
         out = ref raw->value; };" );
      ( "managed free",
        "free requires a raw pointer",
        "let p = rc new Node; free p;" );
      ( "lease free",
        "lease cannot be freed",
        "let p = rc new Node; with p as raw { free raw; };" );
      ( "ownership cast",
        "casts cannot erase",
        "let p = rc new Node; let x = as<void*>(p);" );
      ( "interior address",
        "inside with",
        "let p = rc new Node; let x = ref p->value;" );
      ( "managed arithmetic",
        "do not support pointer arithmetic",
        "let p = rc new Node; let q = p + 1;" );
      ( "temporary unary borrow",
        "bind an owned temporary",
        "let b = !(rc new Node);" );
      ("temporary mutation", "bind an owned temporary", "(rc new i32) := 7;");
      ( "temporary weak borrow",
        "bind an owned temporary",
        "let w = downgrade { let p = rc new Node; p };" );
      ( "temporary borrow",
        "bind an owned temporary",
        "let x = (rc new Node)->value;" );
      ("manual managed field", "mixed managed heaps", "let p = new Node;");
      ("GC mixed field", "mixed managed heaps", "let p = gc new Node;");
      ( "dynamic-index move",
        "statically named",
        "let mut a = rc new Node[2]; let i = 1; let q = move a[i].child;" );
      ( "loop move",
        "before the next iteration",
        "let p = rc new Node; iter each i of 0:1 { let q = move p; };" );
    ];
  expect_error "GC payload address cast" "casts cannot erase"
    "pub impure fn sut() -> i32 { let p = gc new! i32; let raw = as<void*>(p); \
     0 }";
  expect_error "GC lease return" "escapes through return"
    "pub impure fn bad(gc i32* p) -> i32* { with p as raw {ret raw;}; nil }";
  expect_error "return lease" "escapes through return"
    (prefix
   ^ "pub impure fn bad(rc Node* p) -> Node* { unsafe with p as raw { ret raw; \
      }; nil }");
  expect_error "typed return lease" "escapes through return"
    (prefix
   ^ "pub impure fn bad(rc Node* p) -> void* { unsafe with p as void* raw { \
      ret raw; }; nil }");
  expect_error "typed store lease" "escapes through a store"
    (body
       "let p = rc new Node; let mut void* escaped = nil; unsafe with p as \
        void* raw { escaped = raw; };");
  expect_error "typed scalar lease" "only be cast to raw pointer"
    (body "let p = rc new Node; unsafe with p as i64 raw { raw; };");
  expect_error "typed managed lease" "casts cannot erase"
    (body "let p = rc new Node; unsafe with p as rc Node* raw { raw; };");
  expect_error "typed free lease" "lease cannot be freed"
    (body "let p = rc new Node; unsafe with p as void* raw { free raw; };");
  expect_error "managed foreign" "foreign managed signatures"
    (prefix
   ^ "pub impure fn external(rc Node* p) -> void; pub impure fn sut() -> i32 \
      {0}");
  expect_error "safe raw call" "requires unsafe with"
    (prefix
   ^ "pub impure fn external(Node* p) -> void; pub impure fn sut() -> i32 { \
      let p = rc new Node; with p as raw { external(raw); }; 0 }");
  expect_error "parameter shadow" "shadowing managed bindings"
    "pub impure fn bad(rc i32* p) -> i32 { let p = 1; p }";
  expect_error "managed enum" "managed enum payloads"
    "type E = enum { Has(rc i32*), Empty }; pub fn sut() -> i32 {0}";
  expect_error "managed foreign return" "foreign managed signatures"
    "pub impure fn external() -> gc i32*; pub fn sut() -> i32 {0}";
  expect_error "RC mixed field" "mixed managed heaps"
    "type Mixed = struct { gc i32* child; }; pub impure fn sut() -> i32 { let \
     p = rc new Mixed; 0 }";
  expect_error "GC global" "managed globals"
    "state gc i32* p = nil; pub fn sut() -> i32 {0}";
  List.iter
    (fun (label, needle, expression) ->
      assert_true label
        (List.exists
           (fun (d : Analysis.diagnostic) ->
             d.category = Analysis.Semantic && string_contains d.message needle)
           (errors
              ("fn plus(i32 x) -> i32 { x + 1 } pub impure fn sut() -> i32 { "
             ^ expression ^ " 0 }"))))
    [
      ( "function arithmetic remains rejected",
        "binary arithmetic requires numeric operands",
        "let bad = plus + 1;" );
      ( "incompatible function casts remain rejected",
        "incompatible cast",
        "let bad = as<Function<(i32, i32) -> i32> >(plus);" );
    ];
  List.iter
    (fun (label, target) ->
      assert_true label
        (List.exists
           (fun (d : Analysis.diagnostic) ->
             d.category = Analysis.Semantic
             && string_contains d.message "strong GC/RC handle")
           (errors
              ("fn f(i32 x) -> i32 {x} pub impure fn sut() -> i32 {" ^ target
             ^ " 0 }"))))
    [
      ("weak mutation", "let weak rc i32* p = nil; p := 7;");
      ("string mutation", "let str p = \"x\"; p := 7;");
      ("function mutation", "let p = f; p := f;");
    ];
  assert_true "both join branches restore a moved handle"
    (errors
       (body
          "let mut p = rc new Node; let q = move p; if 1 == 1 { p = rc new \
           Node; } else { p = rc new Node; }; p->value;")
    = [])

let harness =
  {|
#define _POSIX_C_SOURCE 200112L
#include <errno.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <pthread.h>
#include <stdatomic.h>
extern int sut(void);
extern size_t __haven_gc_live_objects(void);
extern size_t __haven_rc_live_objects(void);
extern void __haven_gc_collect(void);
extern void *__haven_managed_alloc(size_t,size_t,size_t,void (*)(void*,int),int);
void check_gc(int n) { if (__haven_gc_live_objects() != (size_t)n) { fprintf(stderr,"GC %zu != %d\n",__haven_gc_live_objects(),n); abort(); } }
void check_rc(int n) { if (__haven_rc_live_objects() != (size_t)n) { fprintf(stderr,"RC %zu != %d\n",__haven_rc_live_objects(),n); abort(); } }
extern size_t __haven_gc_test_relocate(void);
extern size_t __haven_gc_test_pins(void);
void check_pins(int n) { if (__haven_gc_test_pins() != (size_t)n) abort(); }
int relocate(void) { return (int)__haven_gc_test_relocate(); }
static uintptr_t remembered[4];
void remember_pointer(void *p, int slot) { remembered[slot] = (uintptr_t)p; }
void check_pointer(void *p, int slot, int changed) {
  if (((uintptr_t)p != remembered[slot]) != !!changed) abort();
}
static void *tracked_blocks[4096];
static size_t tracked_count;
static void track_block(void *p) {
  if (!p) return;
  for (size_t i=0; i<4096; ++i) if (!tracked_blocks[i]) { tracked_blocks[i]=p; ++tracked_count; return; }
  abort();
}
void haven_test_free(void *p) {
  for (size_t i=0; i<4096; ++i) if (p && tracked_blocks[i]==p) { tracked_blocks[i]=NULL; --tracked_count; break; }
  free(p);
}
void haven_actual_allocation_abort(void);
void __haven_allocation_abort(void) { if (tracked_count) abort(); haven_actual_allocation_abort(); }
void check_blocks(int n) { if (tracked_count != (size_t)n) { fprintf(stderr,"blocks %zu != %d\n",tracked_count,n); abort(); } }
extern void __haven_gc_test_fail_bookkeeping(int);
void fail_bookkeeping(int n) { __haven_gc_test_fail_bookkeeping(n); }
static _Atomic int fail_control_blocks_enabled;
void fail_control_blocks(int enabled) { atomic_store(&fail_control_blocks_enabled, enabled); }
void *haven_test_manual_calloc(size_t count, size_t bytes) {
  if (atomic_load(&fail_control_blocks_enabled)) return NULL;
  return calloc(count, bytes);
}
void *haven_test_calloc(size_t count, size_t bytes) {
  if (atomic_load(&fail_control_blocks_enabled)) return NULL;
  void *p = calloc(count, bytes); track_block(p); return p;
}
static _Atomic int fail_allocations_enabled;
void fail_allocations(int enabled) { atomic_store(&fail_allocations_enabled, enabled); }
int haven_test_posix_memalign(void **out, size_t alignment, size_t bytes) {
  if (atomic_load(&fail_allocations_enabled)) return ENOMEM;
  int result = posix_memalign(out, alignment, bytes);
  if (!result) track_block(*out);
  return result;
}
static int notes;
static int fatal_test;
void fatal_mode(void) { fatal_test=1; }
void cleanup_marker(int n) { if (fatal_test) fprintf(stderr,"cleanup:%d\n",n); }
void rhs_marker(void) { fprintf(stderr,"RHS ran\n"); }
void record(int n) { notes = notes * 10 + n; }
int recorded(void) { int n=notes; notes=0; return n; }
extern void *__haven_downgrade(void*);
extern void *__haven_upgrade(void*);
extern void __haven_rc_unref(void*);
extern void __haven_weak_unref(void*);
static _Atomic int start_upgrade;
static void *race_upgrade(void *weak) {
  while (!atomic_load(&start_upgrade)) {}
  for (int i=0; i<10000; ++i) {
    void *p = __haven_upgrade(weak);
    if (p) __haven_rc_unref(p);
  }
  return NULL;
}
static void weak_race(void) {
  void *owner = __haven_managed_alloc(8,8,1,NULL,0);
  if (!owner) abort();
  void *weak = __haven_downgrade(owner);
  pthread_t a,b;
  if (pthread_create(&a,NULL,race_upgrade,weak) || pthread_create(&b,NULL,race_upgrade,weak)) abort();
  atomic_store(&start_upgrade,1);
  __haven_rc_unref(owner);
  pthread_join(a,NULL); pthread_join(b,NULL);
  if (__haven_upgrade(weak)) abort();
  __haven_weak_unref(weak); check_rc(0);
}
int main(void) {
  weak_race();
  if (__haven_managed_alloc(SIZE_MAX,8,2,NULL,1)) abort();
  void *aligned = __haven_managed_alloc(32,64,3,NULL,1);
  extern void *__haven_gc_pin(void*);
  extern void __haven_gc_unpin(void*);
  if (!aligned) abort();
  void *payload = __haven_gc_pin(aligned);
  if ((uintptr_t)payload % 64) abort();
  for (size_t i=0; i<96; ++i) if (((unsigned char *)payload)[i]) abort();
  __haven_gc_unpin(aligned);
  extern void __haven_gc_unref(void*);
  __haven_gc_unref(aligned); __haven_gc_collect(); check_gc(0);
  int result = sut();
  check_pins(0);
  __haven_gc_collect(); check_gc(0); check_rc(0); check_blocks(0);
  return result;
}
|}

let external_checks =
  "pub impure fn check_gc(i32 n) -> void; pub impure fn check_rc(i32 n) -> void;\n"

let cases =
  [
    ( "stable_handles",
      external_checks
      ^ {|
type GNode = struct { i32 value; gc GNode* child; };
pub impure fn check_pins(i32 n) -> void;
pub impure fn relocate() -> i32;
pub impure fn remember_pointer(void* p, i32 slot) -> void;
pub impure fn check_pointer(void* p, i32 slot, i32 changed) -> void;
pub impure fn fail_allocations(i32 n) -> void;
impure fn leave(gc GNode* p) -> i32 {
  with p as a { with p as b { check_pins(2); ret 17; }; }; 0
}
pub impure fn sut() -> i32 {
  {
    let mut root = gc new! GNode;
    root->value = 11; root->child = gc new! GNode;
    root->child->value = 23;
    let copy = root;
    unsafe with root as void* raw { remember_pointer(raw, 0); };
    if relocate() != 2 { ret 1; };
    if root != copy || copy->value != 11 || copy->child->value != 23 { ret 2; };
    fail_allocations(1); if relocate() != 0 { ret 11; }; fail_allocations(0);
    if copy->value != 11 || copy->child->value != 23 { ret 12; };
    unsafe with copy as void* raw { check_pointer(raw, 0, 1); };
    root = nil; gc_collect(); check_gc(2);
    let mut edge = copy->child;
    copy->child = nil; gc_collect(); check_gc(2);
    if relocate() != 2 || edge->value != 23 { ret 3; };
    edge = nil; gc_collect(); check_gc(1);
    if leave(copy) != 17 { ret 4; }; check_pins(0);
    unsafe with copy as a {
      remember_pointer(as<void*>(a), 0);
      with copy as b { check_pins(2); if relocate() != 0 { ret 5; }; };
      check_pins(1); gc_collect(); check_pointer(as<void*>(a), 0, 0);
      if a->value != 11 { ret 6; };
    }; check_pins(0);
    if relocate() != 1 { ret 7; };
    unsafe with copy as a { check_pointer(as<void*>(a), 0, 1); };
    iter each i of 0:3 {
      with copy as a { if i == 1 { continue; }; if i == 2 { break; }; };
    }; check_pins(0);
    let moved = move root;
    if moved != nil { ret 8; };
    let gc GNode* empty = nil;
    with copy as live, empty as missing { if missing != nil { ret 13; }; check_pins(1); };
    check_pins(0);
  }; gc_collect(); check_gc(0);
  {
    let mut a = gc new! i32[3]; a[0] = 31; a[2] = 47;
    let b = a; a = nil; gc_collect();
    if relocate() != 1 || b[0] != 31 || b[2] != 47 { ret 9; };
  }; gc_collect(); check_gc(0);
  {
    let mut p = gc new! GNode;
    with p as raw { p = nil; gc_collect(); if relocate() != 0 { ret 10; }; raw->value = 37; };
  }; gc_collect(); check_gc(0);
  0
}
|}
    );
    ( "destination_lifetime",
      prefix ^ external_checks
      ^ {|
type GNode = struct { i32 value; gc GNode* child; };
pub impure fn relocate() -> i32;
pub impure fn check_pins(i32 n) -> void;
impure fn exit_rhs() -> i32 {
  let mut p = gc new! i32;
  p := { p = nil; gc_collect(); if relocate() != 0 { ret 2; }; ret 17; 0 };
  0
}
pub impure fn sut() -> i32 {
  {
    let mut p = rc new! i32; p := { p = nil; check_rc(1); 7 }; check_rc(0);
    let mut g = gc new! i32; g := { g = nil; gc_collect(); check_gc(1); if relocate() != 0 { ret 1; }; 7 };
    check_pins(0); gc_collect(); check_gc(0);
  };
  {
    let mut p = rc new! Node; p->value = { p = nil; check_rc(1); 13 }; check_rc(0);
    let mut g = gc new! GNode; g->value = { g = nil; gc_collect(); check_gc(1); if relocate() != 0 { ret 2; }; 13 };
    check_pins(0); gc_collect(); check_gc(0);
  };
  {
    let mut p = rc new! i32[2]; p[{ p = nil; check_rc(1); 1 }] = 19; check_rc(0);
    let mut g = gc new! i32[2]; g[1] = { g = nil; gc_collect(); if relocate() != 0 { ret 3; }; 23 };
    check_pins(0); gc_collect(); check_gc(0);
  };
  {
    let p = gc new! GNode; p->child = gc new! GNode;
    p->child->value = { p->child = nil; gc_collect(); check_gc(2); if relocate() != 1 { ret 4; }; 29 };
    gc_collect(); check_gc(1);
    let r = rc new! Node; r->child = rc new! Node;
    r->child->value = { r->child = nil; check_rc(2); 29 }; check_rc(1);
  }; gc_collect(); check_gc(0); check_rc(0);
  {
    let p = gc new! GNode; p->child = gc new! GNode;
    p->child = p->child; gc_collect();
    if relocate() != 2 { ret 5; }; check_gc(2);
    p->child = nil; gc_collect(); check_gc(1);
    let r = rc new! Node; r->child = rc new! Node;
    r->child = r->child; check_rc(2); r->child = nil; check_rc(1);
    let gp = gc new! i32*; gp := nil;
    let fp = gc new! Function<(i32) -> i32>; fp := nil;
    let rp = rc new! rc i32*; rp := rc new! i32; rp := load rp; rp := nil;
  }; gc_collect(); check_gc(0); check_rc(0);
  {
    let mut r = rc new! i32; let old_r = r;
    r := { r = rc new! i32; 41 };
    if (load old_r) != 41 || (load r) != 0 { ret 7; };
    let mut g = gc new! i32; let old_g = g;
    g := { g = gc new! i32; gc_collect(); relocate(); 43 };
    if (load old_g) != 43 || (load g) != 0 { ret 8; };
  }; gc_collect(); check_gc(0); check_rc(0);
  {
    let mut r = rc new! i32;
    r := { let moved = move r; check_rc(1); 47 }; check_rc(0);
    let mut g = gc new! i32;
    g := { let moved = move g; gc_collect(); if relocate() != 0 { ret 9; }; 53 };
    check_pins(0); gc_collect(); check_gc(0);
  };
  {
    let c = rc new! Node; let mut p = rc new! Node; p->child = c;
    p->child = { p = nil; c }; check_rc(1);
    let child_g = gc new! GNode; let mut gp = gc new! GNode; gp->child = child_g;
    gp->child = { gp = nil; gc_collect(); relocate(); child_g };
    gc_collect(); check_gc(1);
  }; gc_collect(); check_gc(0); check_rc(0);
  if exit_rhs() != 17 { ret 6; }; check_pins(0); gc_collect(); check_gc(0);
  0
}
|}
    );
    ( "allocation_policy",
      external_checks
      ^ {|
type Build = struct { i32 value; };
type Auto = struct { i32 value; };
extend Build with { construct(i32 n) { self->value = n; } }
extend Auto with { construct { self->value = 33; } }
pub impure fn fail_allocations(i32 n) -> void;
pub impure fn fail_control_blocks(i32 n) -> void;
pub impure fn fail_bookkeeping(i32 n) -> void;
pub impure fn check_blocks(i32 n) -> void;
pub impure fn sut() -> i32 {
  {
    let mut m = new! i32[2]; defer free m; m[1] = 7;
    let r = rc new! (as<i32>(11)); let g = gc new! (as<i32>(13));
    let b = rc new! Build(17); let a = rc new! Auto[2];
    if b->value != 17 || a[0].value != 33 || a[1].value != 33 { ret 9; };
    if m[1] != 7 || (load r) != 11 || (load g) != 13 { ret 1; };
  }; gc_collect(); check_gc(0); check_rc(0);
  fail_control_blocks(1);
  let g = gc new i32; let r = rc new i32;
  fail_control_blocks(0);
  if g != nil || r != nil { ret 2; }; check_gc(0); check_rc(0);
  fail_allocations(1);
  let g2 = gc new i32[3]; let r2 = rc new (as<i32>(3));
  fail_allocations(0);
  if g2 != nil || r2 != nil { ret 3; }; check_gc(0); check_rc(0); check_blocks(0);
  fail_bookkeeping(1); let g3 = gc new i32[3]; fail_bookkeeping(0);
  if g3 != nil { ret 4; }; check_gc(0); check_blocks(0);
  fail_control_blocks(1); let manual = new i32[2]; fail_control_blocks(0);
  if manual != nil { free manual; ret 5; }; check_blocks(0);
  0
}
|}
    );
    ( "function_values",
      prefix ^ external_checks
      ^ {|
pub impure fn record(i32 code) -> void;
pub impure fn recorded() -> i32;
pub impure fn fail_allocations(i32 enabled) -> void;
type Unary = Function<(i32) -> i32>;
type OwnerCall = Function<(rc Node*) -> rc Node*>;
type Signal = Function<() -> void>;
type Callbacks = struct { Unary apply; Unary[2] steps; rc Node* child; };
type Plain = struct { Unary apply; Unary[2] steps; };
type Traced = struct { Unary apply; gc Traced* child; };
extend Callbacks with { destruct { record(self->apply(3)); } }
fn plus(i32 x) -> i32 { x + 1 }
fn twice(i32 x) -> i32 { x * 2 }
impure fn identity(rc Node* child) -> rc Node* { child }
impure fn ping() -> void { record(1); }
pub impure fn sut() -> i32 {
  let mut Unary escaped = plus;
  {
    let mut owner = rc new (plus);
    if owner == nil { ret 1; };
    let alias = owner;
    escaped = load owner;
    owner = nil;
    if escaped(6) != 7 || (load alias)(7) != 8 { ret 2; };
    check_rc(1);
  }; check_rc(0);
  // Function values do not own their code address; the loaded copy outlives its slot.
  if escaped(8) != 9 { ret 3; };
  {
    let mut callbacks = rc new Callbacks;
    if callbacks == nil || callbacks->apply != nil { ret 4; };
    callbacks->apply = plus;
    callbacks->steps[0] = plus;
    callbacks->steps[1] = twice;
    callbacks->child = rc new Node;
    if callbacks->child == nil { ret 5; };
    callbacks->child->value = 11;
    let copied = load callbacks;
    let copy_owner = rc new (copied);
    if copy_owner == nil { ret 6; };
    let f = copy_owner->steps[1];
    if f(copy_owner->apply(4)) != 10 { ret 7; };
    check_rc(3);
    fail_allocations(1);
    let failed = rc new (copied);
    fail_allocations(0);
    if failed != nil { ret 8; }; check_rc(3);
    callbacks = nil;
    if copy_owner->child->value != 11 || copied.steps[0](6) != 7 { ret 9; };
    check_rc(2);
  }; check_rc(0);
  if recorded() != 44 { ret 10; };
  {
    let callback = rc new (identity);
    let node = rc new Node;
    if callback == nil || node == nil { ret 11; };
    node->value = 12;
    let OwnerCall indirect = load callback;
    let result = indirect(node);
    if result->value != 12 { ret 12; }; check_rc(2);
  }; check_rc(0);
  {
    let signal = rc new (ping);
    if signal == nil { ret 21; };
    let Signal notify = load signal;
    notify(); if recorded() != 1 { ret 22; };
  }; check_rc(0);
  {
    let mut array = rc new Unary[2];
    if array == nil || array[0] != nil || array[1] != nil { ret 13; };
    array[0] = plus; array[1] = twice;
    if array[1](array[0](4)) != 10 { ret 14; };
  }; check_rc(0);
  {
    let mut p = gc new Unary;
    let root = gc new Traced;
    if p == nil || root == nil || (load p) != nil { ret 15; };
    p := twice;
    root->apply = plus; root->child = gc new Traced;
    if root->child == nil { ret 16; };
    root->child->apply = twice;
    gc_collect(); check_gc(3);
    let f = load p;
    if f(root->apply(4)) != 10 || root->child->apply(3) != 6 { ret 17; };
  }; gc_collect(); check_gc(0);
  let manual = new Plain;
  if manual == nil { ret 18; };
  defer free manual;
  if manual->apply != nil { ret 19; };
  manual->apply = plus; manual->steps[0] = plus; manual->steps[1] = twice;
  if manual->steps[1](manual->apply(4)) != 10 { ret 20; };
  0
}
|}
    );
    ( "rc_lifecycle",
      prefix ^ external_checks
      ^ {|
pub impure fn record(i32 code) -> void;
pub impure fn recorded() -> i32;
pub impure fn fail_allocations(i32 enabled) -> void;
type Inline = struct { i32 value; };
extend Inline with {
  construct { self->value = 9; record(1); }
  destruct { record(4); }
}
type Parent = struct { Inline inline_value; rc Node* child; };
extend Parent with {
  construct(rc Node* child) {
    if self->child != nil || self->inline_value.value != 9 { record(9); };
    self->child = child; record(2);
  }
  destruct { record(3); }
}
pub impure fn sut() -> i32 {
  {
    let child = rc new Node;
    fail_allocations(1);
    let failed = rc new Parent(child);
    fail_allocations(0);
    if failed != nil || recorded() != 0 { ret 1; }; check_rc(1);
    let parent = rc new Parent(child);
    if recorded() != 12 { ret 2; }; check_rc(2);
    fail_allocations(1);
    let failed_copy = rc new (load parent);
    fail_allocations(0);
    if failed_copy != nil { ret 3; }; check_rc(2);
    let copy = rc new (load parent);
    if copy == nil || copy->inline_value.value != 9 { ret 4; };
    check_rc(3);
  }; check_rc(0); if recorded() != 3434 { ret 5; };
  { let array = rc new Inline[3]; if array == nil { ret 6; }; };
  if recorded() != 111444 { ret 7; }; check_rc(0);
  0
}
|}
    );
    ( "rc_graph",
      prefix ^ external_checks
      ^ {|
impure fn pass(rc Node* p) -> rc Node* { p }
impure fn partial(i32 fail) -> rc Node* {
  let p = rc new Node; p->child = rc new Node;
  if fail == 1 { ret nil; }; p
}
pub impure fn sut() -> i32 {
  { let p = rc new Node; p->child = rc new Node;
    let mut c = p->child; c->parent = downgrade p;
    let w = downgrade c; let mut q = pass(c); q = q;
    let r = pass(move q); q = upgrade w;
    check_rc(2);
    with p as raw, c as child { raw->value = 7; child->value = 3; };
    if p->value + c->value != 10 { ret 1; };
  }; check_rc(0);
  let empty = partial(1); if empty != nil { ret 2; }; check_rc(0);
  { let mut a = rc new Node[4]; a[3].value = 11; if a[3].value != 11 { ret 3; }; };
  check_rc(0); 0
}
|}
    );
    ( "weak_expiry",
      prefix ^ external_checks
      ^ {|
impure fn make_weak() -> weak rc Node* { let p = rc new Node; downgrade p }
pub impure fn sut() -> i32 {
  let w = make_weak(); check_rc(0);
  let dead = upgrade w; if dead != nil { ret 1; };
  { let p = rc new Node; let q = downgrade p; let live = upgrade q;
    if live == nil { ret 2; }; check_rc(1);
  }; check_rc(0); 0
}
|}
    );
    ( "gc_cycles",
      external_checks
      ^ {|
type Node = struct { i32 value; gc Node* next; };
type Pair = struct { gc Node* node; };
impure fn keep(gc Node* p) -> gc Node* { gc_collect(); p }
impure fn wrap(gc Node* p) -> Pair { let Pair result = { p }; result }
impure fn child(gc Node* p) -> gc Node* { if p->next != nil { ret p->next; }; nil }
pub impure fn sut() -> i32 {
  { let a = gc new Node; let b = gc new Node; a->next = b; b->next = a;
    gc_collect(); check_gc(2); let alias = keep(a); let pair = wrap(a); let returned = child(a); gc_collect(); check_gc(2);
  }; gc_collect(); check_gc(0);
  { let a = gc new Node; a->next = gc new Node;
    let child = move a->next; gc_collect(); check_gc(2);
    a->value = 5; child->value = 8; if child->value != 8 { ret 1; };
    with child as raw { gc_collect(); if raw->value != 8 { ret 2; }; };
  }; gc_collect(); check_gc(0);
  { let mut p = gc new Node; p->next = gc new Node;
    let alias = p->next; p->next = p->next; gc_collect(); check_gc(2);
    p->next = nil; p = gc new Node; gc_collect(); check_gc(2);
    if alias == nil { ret 3; };
  }; gc_collect(); check_gc(0);
  { let mut nodes = gc new Node[3]; nodes[0].next = gc new Node; gc_collect(); check_gc(2); };
  gc_collect(); check_gc(0); 0
}
|}
    );
    ( "exits",
      prefix ^ external_checks
      ^ {|
pub impure fn record(i32 code) -> void;
pub impure fn recorded() -> i32;
impure fn lexical(i32 stop) -> i32 {
  defer record(1);
  { defer record(2); if stop == 1 { ret 0; }; };
  record(3); 0
}
impure fn early(i32 n) -> i32 {
  let p = rc new Node;
  let raw = new i32[24]; defer free raw;
  defer { p->value = 12; };
  { let q = rc new Node; if n == 1 { ret 7; }; };
  8
}
impure fn partial_lease() -> i32 {
  let p = rc new Node; let rc Node* empty = nil;
  with p as raw, empty as missing { if missing == nil { ret 7; }; };
  8
}
pub impure fn sut() -> i32 {
  if partial_lease() != 7 { ret 12; }; check_rc(0);
  lexical(1); if recorded() != 21 { ret 8; };
  lexical(0); if recorded() != 231 { ret 9; };
  if early(1) != 7 { ret 1; }; check_rc(0);
  if early(0) != 8 { ret 2; }; check_rc(0);
  iter each i of 0:4 {
    let p = rc new Node; defer record(4);
    let mut raw = new i32[24]; defer free raw;
    if raw[0] != 0 || raw[23] != 0 { ret 11; };
    raw[23] = 7;
    if i == 1 { continue; };
    if i == 3 { break; };
    if raw[23] != 7 { ret 3; };
  }; check_rc(0); if recorded() != 4444 { ret 10; };
  0
}
|}
    );
    ( "gc_threshold",
      external_checks
      ^ {|
pub impure fn sut() -> i32 {
  iter each i of 0:2047 { let p = gc new i32[256]; };
  check_gc(1024); gc_collect(); check_gc(0);
  { let mut parent = gc new i32[256]; parent[255] = 19;
    iter each i of 0:2047 { let temporary = gc new i32[256]; };
    if parent[255] != 19 { ret 1; };
  }; gc_collect(); check_gc(0); 0
}
|}
    );
  ]

let run_case temp (name, text) opt =
  let source = Filename.concat temp (name ^ ".hv") in
  let object_file = Filename.concat temp (name ^ ".o") in
  let exe = Filename.concat temp name in
  write_file source text;
  Test_rc.compile_case_to_object ~source ~output_path:object_file opt;
  let args =
    [
      "-std=c11";
      "-pthread";
      "-O2";
      object_file;
      Filename.concat temp "runtime.c";
      Filename.concat temp "harness.c";
      "-o";
      exe;
    ]
  in
  Test_rc.require_success ("link memory " ^ name)
    (Test_rc.run_command_capture ~prog:"cc" ~args);
  Test_rc.require_success ("run memory " ^ name)
    (Test_rc.run_command_capture ~prog:exe ~args:[])

let fatal_cases =
  [
    ( "abort_manual",
      "Haven: allocation failed",
      false,
      "fail_control_blocks(1); let p = new! i32[2];" );
    ( "abort_gc_payload",
      "Haven: allocation failed",
      false,
      "fail_allocations(1); let p = gc new! i32[3];" );
    ( "abort_gc_control",
      "Haven: allocation failed",
      false,
      "fail_control_blocks(1); let p = gc new! i32;" );
    ( "abort_gc_bookkeeping",
      "Haven: allocation failed",
      false,
      "fail_bookkeeping(1); let p = gc new! i32;" );
    ( "abort_rc_payload",
      "Haven: allocation failed",
      false,
      "fail_allocations(1); let p = rc new! (as<i32>(7));" );
    ( "abort_rc_control",
      "Haven: allocation failed",
      false,
      "fail_control_blocks(1); let p = rc new! i32[3];" );
    ( "abort_rc_value_cleanup",
      "Haven: allocation failed",
      true,
      "let child = rc new! Child; fail_allocations(1); let p = rc new! (move \
       child);" );
    ( "abort_rc_constructor_cleanup",
      "Haven: allocation failed",
      true,
      "let child = rc new! Child; fail_allocations(1); let p = rc new! \
       Parent(move child);" );
    ( "nil_gc",
      "Haven: nil dereference",
      false,
      "let gc i32* p = nil; p := { rhs_marker(); 7 };" );
    ( "nil_rc",
      "Haven: nil dereference",
      false,
      "let rc i32* p = nil; p := { rhs_marker(); 7 };" );
    ( "nil_raw",
      "Haven: nil dereference",
      false,
      "let i32* p = nil; p := { rhs_marker(); 7 };" );
  ]

let run_fatal_case temp opt (name, message, cleanup, body) =
  let source = Filename.concat temp (name ^ ".hv") in
  let object_file = Filename.concat temp (name ^ ".o") in
  let exe = Filename.concat temp name in
  write_file source
    ({|pub impure fn fail_allocations(i32 n) -> void;
pub impure fn fail_control_blocks(i32 n) -> void;
pub impure fn fail_bookkeeping(i32 n) -> void;
pub impure fn fatal_mode() -> void;
pub impure fn cleanup_marker(i32 n) -> void;
pub impure fn rhs_marker() -> void;
type Child = struct { i32 value; };
type Parent = struct { rc Child* child; };
extend Child with { destruct { cleanup_marker(42); } }
extend Parent with { construct(rc Child* p) { cleanup_marker(91); self->child = p; } }
pub impure fn sut() -> i32 { fatal_mode(); defer cleanup_marker(99); |}
   ^ body ^ " 0 }");
  Test_rc.compile_case_to_object ~source ~output_path:object_file opt;
  Test_rc.require_success ("link " ^ name)
    (Test_rc.run_command_capture ~prog:"cc"
       ~args:
         [
           "-std=c11";
           "-pthread";
           "-O2";
           object_file;
           Filename.concat temp "runtime.c";
           Filename.concat temp "harness.c";
           "-o";
           exe;
         ]);
  let result = Test_rc.run_command_capture ~prog:exe ~args:[] in
  assert_true (name ^ " must abort")
    (match result.status with
    | Unix.WSIGNALED n -> n = Sys.sigabrt
    | _ -> false);
  assert_true (name ^ " diagnostic") (string_contains result.output message);
  assert_true
    (name ^ " failed allocation must not run constructor")
    (not (string_contains result.output "cleanup:91"));
  assert_true
    (name ^ " nil target must reject before RHS")
    (not (string_contains result.output "RHS ran"));
  assert_true
    (name ^ " abort does not unwind defers")
    (not (string_contains result.output "cleanup:99"));
  if cleanup then
    assert_true
      (name ^ " acquired argument cleanup")
      (string_contains result.output "cleanup:42")

let run () =
  negatives ();
  let overflow =
    Analysis.Pipeline.run_cst
      (Haven.Parser.parse_string
         "pub impure fn sut() -> i32 { let p = new i64[1152921504606846976]; 0 \
          }")
  in
  (try
     ignore (Llvm_ir.compile overflow);
     failwith "typed array allocation overflow was accepted"
   with Llvm_ir.Error (_, message) ->
     assert_true "array overflow diagnostic"
       (string_contains message "overflows"));
  with_temp_dir "haven-memory-test" (fun temp ->
      write_file
        (Filename.concat temp "runtime.c")
        ("#define HAVEN_MEMORY_TESTING 1\n\
          #define __haven_allocation_abort haven_actual_allocation_abort\n\
          #define calloc haven_test_calloc\n\
          #define free haven_test_free\n\
          #define posix_memalign haven_test_posix_memalign\n"
       ^ Haven.Ast.Memory_runtime.source);
      write_file (Filename.concat temp "harness.c") harness;
      List.iter
        (fun opt ->
          List.iter
            (fun ((name, _) as case) ->
              if
                name = "function_values"
                || List.mem opt [ Llvm_ir.O0; Llvm_ir.O2; Llvm_ir.O3 ]
              then run_case temp case opt)
            cases)
        [ Llvm_ir.Os; Llvm_ir.O0; Llvm_ir.O1; Llvm_ir.O2; Llvm_ir.O3 ];
      List.iter
        (fun opt -> List.iter (run_fatal_case temp opt) fatal_cases)
        [ Llvm_ir.O0; Llvm_ir.O2 ]);
  let aligned_manual =
    Analysis.Pipeline.run_cst
      (Haven.Parser.parse_string
         "pub impure fn sut() -> i32 { let p = new fvec8; free p; 0 }")
  in
  (try
     ignore (Llvm_ir.compile aligned_manual);
     failwith "over-aligned manual allocation was accepted"
   with Llvm_ir.Error (_, message) ->
     assert_true "manual alignment diagnostic"
       (string_contains message "over-aligned"));
  let pipeline =
    Analysis.Pipeline.run_cst
      (Haven.Parser.parse_string "pub fn sut() -> i32 { 7 }")
  in
  let ir = Llvm.string_of_llmodule (Llvm_ir.compile pipeline).llmodule in
  assert_true "plain programs must not depend on managed helpers"
    ((not (string_contains ir "__haven_managed_alloc"))
    && (not (string_contains ir "__haven_gc_ref"))
    && not (string_contains ir "__haven_rc_ref"))
