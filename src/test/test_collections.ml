open Test_support
module Llvm_ir = Haven.Ast.Llvm_ir

let helpers =
  "pub impure fn check_gc(i32 n) -> void; pub impure fn check_rc(i32 n) -> \
   void; pub impure fn fail_allocations(i32 n) -> void; pub impure fn \
   fail_control_blocks(i32 n) -> void; pub impure fn relocate() -> i32; pub \
   impure fn relocate_headers() -> i32; pub impure fn relocate_buffers() -> \
   i32; pub impure fn relocating_index() -> i32; pub impure fn check_pins(i32 \
   n) -> void; pub impure fn check_manual(i32 n) -> void; pub impure fn \
   bad_utf8() -> cstr; pub impure fn fail_buffers(i32 n) -> void; pub impure \
   fn utf8_payload() -> u8*; pub impure fn utf8_embedded() -> u8*; pub impure \
   fn utf8_bad_tail() -> u8*; pub impure fn utf8_valid_tail() -> u8*; pub \
   impure fn utf8_overwrite() -> void;\n"

let cases =
  [
    ( "partial_failure",
      {|pub impure fn sut()->i32 {
 {let l=rc new! list i32;append(l,4);fail_buffers(1);
  let raw=new str("hello");let r=rc new str("hello");let g=gc new str("hello");
  let c=gc new list i32(l);fail_buffers(0);
  if raw!=nil || r!=nil || g!=nil || c!=nil || l[0]!=4 {ret 1;};
  check_manual(0);check_rc(2);gc_collect();check_gc(0);
 };check_rc(0);0 }|}
    );
    ( "element_destructor",
      {|type Node=struct {i32 value;};
 pub impure fn record(i32 n)->void;pub impure fn recorded()->i32;
 extend Node with { destruct { record(self->value); } }
 pub impure fn sut()->i32 {
 {let p=rc new! Node;p->value=7;let l=rc new! list::<rc Node*>;
  append(l,p);append(l,p);reserve(l,20);let c=rc new! list::<rc Node*>(l);
 };check_rc(0);if recorded()!=7 {ret 1;};0 }|}
    );
    ( "list_pod",
      {|pub impure fn sut() -> i32 {
 { let l=new! list i32; let alias=l; let raw_moved=move l; defer free raw_moved;
   if !append(alias,7) || length(alias)!=1 || alias[0]!=7 { ret 1; };
   if !reserve(alias,40) || !set(alias,0,9) || alias[0]!=9 { ret 2; };
   let c=rc new! list i32(alias); if !set(c,0,8) || c[0]!=8 || alias[0]!=9 { ret 3; };
   let g=gc new! list i32(c); if g[0]!=8 || get_or(g,99,5)!=5 { ret 4; };
   let moved=move g; if moved[0]!=8 { ret 5; };
   if reserve(c,as<u64>(-1)) || c[0]!=8 || length(c)!=1 { ret 6; };
 }; check_manual(0); check_rc(0); gc_collect();check_gc(0);0 }|}
    );
    ( "list_nil",
      {|pub impure fn sut() -> i32 {
 let cstr bytes=nil; if length(bytes)!=0 {ret 2;};
 let rc list::<i32>* l=nil;
 if append(l,1) || reserve(l,0) || set(l,0,1) || length(l)!=0 || get_or(l,0,9)!=9 {ret 1;};0 }|}
    );
    ( "rc_elements",
      {|type Node=struct {i32 value;}; pub impure fn sut()->i32 {
 { let p=rc new! Node; p->value=7;
   let l=rc new! list::<rc Node*>; if !append(l,p) {ret 1;};
   let c=rc new! list::<rc Node*>(l); let got=get_or(c,0,nil);
   got->value=9; if l[0]->value!=9 {ret 2;};
   if !reserve(l,33) || l[0]->value!=9 {ret 3;};
   if !set(l,0,nil) || c[0]->value!=9 {ret 4;};
   let missing=get_or(l,99,p); if missing->value!=9 {ret 5;};
 };check_rc(0);0 }|}
    );
    ( "gc_relocation",
      {|type Node=struct {gc Node* next; i32 value;}; pub impure fn sut()->i32 {
 {let l=gc new! list i32; append(l,7);
  if relocate_headers()!=1 || relocate_buffers()!=1 || l[0]!=7 {ret 1;};
  if l[relocating_index()]!=7 {ret 2;};
  let alias=l; reserve(alias,40); relocate(); if l[0]!=7 {ret 3;};
 };gc_collect();check_gc(0);
 {let mut p=gc new! Node; p->next=p; p->value=4;
  let l=gc new! list::<gc Node*>; append(l,p);
  let c=gc new! list::<gc Node*>(l); p=nil; relocate();gc_collect();
  if c[0]->value!=4 {ret 4;};set(l,0,nil);set(c,0,nil);
 };gc_collect();check_gc(0);0 }|}
    );
    ( "append_failure",
      {|type Node=struct {i32 value;}; pub impure fn sut()->i32 {
 {let p=rc new! Node;p->value=17;let l=rc new! list::<rc Node*>;
  reserve(l,1);append(l,p);fail_buffers(1);let ok=append(l,p);fail_buffers(0);
  if ok || length(l)!=1 || l[0]->value!=17 {ret 1;};check_rc(3);
 };check_rc(0);0 }|}
    );
    ( "growth_failure",
      {|pub impure fn sut()->i32 {
 {let raw=new! list i32; defer free raw; append(raw,11); fail_control_blocks(1);
  if reserve(raw,99) {ret 1;}; fail_control_blocks(0);
  if raw[0]!=11 || length(raw)!=1 {ret 2;};};
 {let r=rc new! list i32; append(r,12); fail_allocations(1);
  if reserve(r,99) {ret 3;}; fail_allocations(0);
  if r[0]!=12 || length(r)!=1 {ret 4;};};
 {let g=gc new! list i32; append(g,13); fail_allocations(1);
  if reserve(g,99) {ret 5;}; fail_allocations(0);
  if g[0]!=13 || length(g)!=1 {ret 6;};};
 check_manual(0);check_rc(0);gc_collect();check_gc(0);0 }|}
    );
    ( "immutable_text",
      {|pub impure fn sut()->i32 {
 let literal="A😀é"; if length(literal)!=3 || literal[1]!=128512 {ret 1;};
 {let r=rc new! str(literal); let alias=r; let g=gc new! str(r);
  if length(g)!=3 || g[2]!=233 {ret 2;}; relocate(); if g[1]!=128512 {ret 3;};
  unsafe with g as view {check_pins(2);relocate();if view[1]!=128512 {ret 4;};};check_pins(0);
  let bytes=gc_str_to_utf8(g); let back=rc_str_from_utf8(bytes);
  if bytes==nil || back==nil || back[2]!=233 || length(bytes)!=7 {ret 5;};
  let copied=new! str(back);defer free copied;if copied[1]!=128512 {ret 6;};
  let empty=rc new! cstr; if length(empty)!=0 {ret 7;};
  let bad=rc_str_from_utf8(bad_utf8());if bad!=nil {ret 8;};
  let nul=rc new! str("a\0b");let rejected=rc_str_to_utf8(nul);if rejected!=nil {ret 9;};
 };check_manual(0);check_rc(0);gc_collect();check_gc(0);0 }|}
    );
    ( "bounded_utf8",
      {|pub impure fn sut()->i32 {
 {let bytes=utf8_payload();let s=str_from_utf8(bytes,6);defer free s;
  if s==nil || length(s)!=2 || s[0]!=233 || s[1]!=128512 {ret 1;};
  let embedded=str_from_utf8(utf8_embedded(),3);defer free embedded;
  if embedded==nil || length(embedded)!=3 || embedded[0]!=65 || embedded[1]!=0 || embedded[2]!=66 {ret 2;};
  let tail=utf8_valid_tail();let clipped=str_from_utf8(tail,1);defer free clipped;
  if clipped==nil || length(clipped)!=1 || clipped[0]!=65 {ret 3;};
  if str_from_utf8(utf8_bad_tail(),2)!=nil || str_from_utf8(tail,2)!=nil {ret 4;};
  let u8* nil_bytes=nil;let nil_empty=str_from_utf8(nil_bytes,0);
  let empty_bytes=utf8_payload();let empty=str_from_utf8(empty_bytes,0);defer free empty;
  if nil_empty!=nil || empty==nil || length(empty)!=0 {ret 5;};
  {let r=rc_str_from_utf8(utf8_payload(),6);let g=gc_str_from_utf8(utf8_payload(),6);
   if r==nil || g==nil || r[1]!=128512 || g[0]!=233 {ret 7;};};
  let original=str_from_utf8(utf8_payload(),6);defer free original;
  if str_from_utf8(utf8_payload(),as<u64>(-1))!=nil {ret 8;};
  if original==nil || original[0]!=233 || original[1]!=128512 {ret 6;};
  fail_buffers(1);
  let failed_raw=str_from_utf8(utf8_payload(),6);
  let failed_rc=rc_str_from_utf8(utf8_payload(),6);
  let failed_gc=gc_str_from_utf8(utf8_payload(),6);
  fail_buffers(0);
  if failed_raw!=nil || failed_rc!=nil || failed_gc!=nil {ret 9;};
  utf8_overwrite();
  if original==nil || original[0]!=233 || original[1]!=128512 {ret 6;};
 };check_manual(0);check_rc(0);gc_collect();check_gc(0);0 }|}
    );
    ( "text_ffi",
      {|cimport "stdio.h"; pub impure fn sut()->i32 {
 {let b=gc new! cstr("Hello");unsafe with b as bytes {check_pins(2);relocate();if puts(bytes)<0 {ret 1;};};check_pins(0);};
 gc_collect();check_gc(0);0 }|}
    );
  ]

