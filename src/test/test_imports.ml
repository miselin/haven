open Test_support

let check_global_qualifiers () =
  with_temp_dir "haven-global-qualifiers" (fun root ->
      write_file
        (Filename.concat root "api.h")
        {|
extern const int frozen;
extern int counter;
typedef const int ReadonlyInt;
typedef ReadonlyInt ReadonlyAlias;
extern ReadonlyAlias aliased;
extern ReadonlyAlias aliased_values[2];
extern const int frozen_values[2];
extern int values[2];
typedef struct { int value; } GlobalRecord;
extern const GlobalRecord frozen_record;
extern const char *label;
extern char *const fixed_label;
typedef int *Pointer;
extern const Pointer fixed_alias;
typedef const char *Borrowed;
extern Borrowed borrowed_alias;
extern const int *pointers[2];
extern int *const fixed_pointers[2];
extern const char *(*callback)(const int *);
extern const char *(*const fixed_callback)(const int *);
extern volatile int observed;
typedef volatile int ObservedInt;
extern const ObservedInt frozen_observed;
extern ObservedInt observed_values[2];
extern int *volatile observed_pointer;
|};
      let path = Filename.concat root "sut.hv" in
      write_file path "cimport \"api.h\";";
      let pipeline = Analysis.Pipeline.run_cst (Haven.Parser.parse_file path) in
      assert_no_diagnostics "global qualifier typing"
        pipeline.typing.diagnostics;
      let globals =
        List.filter_map
          (fun (decl : Core.top_decl) ->
            match decl.value with
            | Core.VDecl var -> Some (var.value.name.value, var.value.is_mutable)
            | _ -> None)
          pipeline.core.program.value.decls
      in
      List.iter
        (fun (name, mutable_) ->
          assert_true
            ("C global constness: " ^ name)
            (List.assoc_opt name globals = Some mutable_))
        [
          ("frozen", false);
          ("counter", true);
          ("aliased", false);
          ("aliased_values", false);
          ("frozen_values", false);
          ("values", true);
          ("frozen_record", false);
          ("label", true);
          ("fixed_label", false);
          ("fixed_alias", false);
          ("borrowed_alias", true);
          ("pointers", true);
          ("fixed_pointers", false);
          ("callback", true);
          ("fixed_callback", false);
        ];
      List.iter
        (fun name ->
          assert_true
            ("volatile global must remain omitted: " ^ name)
            (not (List.mem_assoc name globals)))
        [ "observed"; "frozen_observed"; "observed_pointer"; "observed_values" ];
      List.iter
        (fun (name, assignment) ->
          write_file path
            (Printf.sprintf
               "cimport \"api.h\"; pub impure fn rejected() -> void { %s; }"
               assignment);
          let rejected =
            Analysis.Pipeline.run_cst (Haven.Parser.parse_file path)
          in
          assert_diagnostic_category "const global assignment category"
            Analysis.Semantic rejected.semantic.diagnostics;
          assert_any_diagnostic_message_contains
            "const global assignment wording"
            ("assignment to immutable binding " ^ name)
            rejected.semantic.diagnostics)
        [
          ("frozen", "frozen = 7");
          ("aliased", "aliased = 7");
          ("frozen_values", "frozen_values[0] = 7");
          ("frozen_record", "frozen_record.value = 7");
          ("fixed_label", "fixed_label = nil");
          ("fixed_alias", "fixed_alias = nil");
          ("fixed_pointers", "fixed_pointers[0] = nil");
          ("fixed_callback", "fixed_callback = nil");
        ])