let negatives () =
  List.iter
    (fun (name, needle, body) ->
      Test_memory.expect_error name needle
        ("pub impure fn sut()->i32 {" ^ body ^ "0}"))
    [
      ("bare list", "bare list values", "let list::<i32> l=zero;");
      ("opaque load", "cannot be loaded", "let l=rc new list i32;let v=load l;");
      ( "element escape",
        "element addresses",
        "let l=new list i32;let p=ref l[0];" );
      ("indexed write", "use set", "let l=rc new list i32;l[0]=1;");
      ( "GC mixed element",
        "mixed managed heaps",
        "let l=gc new list::<rc i32*>;" );
      ( "manual managed element",
        "mixed managed heaps",
        "let l=new list::<rc i32*>;" );
      ( "raw layout cast",
        "representations cannot be cast",
        "let l=new list i32;let v=as<void*>(l);" );
      ("text mutation", "immutable", "let s=rc new str(\"abc\");s[0]=4;");
      ( "text pointer arithmetic",
        "pointer arithmetic",
        "let s=new str;let p=s+1;" );
      ( "lease retain",
        "cannot retain",
        "let s=rc new str;let l=rc new list str;unsafe with s as view \
         {append(l,view);};" );
    ];
  Test_memory.expect_error "foreign opaque owner signature" "opaque"
    "pub fn consume(cstr* owner)->i32;";
  Test_memory.expect_error "foreign Unicode signature" "cstr"
    "pub fn printf(str fmt,*)->i32;";
  let vararg_errors =
    Test_memory.errors
      "pub fn printf(cstr fmt,*)->i32;pub impure fn sut()->i32 {let \
       s=\"hello\";printf(\"%s\",s);0}"
  in
  assert_true "foreign Unicode vararg category and message"
    (List.exists
       (fun (d : Haven.Ast.Analysis.diagnostic) ->
         d.category = Haven.Ast.Analysis.Semantic
         && string_contains d.message "cstr")
       vararg_errors);
  Test_memory.expect_error "text lease return" "escapes through return"
    "pub impure fn bad(rc cstr* p)->cstr {unsafe with p as bytes {ret \
     bytes;};\"\"}";
  let pointer_errors =
    Test_memory.errors
      "pub impure fn sut()->i32 {let cstr* p=nil;let s=str_from_utf8(p,1);0}"
  in
  let pointer_ok =
    List.exists
      (fun (d : Haven.Ast.Analysis.diagnostic) ->
        d.category = Haven.Ast.Analysis.Semantic
        && string_contains d.message "call argument type does not match")
      pointer_errors
  in
  assert_true "bounded UTF-8 rejects wrong pointer type" pointer_ok;
  let encode_errors =
    Test_memory.errors
      "pub impure fn sut()->i32 {let u8* p=nil;let b=str_to_utf8(\"x\",1);0}"
  in
  assert_true "UTF-8 encoding rejects a byte count"
    (List.exists
       (fun (d : Haven.Ast.Analysis.diagnostic) ->
         d.category = Haven.Ast.Analysis.Semantic
         && string_contains d.message "call argument count does not match")
       encode_errors)

let fatal_cases =
  [
    ( "raw_list_abort",
      "Haven: allocation failed",
      "fail_control_blocks(1);let l=new! list i32;" );
    ( "rc_list_abort",
      "Haven: allocation failed",
      "fail_control_blocks(1);let l=rc new! list i32;" );
    ( "gc_list_abort",
      "Haven: allocation failed",
      "fail_control_blocks(1);let l=gc new! list i32;" );
    ( "raw_text_partial_abort",
      "Haven: allocation failed",
      "fail_buffers(1);let t=new! str(\"hello\");" );
    ( "rc_text_partial_abort",
      "Haven: allocation failed",
      "fail_buffers(1);let t=rc new! str(\"hello\");" );
    ( "gc_text_partial_abort",
      "Haven: allocation failed",
      "fail_buffers(1);let t=gc new! str(\"hello\");" );
    ( "list_bounds_abort",
      "Haven: collection index out of bounds",
      "let l=rc new! list i32;let x=l[0];" );
    ( "list_nil_abort",
      "Haven: collection index out of bounds",
      "let gc list::<i32>* l=nil;let x=l[0];" );
    ( "unicode_bounds_abort",
      "Haven: collection index out of bounds",
      "let t=gc new! str(\"a\");let x=t[1];" );
    ( "byte_bounds_abort",
      "Haven: collection index out of bounds",
      "let cstr t=\"a\";let x=t[1];" );
    ( "utf8_abort",
      "Haven: allocation failed",
      "let t=gc_str_from_utf8_or_abort(bad_utf8());" );
    ( "bounded_utf8_abort",
      "Haven: allocation failed",
      "fail_buffers(1);let t=rc_str_from_utf8_or_abort(utf8_payload(),6);" );
  ]