let check_field_qualifiers () =
  with_temp_dir "haven-field-qualifiers" (fun root ->
      write_file
        (Filename.concat root "api.h")
        {|
typedef const int Frozen;
typedef Frozen FrozenAlias;
typedef volatile int Observed;
typedef int *Pointer;
typedef struct { const int value; int tail; } ConstField;
typedef struct { FrozenAlias values[2]; } ConstArray;
typedef struct { Observed value; } VolatileField;
typedef struct { int *const value; } ConstPointer;
typedef struct { const Pointer value; } AliasPointer;
typedef struct { int *volatile value; } VolatilePointer;
typedef struct { ConstField inner; } Nested;
typedef struct { const int *value; volatile int *observed; } Pointees;
ConstField *inspect_const(void);
VolatileField *inspect_volatile(void);
Nested *inspect_nested(void);
int bad_value(ConstField value);
|};
      let path = Filename.concat root "sut.hv" in
      write_file path "cimport \"api.h\";";
      let pipeline = Analysis.Pipeline.run_cst (Haven.Parser.parse_file path) in
      assert_no_diagnostics "qualified field typing" pipeline.typing.diagnostics;
      let decls = pipeline.core.program.value.decls in
      List.iter
        (fun name ->
          assert_true
            ("qualified field record must remain opaque: " ^ name)
            (List.exists
               (fun (decl : Core.top_decl) ->
                 match decl.value with
                 | Core.TDecl ty ->
                     ty.value.name.value = name
                     && ty.value.data = Core.TypeDeclForward
                 | _ -> false)
               decls))
        [
          "ConstField";
          "ConstArray";
          "VolatileField";
          "ConstPointer";
          "AliasPointer";
          "VolatilePointer";
          "Nested";
        ];
      ignore (find_named_function "inspect_const" pipeline.core);
      ignore (find_named_function "inspect_volatile" pipeline.core);
      ignore (find_named_function "inspect_nested" pipeline.core);
      assert_true "pointee qualifiers must not make the pointer field opaque"
        (List.exists
           (fun (decl : Core.top_decl) ->
             match decl.value with
             | Core.TDecl ty ->
                 ty.value.name.value = "Pointees"
                 && ty.value.data <> Core.TypeDeclForward
             | _ -> false)
           decls);
      assert_true "qualified record by-value API must be omitted"
        (not
           (List.exists
              (fun (decl : Core.top_decl) ->
                match decl.value with
                | Core.FDecl fn -> fn.value.name.value = "bad_value"
                | _ -> false)
              decls));
      let source =
        "cimport \"api.h\"; pub impure fn bad(ConstField* original) -> i32 { "
        ^ "let mut ConstField* p = original; p[0].value = 7; 0 }"
      in
      write_file path source;
      let rejected = Analysis.Pipeline.run_cst (Haven.Parser.parse_file path) in
      assert_diagnostic_category "const field write category"
        Analysis.TypeVerify rejected.verify.diagnostics;
      assert_any_diagnostic_message_contains "const field write wording"
        "unresolved expression type" rejected.verify.diagnostics;
      write_file path
        "cimport \"api.h\"; pub impure fn bad(VolatileField* p) -> i32 { \
         p[0].value }";
      let rejected = Analysis.Pipeline.run_cst (Haven.Parser.parse_file path) in
      assert_diagnostic_category "volatile field read category"
        Analysis.TypeVerify rejected.verify.diagnostics;
      assert_any_diagnostic_message_contains "volatile field read wording"
        "unresolved expression type" rejected.verify.diagnostics)

let check_enum_guards () =
  with_temp_dir "haven-enum-guards" (fun root ->
      write_file
        (Filename.concat root "api.h")
        {|
typedef enum { GoodFirst, GoodNext } Good;
Good good_enum(Good value);
typedef enum __attribute__((packed)) { PackedOne=1 } PackedEnum;
enum __attribute__((aligned(16))) AlignedEnum { AlignedOne=1 };
typedef enum { PlainOne=1 } PlainEnum;
typedef PlainEnum AlignedAlias __attribute__((aligned(16)));
typedef AlignedAlias AlignedAgain;
typedef enum Truth : _Bool { FalseValue=0, TrueValue=1 } Truth;
typedef enum Huge : unsigned __int128 { HugeOne=((unsigned __int128)1 << 100) } Huge;
enum Open;
int bad_packed(PackedEnum value);
int bad_aligned(enum AlignedEnum value);
int bad_alias(AlignedAgain value);
int bad_truth(Truth value);
int bad_huge(Huge value);
int bad_open(enum Open value);
typedef struct { AlignedAgain value; int tail; } BadRecord;
BadRecord *inspect_record(void);
int inspect_packed(PackedEnum *value);
int inspect_open(enum Open *value);
Huge *inspect_huge(void);
enum Later;
typedef enum Later LaterAlias;
enum Later { LaterFirst=3, LaterNext };
LaterAlias good_later(LaterAlias value);
enum Shadow { ShadowOne=1 };
int bad_shadow(enum Shadow value);
enum MacroEnum { Visible=1, Masked=2 };
enum Clash { ClashWide=0x100000003ULL };
typedef int Clash;
enum Clash bad_clash(void);
Clash bad_clash_alias(void);
enum Clash *inspect_clash(void);
enum Shared { SharedOne=1 };
typedef enum Shared Shared __attribute__((aligned(16)));
enum Shared bad_shared(void);
typedef struct { Shared value; int tail; } SharedRecord;
SharedRecord *inspect_shared(void);
typedef enum { ModeOne=1 } ModeBase;
typedef ModeBase ModeAlias __attribute__((mode(HI)));
typedef ModeAlias ModeAgain;
int bad_mode(ModeAgain value);
ModeAgain *inspect_mode(void);
#define Shadow 42
#define Masked 7
#define __haven_enum_type_0 999
#define __haven_enum_value_0_0 999
enum { AnonymousMasked = 1, AnonymousVisible = 7, AnonymousContext = 2,
       match = 3, __AnonymousPrivate = 4 };
enum { AnonymousMaximum = 0xffffffffffffffffULL };
enum { AnonymousNegative = -17, AnonymousNext };
#define AnonymousMasked 23
#define AnonymousContext __LINE__
|};
      let path = Filename.concat root "sut.hv" in
      write_file path "cimport \"api.h\";";
      let pipeline = Analysis.Pipeline.run_cst (Haven.Parser.parse_file path) in
      assert_no_diagnostics "enum guard typing" pipeline.typing.diagnostics;
      let decls = pipeline.core.program.value.decls in
      let functions =
        List.filter_map
          (fun (decl : Core.top_decl) ->
            match decl.value with
            | Core.FDecl fn -> Some fn.value.name.value
            | _ -> None)
          decls
      in
      List.iter
        (fun name ->
          assert_true
            ("unsafe enum API imported: " ^ name)
            (not (List.mem name functions)))
        [
          "bad_packed";
          "bad_aligned";
          "bad_alias";
          "bad_truth";
          "bad_huge";
          "bad_open";
          "bad_shadow";
          "bad_clash";
          "bad_clash_alias";
          "bad_shared";
          "bad_mode";
        ];
      List.iter
        (fun name ->
          assert_true
            ("safe enum API omitted: " ^ name)
            (List.mem name functions))
        [
          "good_enum";
          "good_later";
          "inspect_record";
          "inspect_packed";
          "inspect_open";
          "inspect_huge";
          "inspect_clash";
          "inspect_shared";
          "inspect_mode";
        ];
      List.iter
        (fun name ->
          assert_true
            ("unsupported enum field record must remain opaque: " ^ name)
            (List.exists
               (fun (decl : Core.top_decl) ->
                 match decl.value with
                 | Core.TDecl ty ->
                     ty.value.name.value = name
                     && ty.value.data = Core.TypeDeclForward
                 | _ -> false)
               decls))
        [ "BadRecord"; "SharedRecord" ];
      let masked =
        List.find_map
          (fun (decl : Core.top_decl) ->
            match decl.value with
            | Core.VDecl var when var.value.name.value = "Masked" ->
                var.value.init_expr
            | _ -> None)
          decls
      in
      assert_true "macro-masked enumerator must use the active macro value"
        (match masked with
        | Some { value = Core.Literal { value = Core.Integer 7; _ }; _ } -> true
        | _ -> false);
      let constants =
        List.filter_map
          (fun (decl : Core.top_decl) ->
            match decl.value with
            | Core.VDecl var -> Some (var.value.name.value, var.value.ty)
            | _ -> None)
          decls
      in
      List.iter
        (fun (name, signedness, bits) ->
          match List.assoc_opt name constants with
          | Some { value = Core.NumericType numeric; _ } ->
              assert_true
                ("anonymous enumerator type: " ^ name)
                (numeric.signedness = signedness && numeric.bits = bits)
          | _ -> failwith ("missing anonymous enumerator: " ^ name))
        [
          ("AnonymousVisible", Haven.Token.Signed, 32);
          ("AnonymousMaximum", Haven.Token.Unsigned, 64);
          ("AnonymousNegative", Haven.Token.Signed, 32);
          ("AnonymousNext", Haven.Token.Signed, 32);
        ];
      List.iter
        (fun name ->
          assert_true
            ("unsupported anonymous enumerator imported: " ^ name)
            (not (List.mem_assoc name constants)))
        [ "AnonymousContext"; "match"; "__AnonymousPrivate" ];
      write_file path
        "cimport \"api.h\"; pub impure fn rejected() -> void { \
         AnonymousVisible = 9; }";
      let rejected = Analysis.Pipeline.run_cst (Haven.Parser.parse_file path) in
      assert_diagnostic_category "anonymous enumerator constness category"
        Analysis.Semantic rejected.semantic.diagnostics;
      assert_any_diagnostic_message_contains "anonymous enumerator constness"
        "assignment to immutable binding AnonymousVisible"
        rejected.semantic.diagnostics;
      write_file path
        "cimport \"api.h\"; pub impure fn rejected() -> i32 { \
         bad_clash_alias() }";
      let rejected = Analysis.Pipeline.run_cst (Haven.Parser.parse_file path) in
      assert_diagnostic_category "unproven enum API category" Analysis.TypeCheck
        rejected.typing.diagnostics;
      assert_any_diagnostic_message_contains "unproven enum API wording"
        "unknown identifier bad_clash_alias" rejected.typing.diagnostics);
  List.iter
    (fun (header, message) ->
      with_temp_dir "haven-enum-overflow" (fun root ->
          write_file (Filename.concat root "api.h") header;
          let path = Filename.concat root "sut.hv" in
          write_file path "cimport \"api.h\";";
          let expanded =
            Haven.Ast.Imports.expand_cst (Haven.Parser.parse_file path)
          in
          assert_diagnostic_category "enum overflow category" Analysis.Import
            expanded.diagnostics;
          assert_any_diagnostic_message_contains "enum overflow wording" message
            expanded.diagnostics))
    [
      ( "enum Overflow { Last=0xffffffffffffffffULL, Next };",
        "incremented enumerator value" );
      ( "enum Mixed { Negative=-1, Maximum=0xffffffffffffffffULL };",
        "enumeration values exceed range" );
    ]