let run_fatal temp opt (name, message, body) =
  let source = Filename.concat temp (name ^ ".hv") in
  let object_file = Filename.concat temp (name ^ ".o") in
  let exe = Filename.concat temp name in
  write_file source (helpers ^ "pub impure fn sut()->i32 {" ^ body ^ "0}");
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
  assert_true
    (name ^ " diagnostic and partial cleanup")
    (string_contains result.output message)

let run () =
  negatives ();
  with_temp_dir "haven-collections-test" (fun temp ->
      write_file
        (Filename.concat temp "runtime.c")
        ("#define HAVEN_MEMORY_TESTING 1\n\
          #define __haven_allocation_abort haven_actual_allocation_abort\n\
          #define calloc haven_test_calloc\n\
          #define free haven_test_free\n\
          #define posix_memalign haven_test_posix_memalign\n"
       ^ Haven.Ast.Memory_runtime.source);
      let extra =
        {|
extern size_t __haven_manual_sequence_live_objects(void);
extern size_t __haven_gc_test_relocate_selected(int);
extern void __haven_collection_test_fail_buffers(int);
void fail_buffers(int n){__haven_collection_test_fail_buffers(n);}
void check_manual(int n){if(__haven_manual_sequence_live_objects()!=(size_t)n)abort();}
int relocate_headers(void){return (int)__haven_gc_test_relocate_selected(1);}
int relocate_buffers(void){return (int)__haven_gc_test_relocate_selected(2);}
int relocating_index(void){if(relocate_headers()!=0 || relocate_buffers()!=1)abort();return 0;}
const char *bad_utf8(void){return "\xc0\x80";}
static unsigned char payload[]={0xc3,0xa9,0xf0,0x9f,0x98,0x80};
static unsigned char embedded[]={65,0,66};
static unsigned char bad_tail[]={65,0xe2,0x82};
static unsigned char valid_tail[]={65,0xc3,0xa9};
unsigned char *utf8_payload(void){return payload;}
unsigned char *utf8_embedded(void){return embedded;}
unsigned char *utf8_bad_tail(void){return bad_tail;}
unsigned char *utf8_valid_tail(void){return valid_tail;}
void utf8_overwrite(void){for(size_t i=0;i<sizeof(payload);i++)payload[i]=0;}
|}
      in
      write_file
        (Filename.concat temp "harness.c")
        ("#include <stddef.h>\n\
          extern size_t __haven_manual_sequence_live_objects(void);\n"
        ^ String.concat "\n"
            (List.map
               (fun line ->
                 if string_contains line "void __haven_allocation_abort(void) {"
                 then
                   "void __haven_allocation_abort(void) { if (tracked_count || \
                    __haven_manual_sequence_live_objects()) abort(); \
                    haven_actual_allocation_abort(); }"
                 else line)
               (String.split_on_char '\n' Test_memory.harness))
        ^ extra);
      List.iter
        (fun opt ->
          List.iter
            (fun (name, text) ->
              Test_memory.run_case temp (name, helpers ^ text) opt)
            cases)
        [ Llvm_ir.O0; Llvm_ir.O2; Llvm_ir.O3 ];
      List.iter
        (fun opt -> List.iter (run_fatal temp opt) fatal_cases)
        [ Llvm_ir.O0; Llvm_ir.O2 ]);
  let ir = Test_llvm_ir.emit_ir "pub fn text()->str {\"A😀\"}" in
  assert_true "static Unicode literals have no heap dependency"
    ((not (string_contains ir "__haven_")) && string_contains ir "i32 128512")