let run () =
  check_global_qualifiers ();
  check_field_qualifiers ();
  check_enum_guards ();
  with_temp_dir "haven-import" (fun root ->
      let lib_dir = Filename.concat root "lib" in
      let nested_dir = Filename.concat root "nested" in
      Unix.mkdir lib_dir 0o700;
      Unix.mkdir nested_dir 0o700;

      write_file
        (Filename.concat lib_dir "index.hv")
        {|
pub fn helper() -> i32 {
  7
}
|};

      write_file
        (Filename.concat nested_dir "index.hv")
        {|
import "../lib";

pub fn nested() -> i32 {
  helper()
}
|};

      let main_path = Filename.concat root "main.hv" in
      write_file main_path
        {|
import "lib";
import "nested";

pub fn main() -> i32 {
  helper() + nested()
}
|};

      let imported_pipeline =
        Analysis.Pipeline.run_cst (Haven.Parser.parse_file main_path)
      in
      assert_no_diagnostics "imported module typing"
        imported_pipeline.typing.diagnostics;
      assert_no_diagnostics "imported module verify"
        imported_pipeline.verify.diagnostics;
      assert_no_diagnostics "imported module semantic"
        imported_pipeline.semantic.diagnostics;

      let helper_count =
        List.fold_left
          (fun acc (decl : Core.top_decl) ->
            match decl.value with
            | Core.FDecl fn when fn.value.name.value = "helper" -> acc + 1
            | _ -> acc)
          0 imported_pipeline.core.program.value.decls
      in
      assert_true "expected helper to be imported exactly once"
        (helper_count = 1);
      assert_true "expected import declarations to be expanded away"
        (not
           (List.exists
              (fun (decl : Core.top_decl) ->
                match decl.value with Core.Import _ -> true | _ -> false)
              imported_pipeline.core.program.value.decls)));

  with_temp_dir "haven-missing-import" (fun root ->
      let main_path = Filename.concat root "main.hv" in
      write_file main_path {|
import "missing";

pub fn main() -> void {
}
|};

      let unresolved =
        Haven.Ast.Imports.expand_cst (Haven.Parser.parse_file main_path)
      in
      assert_has_diagnostics "missing import should produce diagnostics"
        unresolved.diagnostics;
      assert_diagnostic_category "missing import diagnostic category"
        Analysis.Import unresolved.diagnostics;
      assert_any_diagnostic_message_contains "missing import wording"
        "failed to resolve" unresolved.diagnostics);

  with_temp_dir "haven-include-import" (fun root ->
      let include_dir = Filename.concat root "include" in
      let src_dir = Filename.concat root "src" in
      Unix.mkdir include_dir 0o700;
      Unix.mkdir src_dir 0o700;

      write_file
        (Filename.concat include_dir "helper.hv")
        {|
pub fn helper() -> i32 {
  11
}
|};

      let main_path = Filename.concat src_dir "main.hv" in
      write_file main_path
        {|
import "helper";

pub fn main() -> i32 {
  helper()
}
|};

      let imported_pipeline =
        Analysis.Pipeline.run_cst ~search_dirs:[ include_dir ]
          (Haven.Parser.parse_file main_path)
      in
      assert_no_diagnostics "include search path typing"
        imported_pipeline.typing.diagnostics;
      assert_no_diagnostics "include search path verify"
        imported_pipeline.verify.diagnostics;
      assert_no_diagnostics "include search path semantic"
        imported_pipeline.semantic.diagnostics;
      ignore (find_named_function "helper" imported_pipeline.core));

  with_temp_dir "haven-cimport-local" (fun root ->
      write_file
        (Filename.concat root "add.h")
        {|
int add(int left, int right);
|};

      let add_main_path = Filename.concat root "add-main.hv" in
      write_file add_main_path
        {|
cimport "add.h";

pub impure fn main() -> i32 {
  add(2, 3)
}
|};

      let add_pipeline =
        Analysis.Pipeline.run_cst ~search_dirs:[ root ]
          (Haven.Parser.parse_file add_main_path)
      in
      assert_no_diagnostics "function-only cimport typing"
        add_pipeline.typing.diagnostics;
      assert_no_diagnostics "function-only cimport verify"
        add_pipeline.verify.diagnostics;
      assert_no_diagnostics "function-only cimport semantic"
        add_pipeline.semantic.diagnostics;
      ignore (find_named_function "add" add_pipeline.core);

      write_file
        (Filename.concat root "sample.h")
        {|
typedef unsigned long size_t;
typedef struct {
  int x;
  int y;
} Point;
extern int counter;
int add(int left, int right);
typedef int (*callback_t)(int);
enum Color { Red = 1, Blue = 2 };
|};

      let main_path = Filename.concat root "main.hv" in
      write_file main_path
        {|
cimport "sample.h";

pub impure fn main() -> i32 {
  let Point point = { 1, 2 };
  let size_t n = 0;
  add(point.x + point.y + Blue, Red) + as<i32>(n)
}
|};

      let imported_pipeline =
        Analysis.Pipeline.run_cst ~search_dirs:[ root ]
          (Haven.Parser.parse_file main_path)
      in
      assert_no_diagnostics "local cimport typing"
        imported_pipeline.typing.diagnostics;
      assert_no_diagnostics "local cimport verify"
        imported_pipeline.verify.diagnostics;
      assert_no_diagnostics "local cimport semantic"
        imported_pipeline.semantic.diagnostics;
      ignore (find_named_function "add" imported_pipeline.core);
      ignore (find_named_function "main" imported_pipeline.core));

  with_temp_dir "haven-cimport-macro-path" (fun root ->
      let nested = Filename.concat root "nested" in
      Unix.mkdir nested 0o700;
      write_file
        (Filename.concat root "api.h")
        "#define API_FLAG 1\nint wrong_api(void);\n";
      write_file
        (Filename.concat nested "api.h")
        "#define API_FLAG 2\nint right_api(void);\n";
      let source = Filename.concat nested "sut.hv" in
      write_file source "cimport \"api.h\";";
      let cwd = Sys.getcwd () in
      let pipeline =
        Fun.protect
          ~finally:(fun () -> Unix.chdir cwd)
          (fun () ->
            Unix.chdir root;
            Analysis.Pipeline.run_cst (Haven.Parser.parse_file source))
      in
      assert_no_diagnostics "macro header path typing"
        pipeline.typing.diagnostics;
      ignore (find_named_function "right_api" pipeline.core);
      assert_true "macro query used a different header from declarations"
        (List.exists
           (fun (decl : Core.top_decl) ->
             match decl.value with
             | Core.VDecl var when var.value.name.value = "API_FLAG" -> (
                 match var.value.init_expr with
                 | Some { value = Core.Literal literal; _ } ->
                     literal.value = Core.Integer 2
                 | _ -> false)
             | _ -> false)
           pipeline.core.program.value.decls));

  let previous_nix_cflags = Sys.getenv_opt "NIX_CFLAGS_COMPILE" in
  Fun.protect
    ~finally:(fun () ->
      Unix.putenv "NIX_CFLAGS_COMPILE"
        (match previous_nix_cflags with Some value -> value | None -> ""))
    (fun () ->
      with_temp_dir "haven-cimport-defaults" (fun root ->
          let include_dir = Filename.concat root "include" in
          Unix.mkdir include_dir 0o700;
          write_file
            (Filename.concat include_dir "env_sample.h")
            {|
int env_add(int left, int right);
|};
          Unix.putenv "NIX_CFLAGS_COMPILE" ("-I " ^ include_dir);
          let pipeline =
            Analysis.Pipeline.run_cst
              (Haven.Parser.parse_string
                 {|
cimport "env_sample.h";

pub impure fn main() -> i32 {
  env_add(2, 3)
}
|})
          in
          assert_no_diagnostics "default cimport typing"
            pipeline.typing.diagnostics;
          assert_no_diagnostics "default cimport verify"
            pipeline.verify.diagnostics;
          assert_no_diagnostics "default cimport semantic"
            pipeline.semantic.diagnostics;
          ignore (find_named_function "env_add" pipeline.core)));

  let stdio_pipeline =
    Analysis.Pipeline.run_cst
      (Haven.Parser.parse_string
         {|
cimport "stdio.h";

pub impure fn main() -> i32 {
  printf("hi\n");
  0
}
|})
  in
  assert_no_diagnostics "system cimport typing"
    stdio_pipeline.typing.diagnostics;
  assert_no_diagnostics "system cimport verify"
    stdio_pipeline.verify.diagnostics;
  assert_no_diagnostics "system cimport semantic"
    stdio_pipeline.semantic.diagnostics;
  let printf_decl = find_named_function "printf" stdio_pipeline.core in
  assert_true "expected printf to remain variadic" printf_decl.value.vararg;

  let stdlib_pipeline =
    Analysis.Pipeline.run_cst
      (Haven.Parser.parse_string
         {|
cimport "stdlib.h";

pub impure fn main() -> i32 {
  let ptr = malloc(16);
  free(ptr);
  rand()
}
|})
  in
  assert_no_diagnostics "stdlib cimport typing"
    stdlib_pipeline.typing.diagnostics;
  assert_no_diagnostics "stdlib cimport verify"
    stdlib_pipeline.verify.diagnostics;
  assert_no_diagnostics "stdlib cimport semantic"
    stdlib_pipeline.semantic.diagnostics;
  ignore (find_named_function "malloc" stdlib_pipeline.core);
  ignore (find_named_function "free" stdlib_pipeline.core)
