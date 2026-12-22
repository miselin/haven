open Haven_token.Token
open Haven_core
module Core = Core_ast
module Analysis = Analysis
module String_map = Map.Make (String)

exception Error of Loc.t option * string

let fail ?loc fmt = Printf.ksprintf (fun msg -> raise (Error (loc, msg))) fmt
let with_default default = function Some value -> value | None -> default

type opt_level = O0 | O1 | O2 | O3 | Os

type codegen_options = {
  opt_level : opt_level;
  debug_llvm : bool;
  emit_preamble : bool;
}

let default_codegen_options =
  { opt_level = O0; debug_llvm = false; emit_preamble = true }

type symbol =
  | Function_symbol of {
      fn : Llvm.llvalue;
      fn_type : Llvm.lltype;
      resolved_type : Analysis.resolved_ty;
      vararg : bool;
      named_params : int;
    }
  | Variable_symbol of {
      storage : Llvm.llvalue;
      resolved_type : Analysis.resolved_ty;
      is_mutable : bool;
    }

type function_state = {
  fn_decl : Core.function_decl;
  fn_value : Llvm.llvalue;
  entry_block : Llvm.llbasicblock;
  return_block : Llvm.llbasicblock;
  return_slot : Llvm.llvalue option;
  return_resolved_type : Analysis.resolved_ty;
  mutable scopes : symbol String_map.t list;
  mutable defer_scopes : (Core.expression * symbol String_map.t list) list list;
  mutable loop_stack : (Llvm.llbasicblock * Llvm.llbasicblock * int) list;
  mutable emitting_defers : bool;
  (* In-flight dereferences survive their expression and nonlocal exits. *)
  mutable guard_frames : (int * (memory_kind * Llvm.llvalue) list ref) list;
}

type global_init = { decl : Core.var_decl; storage : Llvm.llvalue }

type t = {
  pipeline : Analysis.Pipeline.result;
  context : Llvm.llcontext;
  llmodule : Llvm.llmodule;
  builder : Llvm.llbuilder;
  target_machine : Llvm_target.TargetMachine.t;
  data_layout : Llvm_target.DataLayout.t;
  preamble : unit option;
  type_env : Analysis.type_env;
  expr_annotations : (string, Analysis.expr_annotation) Hashtbl.t;
  binding_annotations : (string, Analysis.binding_annotation) Hashtbl.t;
  struct_types : (string, Llvm.lltype) Hashtbl.t;
  enum_types : (string, Llvm.lltype) Hashtbl.t;
  functions : (string, symbol) Hashtbl.t;
  globals : (string, symbol) Hashtbl.t;
  mutable current_function : function_state option;
  mutable next_string_id : int;
  mutable global_inits_rev : global_init list;
  owned_storage : (string, Llvm.llvalue) Hashtbl.t;
  ownership_target_storage : (string, Llvm.llvalue) Hashtbl.t;
  mutable sret_attribute : Llvm.llattribute option;
}

let initialize_llvm () =
  Llvm_all_backends.initialize ();
  ()

let llvm_options_configured = ref false

let configure_llvm () =
  if not !llvm_options_configured then (
    Llvm.parse_command_line_options [| "haven"; "-enable-matrix" |];
    llvm_options_configured := true)

let expr_id = Analysis.expr_id
let binding_id = Analysis.binding_id
let statement_id = Analysis.statement_id
let block_id = Analysis.block_id

let sanitize_name s =
  let bytes = Bytes.of_string s in
  for i = 0 to Bytes.length bytes - 1 do
    match Bytes.get bytes i with
    | 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' | '.' -> ()
    | _ -> Bytes.set bytes i '_'
  done;
  Bytes.to_string bytes

let rec mangle_resolved_ty = function
  | Analysis.ResolvedInt (signedness, bits) ->
      Printf.sprintf "%c%d"
        (match signedness with
        | Haven_token.Token.Signed -> 'i'
        | Unsigned -> 'u')
        bits
  | ResolvedFloat -> "f32"
  | ResolvedF64 -> "f64"
  | ResolvedString -> "str"
  | ResolvedVoid -> "void"
  | ResolvedManaged (kind, inner) ->
      sanitize_name (memory_kind_to_string kind) ^ mangle_resolved_ty inner
  | ResolvedPointer inner -> "ptr." ^ mangle_resolved_ty inner
  | ResolvedCell inner -> "cell." ^ mangle_resolved_ty inner
  | ResolvedArray (inner, count) ->
      Printf.sprintf "array.%d.%s" count (mangle_resolved_ty inner)
  | ResolvedVec vec -> Printf.sprintf "vec.%d" vec.Haven_token.Token.dimension
  | ResolvedMatrix mat -> Printf.sprintf "mat.%d.%d" mat.rows mat.columns
  | ResolvedVecHole -> "vec.hole"
  | ResolvedMatrixHole -> "mat.hole"
  | ResolvedFunction (params, ret, vararg) ->
      String.concat "."
        ([ "fn" ]
        @ List.map mangle_resolved_ty params
        @ [ (if vararg then "vararg" else "fixed"); mangle_resolved_ty ret ])
  | ResolvedNamed (name, []) -> sanitize_name name
  | ResolvedNamed (name, args) ->
      String.concat "."
        (sanitize_name name :: "of" :: List.map mangle_resolved_ty args)
  | ResolvedGenericParam name -> "generic." ^ sanitize_name name

let current_function t =
  match t.current_function with
  | Some fn -> fn
  | None -> fail "internal codegen error: no active function"

let current_scopes t = (current_function t).scopes

let push_scope t =
  let fn = current_function t in
  fn.scopes <- String_map.empty :: fn.scopes;
  fn.defer_scopes <- [] :: fn.defer_scopes

let pop_scope t =
  let fn = current_function t in
  match fn.scopes with
  | [] -> fail "internal codegen error: no scope to pop"
  | _ :: rest ->
      fn.scopes <- rest;
      fn.defer_scopes <- List.tl fn.defer_scopes

let add_symbol t name symbol =
  let fn = current_function t in
  match fn.scopes with
  | [] -> fail "internal codegen error: no scope to add symbol %s" name
  | scope :: rest -> fn.scopes <- String_map.add name symbol scope :: rest

let rec lookup_symbol_in scopes name =
  match scopes with
  | [] -> None
  | scope :: rest -> (
      match String_map.find_opt name scope with
      | Some symbol -> Some symbol
      | None -> lookup_symbol_in rest name)

let lookup_symbol t name =
  match lookup_symbol_in (current_scopes t) name with
  | Some symbol -> symbol
  | None -> (
      match Hashtbl.find_opt t.globals name with
      | Some symbol -> symbol
      | None -> (
          match Hashtbl.find_opt t.functions name with
          | Some symbol -> symbol
          | None -> fail "unknown symbol %s during LLVM lowering" name))

let lookup_global_symbol t name =
  match Hashtbl.find_opt t.globals name with
  | Some symbol -> symbol
  | None -> fail "unknown global symbol %s during LLVM lowering" name

let lookup_function_symbol t name =
  match Hashtbl.find_opt t.functions name with
  | Some symbol -> symbol
  | None -> fail "unknown function symbol %s during LLVM lowering" name

let ptr_type t = Llvm.pointer_type t.context
let i1_type t = Llvm.i1_type t.context
let i8_type t = Llvm.i8_type t.context
let i32_type t = Llvm.i32_type t.context
let i64_type t = Llvm.i64_type t.context
let float_type t = Llvm.float_type t.context
let double_type t = Llvm.double_type t.context
let void_type t = Llvm.void_type t.context
let unit_value t = Llvm.const_int (i1_type t) 0
let dummy_loc = { Loc.start_pos = Lexing.dummy_pos; end_pos = Lexing.dummy_pos }
let const_i32 t value = Llvm.const_int (i32_type t) value
let llvm_vector_type t dimension = Llvm.vector_type (float_type t) dimension

let c_abi_extends_narrow_integers triple =
  let components = String.split_on_char '-' triple in
  match components with
  | arch :: _ ->
      List.mem "apple" components
      || List.mem arch [ "x86_64"; "i386"; "i686" ]
         && List.mem "linux" components
  | [] -> false

(* The C ABI requires narrow integer values to arrive/return extended in
   their argument register. Truncating an LLVM i32 to i8 is not enough:
   without these attributes C may observe 251 instead of signed -5. Keep
   declarations, definitions and indirect call sites in agreement. *)
let add_integer_abi_attrs t ?(param_offset = 0) add_attr value params ret =
  let add index = function
    | Analysis.ResolvedInt (signedness, bits) when bits < 32 ->
        let name =
          match signedness with
          | Haven_token.Token.Signed -> "signext"
          | Haven_token.Token.Unsigned -> "zeroext"
        in
        add_attr value (Llvm.create_enum_attr t.context name 0L) index
    | _ -> ()
  in
  (* AAPCS64 on Linux leaves extension to the callee; Apple AArch64 and
     x86 SysV instead require the caller to extend. *)
  if c_abi_extends_narrow_integers (Llvm.target_triple t.llmodule) then (
    add Llvm.AttrIndex.Return ret;
    List.iteri
      (fun index ty -> add (Llvm.AttrIndex.Param (index + param_offset)) ty)
      params)

let llvm_matrix_flat_type t (mat : Haven_token.Token.mat_type) =
  llvm_vector_type t (mat.rows * mat.columns)

let llvm_matrix_row_type t (mat : Haven_token.Token.mat_type) =
  llvm_vector_type t mat.columns

let llvm_matrix_row_array_type t (mat : Haven_token.Token.mat_type) =
  Llvm.array_type (llvm_matrix_row_type t mat) mat.rows

let resolved_type_of_core_type t loc ty =
  match Analysis.resolve_core_type t.type_env [] [] loc ty with
  | Some resolved -> resolved
  | None -> fail ~loc "failed to resolve type during LLVM lowering"

let expr_annotation t (expr : Core.expression) =
  Hashtbl.find_opt t.expr_annotations (expr_id expr)

let expr_resolved_type t (expr : Core.expression) =
  match expr_annotation t expr with
  | Some { resolved_type = Some ty; _ } -> ty
  | Some _ | None ->
      fail ~loc:expr.loc
        "missing resolved type for expression during LLVM lowering"

let binding_resolved_type t (binding : Core.let_stmt) =
  match Hashtbl.find_opt t.binding_annotations (binding_id binding) with
  | Some { resolved_type = Some ty; _ } -> ty
  | Some _ | None ->
      fail ~loc:binding.loc
        "missing resolved type for binding during LLVM lowering"

let function_resolved_type t (fn : Core.function_decl) =
  let return_ty =
    match fn.value.return_type with
    | Some ty -> resolved_type_of_core_type t fn.loc ty
    | None -> Analysis.ResolvedVoid
  in
  let param_tys =
    List.map
      (fun (param : Core.param) ->
        resolved_type_of_core_type t param.loc param.value.ty)
      fn.value.params.value.params
  in
  Analysis.ResolvedFunction (param_tys, return_ty, fn.value.vararg)

let llvm_intrinsic_suffix ?loc = function
  | Analysis.ResolvedInt (_, bits) -> Printf.sprintf "i%d" bits
  | Analysis.ResolvedFloat -> "f32"
  | Analysis.ResolvedF64 -> "f64"
  | Analysis.ResolvedPointer _ -> "p0"
  | Analysis.ResolvedVec vec ->
      Printf.sprintf "v%df32" vec.Haven_token.Token.dimension
  | Analysis.ResolvedMatrix mat ->
      Printf.sprintf "v%df32" (mat.rows * mat.columns)
  | ty ->
      fail ?loc "unsupported intrinsic overload type %s during LLVM lowering"
        (mangle_resolved_ty ty)

let declare_function_if_missing t name fn_ty =
  match Llvm.lookup_function name t.llmodule with
  | Some fn -> fn
  | None -> Llvm.declare_function name fn_ty t.llmodule

let sequence_type t =
  Llvm.struct_type t.context
    [|
      ptr_type t;
      i64_type t;
      i64_type t;
      i64_type t;
      i64_type t;
      ptr_type t;
      ptr_type t;
      i32_type t;
    |]

let rec llvm_type_of_resolved t ?loc = function
  | Analysis.ResolvedInt (_, bits) -> Llvm.integer_type t.context bits
  | ResolvedFloat -> float_type t
  | ResolvedF64 -> double_type t
  | ResolvedString -> ptr_type t
  | ResolvedVoid -> void_type t
  | ResolvedManaged _ | ResolvedPointer _ | ResolvedCell _ | ResolvedFunction _
    ->
      ptr_type t
  | ResolvedArray (inner, count) ->
      Llvm.array_type (llvm_type_of_resolved t ?loc inner) count
  | ResolvedVec vec -> llvm_vector_type t vec.Haven_token.Token.dimension
  | ResolvedMatrix mat -> llvm_matrix_flat_type t mat
  | ResolvedVecHole ->
      fail ?loc "specialization vector hole reached LLVM lowering"
  | ResolvedMatrixHole ->
      fail ?loc "specialization matrix hole reached LLVM lowering"
  | ResolvedNamed _ as resolved -> llvm_named_type t ?loc resolved
  | ResolvedGenericParam name ->
      fail ?loc "unresolved generic parameter %s reached LLVM lowering" name

and llvm_named_type t ?loc (resolved : Analysis.resolved_ty) =
  match resolved with
  | Analysis.ResolvedNamed ("cstr", []) -> ptr_type t
  | Analysis.ResolvedNamed ("list", [ _ ]) -> sequence_type t
  | Analysis.ResolvedNamed (name, _args) -> (
      match Analysis.lookup_named_type t.type_env name with
      | Some (Analysis.TypeStruct (decl, _)) ->
          llvm_struct_type t ?loc resolved decl
      | Some (Analysis.TypeEnum (decl, _)) ->
          llvm_enum_type t ?loc resolved decl
      | Some (Analysis.TypeAlias alias) -> (
          match
            Analysis.resolve_core_type t.type_env [] []
              (with_default dummy_loc loc)
              alias
          with
          | Some alias_ty -> llvm_type_of_resolved t ?loc alias_ty
          | None ->
              fail ?loc "failed to resolve alias %s during LLVM lowering" name)
      | Some (Analysis.TypeForward _) | None ->
          fail ?loc "unknown named type %s during LLVM lowering" name)
  | _ -> fail ?loc "expected named type during LLVM lowering"

and llvm_struct_type t ?loc:_ resolved (decl : Core.struct_decl) =
  let key = mangle_resolved_ty resolved in
  match Hashtbl.find_opt t.struct_types key with
  | Some ty -> ty
  | None ->
      let name = "haven.struct." ^ key in
      let ty = Llvm.named_struct_type t.context name in
      Hashtbl.add t.struct_types key ty;
      let field_types =
        Array.of_list
          (List.map
             (fun (field : Core.struct_field) ->
               let resolved_field =
                 match
                   Analysis.resolve_core_type t.type_env [] [] field.loc
                     field.value.ty
                 with
                 | Some resolved_field -> resolved_field
                 | None ->
                     fail ~loc:field.loc "failed to resolve field type for %s"
                       field.value.name.value
               in
               llvm_type_of_resolved t ~loc:field.loc resolved_field)
             decl.value.fields)
      in
      Llvm.struct_set_body ty field_types false;
      ty

and llvm_enum_type t ?loc resolved decl =
  let key = mangle_resolved_ty resolved in
  match Hashtbl.find_opt t.enum_types key with
  | Some ty -> ty
  | None ->
      let subst =
        match
          Analysis.lookup_enum_decl t.type_env
            (with_default dummy_loc loc)
            resolved
        with
        | Some (_, subst) -> subst
        | None -> []
      in
      let payload_types =
        List.filter_map
          (fun (variant : Core.enum_variant) ->
            match variant.value.inner_tys with
            | [] -> None
            | inner_tys ->
                let rec resolve_payloads acc = function
                  | [] -> List.rev acc
                  | inner_ty :: rest -> (
                      match
                        Analysis.resolve_core_type t.type_env [] subst
                          variant.loc inner_ty
                      with
                      | Some resolved_inner ->
                          resolve_payloads (resolved_inner :: acc) rest
                      | None ->
                          fail ~loc:variant.loc
                            "failed to resolve enum payload for %s"
                            variant.value.name.value)
                in
                Some (variant, resolve_payloads [] inner_tys))
          decl.value.variants
      in
      if payload_types = [] then (
        let ty = i32_type t in
        Hashtbl.add t.enum_types key ty;
        ty)
      else
        let name = "haven.enum." ^ key in
        let ty = Llvm.named_struct_type t.context name in
        Hashtbl.add t.enum_types key ty;
        let max_payload_size =
          List.fold_left
            (fun size (_, payload_tys) ->
              let payload_size =
                Llvm_target.DataLayout.abi_size
                  (llvm_enum_payload_type t
                     ~loc:(with_default dummy_loc loc)
                     payload_tys)
                  t.data_layout
                |> Int64.to_int
              in
              max size payload_size)
            0 payload_types
        in
        let body =
          [| i32_type t; Llvm.array_type (i8_type t) max_payload_size |]
        in
        Llvm.struct_set_body ty body false;
        ty

and llvm_enum_payload_type t ?loc payload_tys =
  match payload_tys with
  | [] -> fail ?loc "enum payload type requested for empty payload"
  | [ payload_ty ] ->
      llvm_type_of_resolved t ~loc:(with_default dummy_loc loc) payload_ty
  | _ ->
      Llvm.struct_type t.context
        (Array.of_list
           (List.map
              (llvm_type_of_resolved t ~loc:(with_default dummy_loc loc))
              payload_tys))

and enum_payload_fields t ?loc payload_tys buf_ptr =
  match payload_tys with
  | [] -> []
  | [ payload_ty ] ->
      [
        ( payload_ty,
          Llvm.build_pointercast buf_ptr (ptr_type t) "enum.payload.ptr"
            t.builder );
      ]
  | _ ->
      let payload_struct_ty = llvm_enum_payload_type t ?loc payload_tys in
      let payload_ptr =
        Llvm.build_pointercast buf_ptr (ptr_type t) "enum.payload.ptr" t.builder
      in
      List.mapi
        (fun index payload_ty ->
          ( payload_ty,
            Llvm.build_struct_gep payload_struct_ty payload_ptr index
              "enum.payload.field" t.builder ))
        payload_tys

let declare_matrix_multiply_intrinsic t ?loc result_ty lhs_ty rhs_ty =
  let name =
    Printf.sprintf "llvm.matrix.multiply.%s.%s.%s"
      (llvm_intrinsic_suffix ?loc result_ty)
      (llvm_intrinsic_suffix ?loc lhs_ty)
      (llvm_intrinsic_suffix ?loc rhs_ty)
  in
  let fn_ty =
    Llvm.function_type
      (llvm_type_of_resolved t ?loc result_ty)
      [|
        llvm_type_of_resolved t ?loc lhs_ty;
        llvm_type_of_resolved t ?loc rhs_ty;
        i32_type t;
        i32_type t;
        i32_type t;
      |]
  in
  (declare_function_if_missing t name fn_ty, fn_ty)

let zero_constant t resolved =
  Llvm.const_null (llvm_type_of_resolved t resolved)

let build_vector_value t vector_ty values =
  List.fold_left
    (fun current (index, value) ->
      Llvm.build_insertelement current value (const_i32 t index) "vec.insert"
        t.builder)
    (Llvm.undef vector_ty)
    (List.mapi (fun index value -> (index, value)) values)

let require_preamble t ?loc feature =
  match t.preamble with
  | Some preamble -> preamble
  | None ->
      fail ?loc
        "LLVM lowering for %s requires the default preamble; rerun without \
         --no-preamble"
        feature

let matrix_row_base_ptr t matrix_storage (mat : Haven_token.Token.mat_type)
    row_index =
  let raw =
    Llvm.build_pointercast matrix_storage (ptr_type t) "matrix.row.raw"
      t.builder
  in
  let base =
    Llvm.build_mul row_index (const_i32 t mat.columns) "matrix.row.base"
      t.builder
  in
  Llvm.build_in_bounds_gep (float_type t) raw [| base |] "matrix.row.ptr"
    t.builder

let load_matrix_row t row_ptr (mat : Haven_token.Token.mat_type) =
  let elements =
    List.init mat.columns (fun index ->
        let element_ptr =
          Llvm.build_in_bounds_gep (float_type t) row_ptr
            [| const_i32 t index |]
            "matrix.row.element.ptr" t.builder
        in
        Llvm.build_load (float_type t) element_ptr "matrix.row.element"
          t.builder)
  in
  build_vector_value t (llvm_matrix_row_type t mat) elements

let store_matrix_row t row_ptr (mat : Haven_token.Token.mat_type) value =
  List.iter
    (fun index ->
      let element =
        Llvm.build_extractelement value (const_i32 t index) "matrix.row.extract"
          t.builder
      in
      let element_ptr =
        Llvm.build_in_bounds_gep (float_type t) row_ptr
          [| const_i32 t index |]
          "matrix.row.store.ptr" t.builder
      in
      ignore (Llvm.build_store element element_ptr t.builder))
    (List.init mat.columns Fun.id)

let declare_runtime_function llmodule name return_ty param_tys =
  let fn_ty = Llvm.function_type return_ty (Array.of_list param_tys) in
  let fn = Llvm.declare_function name fn_ty llmodule in
  Llvm.set_linkage Llvm.Linkage.External fn;
  Llvm.set_function_call_conv Llvm.CallConv.c fn;
  (fn, fn_ty)

let create_preamble _context _llmodule = ()

let target_codegen_opt_level = function
  | O0 -> Llvm_target.CodeGenOptLevel.None
  | O1 -> Less
  | O2 -> Default
  | O3 -> Aggressive
  | Os -> Default

let pass_pipeline = function
  | O0 -> "globaldce,default<O0>"
  | O1 -> "globaldce,default<O1>"
  | O2 -> "globaldce,default<O2>"
  | O3 -> "globaldce,default<O3>"
  | Os -> "globaldce,default<Os>"

let create_context ?(options = default_codegen_options)
    (pipeline : Analysis.Pipeline.result) =
  initialize_llvm ();
  configure_llvm ();
  let context = Llvm.create_context () in
  let llmodule = Llvm.create_module context "haven" in
  let triple = Llvm_target.Target.default_triple () in
  let target = Llvm_target.Target.by_triple triple in
  let target_machine =
    Llvm_target.TargetMachine.create ~triple
      ~level:(target_codegen_opt_level options.opt_level)
      target
  in
  let data_layout = Llvm_target.TargetMachine.data_layout target_machine in
  Llvm.set_target_triple triple llmodule;
  Llvm.set_data_layout (Llvm_target.DataLayout.as_string data_layout) llmodule;
  let builder = Llvm.builder context in
  let type_env = Analysis.type_env_of_program pipeline.cleaned.program in
  let preamble =
    if options.emit_preamble then Some (create_preamble context llmodule)
    else None
  in
  {
    pipeline;
    context;
    llmodule;
    builder;
    target_machine;
    data_layout;
    preamble;
    type_env;
    expr_annotations = pipeline.typing.annotations.exprs;
    binding_annotations = pipeline.typing.annotations.bindings;
    struct_types = Hashtbl.create 32;
    enum_types = Hashtbl.create 32;
    functions = Hashtbl.create 64;
    globals = Hashtbl.create 64;
    current_function = None;
    next_string_id = 0;
    global_inits_rev = [];
    owned_storage = Hashtbl.create 32;
    ownership_target_storage = Hashtbl.create 32;
    sret_attribute = None;
  }

let current_block_terminated t =
  Llvm.block_terminator (Llvm.insertion_block t.builder) <> None

let position_builder_for_alloca t =
  let fn = current_function t in
  let entry = fn.entry_block in
  match Llvm.instr_begin entry with
  | Llvm.At_end _ -> Llvm.position_at_end entry t.builder
  | Llvm.Before _ as pos -> (
      let rec find_non_alloca = function
        | Llvm.Before inst as here ->
            if Llvm.instr_opcode inst = Llvm.Opcode.Alloca then
              find_non_alloca (Llvm.instr_succ inst)
            else here
        | Llvm.At_end _ as at_end -> at_end
      in
      match find_non_alloca pos with
      | Llvm.Before inst -> Llvm.position_before inst t.builder
      | Llvm.At_end _ -> Llvm.position_at_end entry t.builder)

let build_alloca t ty name =
  let current_block = Llvm.insertion_block t.builder in
  position_builder_for_alloca t;
  let slot = Llvm.build_alloca ty name t.builder in
  Llvm.position_at_end current_block t.builder;
  slot

let aggregate_abi_plan t resolved =
  Option.bind (Analysis.lookup_struct_fields t.type_env dummy_loc resolved)
    (fun fields ->
      let abi_field = function
        | Analysis.ResolvedInt (_, bits) -> C_abi.Integer bits
        | Analysis.ResolvedF64 -> C_abi.Double
        | Analysis.ResolvedNamed _ as inner -> (
            match Analysis.lookup_struct_fields t.type_env dummy_loc inner with
            | Some [ (_, Analysis.ResolvedF64); (_, Analysis.ResolvedF64) ] ->
                let ty = llvm_type_of_resolved t inner in
                if
                  Llvm_target.DataLayout.abi_size ty t.data_layout = 16L
                  && Llvm_target.DataLayout.abi_align ty t.data_layout = 8
                then C_abi.Record [ C_abi.Double; C_abi.Double ]
                else C_abi.Other
            | _ -> C_abi.Other)
        | _ -> C_abi.Other
      in
      let plan =
        C_abi.aggregate_plan
          (Llvm.target_triple t.llmodule)
          (List.map (fun (_, ty) -> abi_field ty) fields)
      in
      Option.bind plan (fun plan ->
          let ty = llvm_type_of_resolved t resolved in
          if
            Llvm_target.DataLayout.abi_size ty t.data_layout = plan.size
            && Llvm_target.DataLayout.abi_align ty t.data_layout = plan.align
          then Some plan
          else None))

let abi_coercion t ~result resolved =
  match aggregate_abi_plan t resolved with
  | None -> C_abi.Identity
  | Some plan -> if result then plan.result else plan.argument

let abi_type t ~result resolved =
  match abi_coercion t ~result resolved with
  | C_abi.Identity -> llvm_type_of_resolved t resolved
  | C_abi.I64 -> i64_type t
  | C_abi.I64_pair -> Llvm.array_type (i64_type t) 2
  | C_abi.Double_array count -> Llvm.array_type (double_type t) count
  | C_abi.Indirect -> if result then void_type t else ptr_type t

let abi_indirect_result t ret = abi_coercion t ~result:true ret = C_abi.Indirect

let sret_attribute t =
  match t.sret_attribute with
  | Some attr -> attr
  | None ->
      (* The OCaml bindings lack LLVMCreateTypeAttribute. Parsing the exact
         physical result type obtains a context-owned typed attribute without
         depending on the bindings' private C representation. *)
      let module_ =
        Llvm_irreader.parse_ir t.context
          (Llvm.MemoryBuffer.of_string
             "declare void @result(ptr sret([6 x double]))")
      in
      let fn = Option.get (Llvm.lookup_function "result" module_) in
      let attr = (Llvm.function_attrs fn (Llvm.AttrIndex.Param 0)).(0) in
      Llvm.dispose_module module_;
      t.sret_attribute <- Some attr;
      attr

let add_abi_attrs t add_attr value params ret =
  let indirect = abi_indirect_result t ret in
  if indirect then (
    add_attr value (sret_attribute t) (Llvm.AttrIndex.Param 0);
    add_attr value
      (Llvm.create_enum_attr t.context "align" 8L)
      (Llvm.AttrIndex.Param 0));
  add_integer_abi_attrs t
    ~param_offset:(if indirect then 1 else 0)
    add_attr value params ret

let abi_function_type t ~intrinsic params ret vararg =
  let lower ~result ty =
    if intrinsic then llvm_type_of_resolved t ty else abi_type t ~result ty
  in
  let params = List.map (lower ~result:false) params in
  let params =
    Array.of_list
      (if (not intrinsic) && abi_indirect_result t ret then ptr_type t :: params
       else params)
  in
  if vararg then Llvm.var_arg_function_type (lower ~result:true ret) params
  else Llvm.function_type (lower ~result:true ret) params

let pack_abi_value t ?(result = false) resolved value =
  match abi_coercion t ~result resolved with
  | C_abi.Identity -> value
  | C_abi.Indirect ->
      let slot = build_alloca t (llvm_type_of_resolved t resolved) "abi.copy" in
      ignore (Llvm.build_store value slot t.builder);
      slot
  | C_abi.I64 | C_abi.I64_pair | C_abi.Double_array _ ->
      (* The supported classes have no padding and equal logical/physical sizes.
       The physical scratch type is at least as aligned as the logical one. *)
      let physical = abi_type t ~result resolved in
      let slot = build_alloca t physical "abi.pack" in
      ignore (Llvm.build_store value slot t.builder);
      Llvm.build_load physical slot "abi.value" t.builder

let unpack_abi_value t ?(result = false) resolved value =
  match abi_coercion t ~result resolved with
  | C_abi.Identity -> value
  | C_abi.Indirect ->
      Llvm.build_load
        (llvm_type_of_resolved t resolved)
        value "abi.record" t.builder
  | C_abi.I64 | C_abi.I64_pair | C_abi.Double_array _ ->
      let slot = build_alloca t (abi_type t ~result resolved) "abi.unpack" in
      ignore (Llvm.build_store value slot t.builder);
      Llvm.build_load
        (llvm_type_of_resolved t resolved)
        slot "abi.record" t.builder

let create_string_literal t value =
  let name = Printf.sprintf ".str.%d" t.next_string_id in
  t.next_string_id <- t.next_string_id + 1;
  let init = Llvm.const_stringz t.context value in
  let global = Llvm.define_global name init t.llmodule in
  Llvm.set_linkage Llvm.Linkage.Private global;
  Llvm.set_global_constant true global;
  let zero = Llvm.const_int (i32_type t) 0 in
  Llvm.const_in_bounds_gep (Llvm.type_of init) global [| zero; zero |]

let create_unicode_string_literal t value =
  let scalars = Haven_token.Token.utf32_of_string value in
  let n = t.next_string_id in
  t.next_string_id <- n + 1;
  let data =
    Llvm.const_array (i32_type t)
      (Array.of_list (List.map (const_i32 t) scalars))
  in
  let global =
    Llvm.define_global (Printf.sprintf ".str.scalars.%d" n) data t.llmodule
  in
  Llvm.set_linkage Llvm.Linkage.Private global;
  Llvm.set_global_constant true global;
  let count = Llvm.const_int (i64_type t) (List.length scalars) in
  let init =
    Llvm.const_struct t.context
      [|
        global;
        count;
        count;
        Llvm.const_int (i64_type t) 4;
        Llvm.const_int (i64_type t) 4;
        Llvm.const_null (ptr_type t);
        Llvm.const_null (ptr_type t);
        const_i32 t (-1);
      |]
  in
  let descriptor =
    Llvm.define_global (Printf.sprintf ".str.text.%d" n) init t.llmodule
  in
  Llvm.set_linkage Llvm.Linkage.Private descriptor;
  Llvm.set_global_constant true descriptor;
  descriptor

let constant_is_signed = function
  | Analysis.ResolvedInt (Haven_token.Token.Signed, _) -> true
  | _ -> false

let normalize_integer_constant source value =
  match source with
  | Analysis.ResolvedInt (Haven_token.Token.Unsigned, bits) when bits < 64 ->
      Int64.logand value (Int64.pred (Int64.shift_left 1L bits))
  | _ -> value

let integer_constant_as_float source value =
  let value = normalize_integer_constant source value in
  match source with
  | Analysis.ResolvedInt (Haven_token.Token.Unsigned, 64) when value < 0L ->
      float_of_string (Printf.sprintf "%Lu" value)
  | _ -> Int64.to_float value

let float_constant_as_integer target value =
  match target with
  | Analysis.ResolvedInt (signedness, bits) when bits <= 64 ->
      let value = Float.trunc value in
      let signed = signedness = Haven_token.Token.Signed in
      let bound = 2. ** float_of_int (if signed then bits - 1 else bits) in
      let minimum = if signed then -.bound else 0.0 in
      if (not (Float.is_finite value)) || value < minimum || value >= bound then
        None
      else if (not signed) && bits = 64 && value >= 2. ** 63. then
        Some (Int64.logor Int64.min_int (Int64.of_float (value -. (2. ** 63.))))
      else Some (Int64.of_float value)
  | _ -> None

let constant_cast t value source target =
  if Analysis.equal_resolved_type source target then Some value
  else
    match (source, target) with
    | Analysis.ResolvedInt _, Analysis.ResolvedInt (_, bits) ->
        Option.map
          (fun constant ->
            Llvm.const_of_int64
              (Llvm.integer_type t.context bits)
              (normalize_integer_constant source constant)
              (constant_is_signed source))
          (Llvm.int64_of_const value)
    | Analysis.ResolvedInt _, (Analysis.ResolvedFloat | Analysis.ResolvedF64) ->
        Option.map
          (fun constant ->
            Llvm.const_float
              (llvm_type_of_resolved t target)
              (integer_constant_as_float source constant))
          (Llvm.int64_of_const value)
    | ( (Analysis.ResolvedFloat | Analysis.ResolvedF64),
        Analysis.ResolvedInt (_, bits) ) ->
        Option.bind (Llvm.float_of_const value) (fun constant ->
            Option.map
              (fun integer ->
                Llvm.const_of_int64
                  (Llvm.integer_type t.context bits)
                  integer
                  (constant_is_signed target))
              (float_constant_as_integer target constant))
    | ( (Analysis.ResolvedFloat | Analysis.ResolvedF64),
        (Analysis.ResolvedFloat | Analysis.ResolvedF64) ) ->
        Option.map
          (Llvm.const_float (llvm_type_of_resolved t target))
          (Llvm.float_of_const value)
    | source, target
      when Analysis.resolved_is_pointerish source
           && Analysis.resolved_is_pointerish target ->
        Some (Llvm.const_pointercast value (ptr_type t))
    | source, Analysis.ResolvedInt (_, bits)
      when Analysis.resolved_is_pointerish source ->
        Some (Llvm.const_ptrtoint value (Llvm.integer_type t.context bits))
    | Analysis.ResolvedInt _, target when Analysis.resolved_is_pointerish target
      ->
        Some (Llvm.const_inttoptr value (ptr_type t))
    | _ -> None

let rec constant_of_expr t (expr : Core.expression) =
  let resolved = expr_resolved_type t expr in
  match expr.value with
  | Core.Literal lit -> constant_of_literal t expr.loc resolved lit
  | Core.Nil when Analysis.resolved_is_pointerish resolved ->
      Some (Llvm.const_null (llvm_type_of_resolved t resolved))
  | Core.Zero -> Some (zero_constant t resolved)
  | Core.Fill inner ->
      Option.bind (constant_of_expr t inner) (fun value ->
          Option.map
            (fun scalar ->
              let count =
                match resolved with
                | Analysis.ResolvedVec vec -> vec.dimension
                | Analysis.ResolvedMatrix mat -> mat.rows * mat.columns
                | _ -> fail ~loc:expr.loc "invalid fill target"
              in
              Llvm.const_vector (Array.make count scalar))
            (constant_cast t value
               (expr_resolved_type t inner)
               Analysis.ResolvedFloat))
  | Core.As cast ->
      Option.bind (constant_of_expr t cast.value.inner) (fun value ->
          constant_cast t value (expr_resolved_type t cast.value.inner) resolved)
  | Core.SizeExpr inner ->
      let size =
        Llvm_target.DataLayout.abi_size
          (llvm_type_of_resolved t (expr_resolved_type t inner))
          t.data_layout
      in
      Some (Llvm.const_int (i64_type t) (Int64.to_int size))
  | Core.SizeType ty -> (
      match Analysis.resolve_core_type t.type_env [] [] ty.loc ty with
      | Some resolved_ty ->
          let size =
            Llvm_target.DataLayout.abi_size
              (llvm_type_of_resolved t resolved_ty)
              t.data_layout
          in
          Some (Llvm.const_int (i64_type t) (Int64.to_int size))
      | None -> None)
  | Core.Initializer init -> constant_of_initializer t expr.loc resolved init
  | _ -> None

and constant_of_literal t loc resolved (lit : Core.literal) =
  match (lit.value, resolved) with
  | Core.Integer value, Analysis.ResolvedInt (_, bits) ->
      Some (Llvm.const_int (Llvm.integer_type t.context bits) value)
  | Core.Bool value, Analysis.ResolvedInt (_, bits) ->
      Some
        (Llvm.const_int
           (Llvm.integer_type t.context bits)
           (if value then 1 else 0))
  | Core.Integer value, (Analysis.ResolvedFloat | Analysis.ResolvedF64) ->
      Some
        (Llvm.const_float
           (llvm_type_of_resolved t resolved)
           (float_of_int value))
  | Core.Float value, (Analysis.ResolvedFloat | Analysis.ResolvedF64) ->
      Some (Llvm.const_float (llvm_type_of_resolved t resolved) value)
  | Core.Char value, Analysis.ResolvedInt (_, bits) ->
      Some (Llvm.const_int (Llvm.integer_type t.context bits) (Char.code value))
  | Core.String value, Analysis.ResolvedString ->
      Some (create_unicode_string_literal t value)
  | Core.String value, Analysis.ResolvedNamed ("cstr", []) ->
      Some (create_string_literal t value)
  | Core.Enum enum_lit, Analysis.ResolvedNamed _ ->
      constant_of_enum_literal t loc resolved enum_lit
  | Core.Vector vec, Analysis.ResolvedVec _ ->
      let values =
        List.map (constant_for_type t Analysis.ResolvedFloat) vec.value.elements
      in
      if List.for_all Option.is_some values then
        Some (Llvm.const_vector (Array.of_list (List.map Option.get values)))
      else None
  | Core.Matrix mat, Analysis.ResolvedMatrix resolved_mat ->
      let values =
        List.map
          (fun (row : Core.expression) ->
            match expr_resolved_type t row with
            | Analysis.ResolvedVec vec when vec.dimension = resolved_mat.columns
              -> (
                match constant_of_expr t row with
                | Some row_value ->
                    Some
                      (List.init resolved_mat.columns (fun index ->
                           Llvm.const_extractelement row_value
                             (const_i32 t index)))
                | None -> None)
            | Analysis.ResolvedVec vec ->
                fail ~loc:row.loc
                  "matrix row has width %d but the matrix expects width %d \
                   during LLVM lowering"
                  vec.dimension resolved_mat.columns
            | _ ->
                fail ~loc:row.loc
                  "matrix rows must be vector expressions during LLVM lowering")
          mat.value.rows
      in
      if List.for_all Option.is_some values then
        let vector_ty = llvm_matrix_flat_type t resolved_mat in
        Some
          (Llvm.const_bitcast
             (Llvm.const_vector
                (Array.of_list (List.concat (List.map Option.get values))))
             vector_ty)
      else None
  | _ -> None

and constant_of_enum_literal t loc resolved (enum_lit : Core.enum_literal) =
  match
    Analysis.lookup_enum_variant t.type_env loc resolved
      enum_lit.value.enum_variant.value
  with
  | Some (_, []) ->
      let tag =
        enum_tag_value enum_lit.value.enum_variant.value resolved t.type_env loc
      in
      Some (Llvm.const_int (i32_type t) tag)
  | Some (_, _ :: _) | None -> None

and constant_for_type t target expr =
  Option.bind (constant_of_expr t expr) (fun value ->
      let source = expr_resolved_type t expr in
      match constant_cast t value source target with
      | Some value -> Some value
      | None -> (
          match Analysis.lookup_struct_fields t.type_env expr.loc target with
          | Some [ (_, field_ty) ]
            when Analysis.resolved_compatible source field_ty ->
              Option.map
                (fun field ->
                  Llvm.const_named_struct
                    (llvm_type_of_resolved t target)
                    [| field |])
                (constant_cast t value source field_ty)
          | _ -> None))

and constant_of_initializer t loc resolved init =
  match resolved with
  | Analysis.ResolvedArray (inner, _) ->
      let elements = List.map (constant_for_type t inner) init.value.exprs in
      if List.for_all Option.is_some elements then
        let element_ty = llvm_type_of_resolved t inner in
        Some
          (Llvm.const_array element_ty
             (Array.of_list (List.map Option.get elements)))
      else None
  | Analysis.ResolvedNamed _ as struct_ty -> (
      match Analysis.lookup_struct_fields t.type_env loc struct_ty with
      | Some fields ->
          let elements =
            List.map2
              (fun expr (_, ty) -> constant_for_type t ty expr)
              init.value.exprs fields
          in
          if List.for_all Option.is_some elements then
            let llvm_ty = llvm_type_of_resolved t struct_ty in
            Some
              (Llvm.const_named_struct llvm_ty
                 (Array.of_list (List.map Option.get elements)))
          else None
      | None -> None)
  | Analysis.ResolvedVec _ ->
      let elements =
        List.map (constant_for_type t Analysis.ResolvedFloat) init.value.exprs
      in
      if List.for_all Option.is_some elements then
        Some (Llvm.const_vector (Array.of_list (List.map Option.get elements)))
      else None
  | Analysis.ResolvedMatrix mat ->
      let elements =
        List.map (constant_for_type t Analysis.ResolvedFloat) init.value.exprs
      in
      if List.for_all Option.is_some elements then
        Some
          (Llvm.const_bitcast
             (Llvm.const_vector (Array.of_list (List.map Option.get elements)))
             (llvm_matrix_flat_type t mat))
      else None
  | _ -> None

and enum_tag_value variant_name resolved type_env loc =
  match Analysis.lookup_enum_decl type_env loc resolved with
  | Some (decl, _) ->
      let rec loop index = function
        | [] ->
            fail ~loc "enum variant %s not found while lowering" variant_name
        | (variant : Core.enum_variant) :: rest ->
            if String.equal variant.value.name.value variant_name then index
            else loop (index + 1) rest
      in
      loop 0 decl.value.variants
  | None -> fail ~loc "failed to find enum declaration while lowering"

let resolved_is_signed = function
  | Analysis.ResolvedInt (Haven_token.Token.Signed, _) -> true
  | _ -> false

let resolved_is_float = function
  | Analysis.ResolvedFloat | Analysis.ResolvedF64 -> true
  | _ -> false

let emit_cast t value source target =
  if Analysis.equal_resolved_type source target then value
  else
    match (source, target) with
    | Analysis.ResolvedInt (_, sbits), Analysis.ResolvedInt (_, tbits) ->
        let dest_ty = Llvm.integer_type t.context tbits in
        if sbits = tbits then
          Llvm.build_bitcast value dest_ty "int.cast" t.builder
        else if sbits < tbits then
          if resolved_is_signed source then
            Llvm.build_sext value dest_ty "sext" t.builder
          else Llvm.build_zext value dest_ty "zext" t.builder
        else Llvm.build_trunc value dest_ty "trunc" t.builder
    | Analysis.ResolvedInt _, (Analysis.ResolvedFloat | Analysis.ResolvedF64) ->
        if resolved_is_signed source then
          Llvm.build_sitofp value
            (llvm_type_of_resolved t target)
            "sitofp" t.builder
        else
          Llvm.build_uitofp value
            (llvm_type_of_resolved t target)
            "uitofp" t.builder
    | ( (Analysis.ResolvedFloat | Analysis.ResolvedF64),
        Analysis.ResolvedInt (_, bits) ) ->
        if resolved_is_signed target then
          Llvm.build_fptosi value
            (Llvm.integer_type t.context bits)
            "fptosi" t.builder
        else
          Llvm.build_fptoui value
            (Llvm.integer_type t.context bits)
            "fptoui" t.builder
    | Analysis.ResolvedFloat, Analysis.ResolvedF64 ->
        Llvm.build_fpext value (double_type t) "fpext" t.builder
    | Analysis.ResolvedF64, Analysis.ResolvedFloat ->
        Llvm.build_fptrunc value (float_type t) "fptrunc" t.builder
    | source, target
      when Analysis.resolved_is_pointerish source
           && Analysis.resolved_is_pointerish target ->
        Llvm.build_pointercast value (ptr_type t) "ptr.cast" t.builder
    | source, Analysis.ResolvedInt (_, bits)
      when Analysis.resolved_is_pointerish source ->
        Llvm.build_ptrtoint value
          (Llvm.integer_type t.context bits)
          "ptrtoint" t.builder
    | Analysis.ResolvedInt _, target when Analysis.resolved_is_pointerish target
      ->
        Llvm.build_inttoptr value (ptr_type t) "inttoptr" t.builder
    | _ ->
        fail "unsupported cast from %s to %s during LLVM lowering"
          (mangle_resolved_ty source)
          (mangle_resolved_ty target)

let lookup_lifecycle t = function
  | Analysis.ResolvedNamed (name, _) ->
      Analysis.lookup_type_lifecycle t.type_env name
  | _ -> None

let emit_lifecycle_call t _resolved (fn_decl : Core.function_decl) storage
    extra_args =
  match lookup_function_symbol t fn_decl.value.name.value with
  | Function_symbol
      {
        fn;
        fn_type;
        resolved_type = Analysis.ResolvedFunction (params, ret, _);
        named_params;
        _;
      } -> (
      if named_params <> 1 + List.length extra_args then
        fail ~loc:fn_decl.loc
          "lifecycle hook %s expected %d argument(s), but lowering produced %d"
          fn_decl.value.name.value named_params
          (1 + List.length extra_args);
      if not (Analysis.equal_resolved_type ret Analysis.ResolvedVoid) then
        fail ~loc:fn_decl.loc "lifecycle hook %s must return void"
          fn_decl.value.name.value;
      match params with
      | self_param :: extra_param_tys
        when Analysis.resolved_is_pointerish self_param
             && List.length extra_param_tys = List.length extra_args ->
          let args =
            List.map2 (pack_abi_value t) params (storage :: extra_args)
          in
          let call =
            Llvm.build_call fn_type fn (Array.of_list args) "" t.builder
          in
          add_abi_attrs t Llvm.add_call_site_attr call params ret
      | self_param :: _ when not (Analysis.resolved_is_pointerish self_param) ->
          fail ~loc:fn_decl.loc
            "lifecycle hook %s self parameter must be pointer-like"
            fn_decl.value.name.value
      | _ ->
          fail ~loc:fn_decl.loc
            "lifecycle hook %s must start with exactly one self parameter"
            fn_decl.value.name.value)
  | Function_symbol _ ->
      fail ~loc:fn_decl.loc
        "lifecycle hook %s did not resolve to a callable function type"
        fn_decl.value.name.value
  | Variable_symbol _ ->
      fail ~loc:fn_decl.loc
        "lifecycle hook %s unexpectedly resolved to a variable"
        fn_decl.value.name.value

let emit_default_constructor_call t resolved storage =
  match lookup_lifecycle t resolved with
  | Some { construct = Some fn_decl; _ }
    when Analysis.lifecycle_user_params fn_decl = [] ->
      emit_lifecycle_call t resolved fn_decl storage []
  | _ -> ()

let emit_constructor_call t resolved storage extra_args =
  match lookup_lifecycle t resolved with
  | Some { construct = Some fn_decl; _ } ->
      emit_lifecycle_call t resolved fn_decl storage extra_args
  | _ -> ()

let emit_destructor_call t resolved storage =
  match lookup_lifecycle t resolved with
  | Some { destruct = Some fn_decl; _ } ->
      emit_lifecycle_call t resolved fn_decl storage []
  | _ -> ()

let rec resolved_has_destructor_hook t = function
  | Analysis.ResolvedNamed (name, _) as resolved -> (
      match Analysis.lookup_named_type t.type_env name with
      | Some (Analysis.TypeStruct (decl, lifecycle)) ->
          Option.is_some lifecycle.destruct
          || List.exists
               (fun (field : Core.struct_field) ->
                 match
                   Analysis.resolve_core_type t.type_env [] [] field.loc
                     field.value.ty
                 with
                 | Some field_ty -> resolved_has_destructor_hook t field_ty
                 | None -> false)
               decl.value.fields
      | Some (Analysis.TypeEnum (decl, lifecycle)) -> (
          Option.is_some lifecycle.destruct
          ||
          match Analysis.lookup_enum_decl t.type_env dummy_loc resolved with
          | Some (_, subst) ->
              List.exists
                (fun (variant : Core.enum_variant) ->
                  List.exists
                    (fun inner_ty ->
                      match
                        Analysis.resolve_core_type t.type_env [] subst
                          variant.loc inner_ty
                      with
                      | Some resolved_inner ->
                          resolved_has_destructor_hook t resolved_inner
                      | None -> false)
                    variant.value.inner_tys)
                decl.value.variants
          | None -> false)
      | Some (Analysis.TypeAlias alias) -> (
          match Analysis.resolve_core_type t.type_env [] [] dummy_loc alias with
          | Some alias_ty -> resolved_has_destructor_hook t alias_ty
          | None -> false)
      | Some (Analysis.TypeForward lifecycle) ->
          Option.is_some lifecycle.destruct
      | None -> false)
  | Analysis.ResolvedArray (inner, _) -> resolved_has_destructor_hook t inner
  | _ -> false

let rec emit_default_initialize_storage ?(run_constructor = true) t resolved
    storage =
  ignore
    (Llvm.build_store
       (Llvm.const_null (llvm_type_of_resolved t resolved))
       storage t.builder);
  match resolved with
  | Analysis.ResolvedArray (inner, count) ->
      for index = 0 to count - 1 do
        let zero = Llvm.const_int (i32_type t) 0 in
        let idx = Llvm.const_int (i32_type t) index in
        let element_ptr =
          Llvm.build_in_bounds_gep
            (llvm_type_of_resolved t resolved)
            storage [| zero; idx |] "array.init.elem" t.builder
        in
        emit_default_initialize_storage t inner element_ptr
      done
  | Analysis.ResolvedNamed (name, _) -> (
      match Analysis.lookup_named_type t.type_env name with
      | Some (Analysis.TypeStruct (decl, _)) ->
          let struct_ty = llvm_type_of_resolved t resolved in
          List.iteri
            (fun index (field : Core.struct_field) ->
              match
                Analysis.resolve_core_type t.type_env [] [] field.loc
                  field.value.ty
              with
              | Some field_ty ->
                  let field_ptr =
                    Llvm.build_struct_gep struct_ty storage index "field.init"
                      t.builder
                  in
                  emit_default_initialize_storage t field_ty field_ptr
              | None -> ())
            decl.value.fields;
          if run_constructor then
            emit_default_constructor_call t resolved storage
      | Some (Analysis.TypeEnum _) | Some (Analysis.TypeForward _) ->
          if run_constructor then
            emit_default_constructor_call t resolved storage
      | Some (Analysis.TypeAlias alias) -> (
          match Analysis.resolve_core_type t.type_env [] [] dummy_loc alias with
          | Some alias_ty ->
              emit_default_initialize_storage ~run_constructor t alias_ty
                storage
          | None -> ())
      | None -> ())
  | _ -> ()

and emit_recursive_destruct_on_storage t resolved storage =
  match resolved with
  | Analysis.ResolvedArray (inner, count) ->
      for index = count - 1 downto 0 do
        let zero = Llvm.const_int (i32_type t) 0 in
        let idx = Llvm.const_int (i32_type t) index in
        let element_ptr =
          Llvm.build_in_bounds_gep
            (llvm_type_of_resolved t resolved)
            storage [| zero; idx |] "array.drop.elem" t.builder
        in
        emit_recursive_destruct_on_storage t inner element_ptr
      done
  | Analysis.ResolvedNamed (name, _) -> (
      match Analysis.lookup_named_type t.type_env name with
      | Some (Analysis.TypeStruct (decl, _)) ->
          emit_destructor_call t resolved storage;
          let struct_ty = llvm_type_of_resolved t resolved in
          List.iteri
            (fun index (field : Core.struct_field) ->
              match
                Analysis.resolve_core_type t.type_env [] [] field.loc
                  field.value.ty
              with
              | Some field_ty ->
                  let field_ptr =
                    Llvm.build_struct_gep struct_ty storage index "field.drop"
                      t.builder
                  in
                  emit_recursive_destruct_on_storage t field_ty field_ptr
              | None -> ())
            decl.value.fields
      | Some (Analysis.TypeEnum (_, _)) ->
          emit_destructor_call t resolved storage
      | Some (Analysis.TypeAlias alias) -> (
          match Analysis.resolve_core_type t.type_env [] [] dummy_loc alias with
          | Some alias_ty ->
              emit_recursive_destruct_on_storage t alias_ty storage
          | None -> ())
      | Some (Analysis.TypeForward _) -> emit_destructor_call t resolved storage
      | None -> ())
  | _ -> ()

let ensure_storage t resolved value =
  let slot = build_alloca t (llvm_type_of_resolved t resolved) "spill" in
  ignore (Llvm.build_store value slot t.builder);
  slot

let coerce_store_value t ?loc value source target =
  if Analysis.equal_resolved_type source target then
    emit_cast t value source target
  else
    match
      Analysis.lookup_struct_fields t.type_env
        (with_default dummy_loc loc)
        target
    with
    | Some [ (_, field_ty) ] when Analysis.resolved_compatible source field_ty
      ->
        let cast_field = emit_cast t value source field_ty in
        Llvm.build_insertvalue
          (Llvm.undef (llvm_type_of_resolved t target))
          cast_field 0 "struct.coerce" t.builder
    | _ -> emit_cast t value source target

let memory_call t name return_ty values =
  let fn_ty = Llvm.function_type return_ty (Array.map Llvm.type_of values) in
  let fn = Llvm.declare_function name fn_ty t.llmodule in
  Llvm.build_call fn_ty fn values
    (if return_ty = void_type t then "" else "memory")
    t.builder

let managed_ownership t kind mode value =
  let name =
    match (mode, kind) with
    | Gc, Analysis.Retain -> "__haven_gc_ref"
    | Gc, Analysis.Release -> "__haven_gc_unref"
    | Rc, Analysis.Retain -> "__haven_rc_ref"
    | Rc, Analysis.Release -> "__haven_rc_unref"
    | WeakRc, Analysis.Retain -> "__haven_weak_ref"
    | WeakRc, Analysis.Release -> "__haven_weak_unref"
    | Manual, _ -> fail "manual pointer in managed ownership"
  in
  ignore (memory_call t name (void_type t) [| value |])

let release_guard t (mode, value) =
  if mode = Gc then
    ignore (memory_call t "__haven_gc_unpin" (void_type t) [| value |]);
  managed_ownership t Analysis.Release mode value

let emit_guard_exits t minimum_depth =
  List.iter
    (fun (depth, guards) ->
      if depth >= minimum_depth then List.iter (release_guard t) !guards)
    (current_function t).guard_frames

(* Retain identity before exposing a destination, before any RHS safepoint. *)
let dereference_pointer t resolved value =
  match resolved with
  | Analysis.ResolvedManaged (((Gc | Rc) as mode), _) ->
      ignore (memory_call t "__haven_require_pointer" (void_type t) [| value |]);
      managed_ownership t Analysis.Retain mode value;
      (match (current_function t).guard_frames with
      | (_, guards) :: _ -> guards := (mode, value) :: !guards
      | [] -> fail "managed dereference outside expression guard");
      if mode = Gc then memory_call t "__haven_gc_pin" (ptr_type t) [| value |]
      else value
  | Analysis.ResolvedPointer _ | Analysis.ResolvedCell _ ->
      ignore (memory_call t "__haven_require_pointer" (void_type t) [| value |]);
      value
  | _ -> fail "unsupported dereference target"

(* The same typed traversal describes stack roots, tracing edges and RC drops.
   Managed pointers stop recursion; pointee graphs are traversed by the runtime. *)
let rec walk_memory_fields t resolved storage visit =
  match resolved with
  | Analysis.ResolvedManaged (mode, _) -> visit mode storage
  | Analysis.ResolvedArray (inner, count)
    when Analysis.resolved_contains_ownership t.type_env [] dummy_loc inner ->
      for i = 0 to count - 1 do
        let ptr =
          Llvm.build_in_bounds_gep
            (llvm_type_of_resolved t resolved)
            storage
            [| const_i32 t 0; const_i32 t i |]
            "memory.element" t.builder
        in
        walk_memory_fields t inner ptr visit
      done
  | Analysis.ResolvedNamed _ ->
      Option.iter
        (List.iteri (fun i (_, ty) ->
             if Analysis.resolved_contains_ownership t.type_env [] dummy_loc ty
             then
               walk_memory_fields t ty
                 (Llvm.build_struct_gep
                    (llvm_type_of_resolved t resolved)
                    storage i "memory.field" t.builder)
                 visit))
        (Analysis.lookup_struct_fields t.type_env dummy_loc resolved)
  | _ -> ()

let memory_visitor t mode inner =
  let name =
    "__haven_visit." ^ memory_kind_to_string mode ^ mangle_resolved_ty inner
    |> sanitize_name
  in
  match Llvm.lookup_function name t.llmodule with
  | Some fn -> fn
  | None ->
      let saved = Llvm.insertion_block t.builder in
      let fn =
        Llvm.define_function name
          (Llvm.function_type (void_type t) [| ptr_type t; i32_type t |])
          t.llmodule
      in
      Llvm.set_linkage Llvm.Linkage.Internal fn;
      Llvm.position_at_end (Llvm.entry_block fn) t.builder;
      if mode = Rc then
        emit_recursive_destruct_on_storage t inner (Llvm.param fn 0);
      walk_memory_fields t inner (Llvm.param fn 0) (fun field_mode ptr ->
          let value =
            Llvm.build_load (ptr_type t) ptr "memory.child" t.builder
          in
          if mode = Gc then
            ignore (memory_call t "__haven_gc_mark" (void_type t) [| value |])
          else managed_ownership t Analysis.Release field_mode value);
      ignore (Llvm.build_ret_void t.builder);
      Llvm.position_at_end saved t.builder;
      fn

let finish_gc_store t resolved storage =
  walk_memory_fields t resolved storage (fun mode ptr ->
      if mode = Gc then
        let value = Llvm.build_load (ptr_type t) ptr "gc.edge" t.builder in
        ignore
          (memory_call t "__haven_gc_finish_store" (void_type t)
             [| ptr; value |]))

let rec emit_ownership_on_storage ?(root = false) t kind resolved storage =
  match resolved with
  | Analysis.ResolvedManaged (mode, _) ->
      let value =
        Llvm.build_load (ptr_type t) storage "managed.handle" t.builder
      in
      if mode = Gc && kind = Analysis.Release && not root then
        ignore
          (memory_call t "__haven_gc_unref_slot" (void_type t)
             [| storage; value |])
      else managed_ownership t kind mode value
  | Analysis.ResolvedArray (inner, count) ->
      for index = 0 to count - 1 do
        let zero = Llvm.const_int (i32_type t) 0 in
        let idx = Llvm.const_int (i32_type t) index in
        let element_ptr =
          Llvm.build_in_bounds_gep
            (llvm_type_of_resolved t resolved)
            storage [| zero; idx |] "array.elem" t.builder
        in
        emit_ownership_on_storage ~root t kind inner element_ptr
      done
  | Analysis.ResolvedNamed _ as named ->
      emit_ownership_on_named ~root t kind named storage
  | Analysis.ResolvedPointer _ | Analysis.ResolvedCell _
  | Analysis.ResolvedString | Analysis.ResolvedInt _ | Analysis.ResolvedFloat
  | Analysis.ResolvedF64 | Analysis.ResolvedVoid | Analysis.ResolvedFunction _
  | Analysis.ResolvedGenericParam _ ->
      ()
  | Analysis.ResolvedVec _ | Analysis.ResolvedMatrix _
  | Analysis.ResolvedVecHole | Analysis.ResolvedMatrixHole ->
      ()

and emit_ownership_on_named ~root t kind resolved storage =
  match resolved with
  | Analysis.ResolvedNamed (name, _args) -> (
      match Analysis.lookup_named_type t.type_env name with
      | Some (Analysis.TypeStruct (decl, _)) ->
          let field_types =
            with_default []
              (Analysis.lookup_struct_fields t.type_env decl.loc resolved)
          in
          let struct_ty = llvm_type_of_resolved t resolved in
          List.iteri
            (fun index (_, field_ty) ->
              let field_ptr =
                Llvm.build_struct_gep struct_ty storage index "field" t.builder
              in
              emit_ownership_on_storage ~root t kind field_ty field_ptr)
            field_types
      | Some (Analysis.TypeEnum (decl, _)) ->
          emit_ownership_on_enum ~root t kind resolved decl storage
      | Some (Analysis.TypeAlias alias) -> (
          match Analysis.resolve_core_type t.type_env [] [] dummy_loc alias with
          | Some alias_ty ->
              emit_ownership_on_storage ~root t kind alias_ty storage
          | None -> ())
      | Some (Analysis.TypeForward _) | None -> ())
  | _ -> ()

and emit_ownership_on_enum ~root t kind resolved decl storage =
  match Analysis.lookup_enum_decl t.type_env decl.loc resolved with
  | Some (_, subst) ->
      let owned_variants =
        List.filter_map
          (fun (variant : Core.enum_variant) ->
            let rec resolve_payloads acc = function
              | [] -> List.rev acc
              | inner_ty :: rest -> (
                  match
                    Analysis.resolve_core_type t.type_env [] subst variant.loc
                      inner_ty
                  with
                  | Some resolved_inner ->
                      resolve_payloads (resolved_inner :: acc) rest
                  | None ->
                      fail ~loc:variant.loc
                        "failed to resolve enum payload for %s"
                        variant.value.name.value)
            in
            match resolve_payloads [] variant.value.inner_tys with
            | [] -> None
            | payload_tys ->
                if
                  List.exists
                    (Analysis.resolved_contains_ownership t.type_env []
                       variant.loc)
                    payload_tys
                then Some (variant, payload_tys)
                else None)
          decl.value.variants
      in
      if owned_variants <> [] then (
        let enum_ty = llvm_type_of_resolved t resolved in
        let tag_ptr =
          Llvm.build_struct_gep enum_ty storage 0 "enum.tag" t.builder
        in
        let buf_ptr =
          Llvm.build_struct_gep enum_ty storage 1 "enum.buf" t.builder
        in
        let tag =
          Llvm.build_load (i32_type t) tag_ptr "enum.tag.value" t.builder
        in
        let current_block = Llvm.insertion_block t.builder in
        let fn_value = Llvm.block_parent current_block in
        let end_block = Llvm.append_block t.context "enum.own.end" fn_value in
        let default_block =
          Llvm.append_block t.context "enum.own.default" fn_value
        in
        let switch =
          Llvm.build_switch tag default_block
            (List.length owned_variants)
            t.builder
        in
        List.iter
          (fun ((variant : Core.enum_variant), payload_tys) ->
            let tag_value =
              enum_tag_value variant.value.name.value resolved t.type_env
                variant.loc
            in
            let arm_block =
              Llvm.append_block t.context "enum.own.arm" fn_value
            in
            Llvm.add_case switch
              (Llvm.const_int (i32_type t) tag_value)
              arm_block;
            Llvm.position_at_end arm_block t.builder;
            List.iter
              (fun (payload_ty, payload_ptr) ->
                if
                  Analysis.resolved_contains_ownership t.type_env [] variant.loc
                    payload_ty
                then
                  emit_ownership_on_storage ~root t kind payload_ty payload_ptr)
              (enum_payload_fields t ~loc:variant.loc payload_tys buf_ptr);
            ignore (Llvm.build_br end_block t.builder))
          owned_variants;
        Llvm.position_at_end default_block t.builder;
        ignore (Llvm.build_br end_block t.builder);
        Llvm.position_at_end end_block t.builder)
  | None -> ()

let emit_ownership_on_value t kind resolved value =
  match resolved with
  | Analysis.ResolvedManaged (mode, _) -> managed_ownership t kind mode value
  | _ ->
      let storage = ensure_storage t resolved value in
      emit_ownership_on_storage ~root:true t kind resolved storage

let collection_copy_visitor t mode element =
  let name =
    "__haven_copy." ^ memory_kind_to_string mode ^ mangle_resolved_ty element
    |> sanitize_name
  in
  match Llvm.lookup_function name t.llmodule with
  | Some fn -> fn
  | None ->
      let saved = Llvm.insertion_block t.builder in
      let fn =
        Llvm.define_function name
          (Llvm.function_type (void_type t) [| ptr_type t; i32_type t |])
          t.llmodule
      in
      Llvm.set_linkage Llvm.Linkage.Internal fn;
      Llvm.position_at_end (Llvm.entry_block fn) t.builder;
      walk_memory_fields t element (Llvm.param fn 0) (fun kind slot ->
          let value =
            Llvm.build_load (ptr_type t) slot "copy.element" t.builder
          in
          managed_ownership t Analysis.Retain kind value;
          if kind = Gc then
            ignore
              (memory_call t "__haven_gc_finish_store" (void_type t)
                 [| slot; value |]));
      ignore (Llvm.build_ret_void t.builder);
      Llvm.position_at_end saved t.builder;
      fn

let collection_kind = function
  | Manual -> 0
  | Rc -> 1
  | Gc -> 2
  | WeakRc -> fail "weak collection allocation"

let borrow_collection t resolved value =
  match resolved with
  | Analysis.ResolvedManaged (((Gc | Rc) as kind), _) ->
      managed_ownership t Analysis.Retain kind value;
      (match (current_function t).guard_frames with
      | (_, guards) :: _ -> guards := (kind, value) :: !guards
      | [] -> fail "collection access outside expression guard");
      if kind = Gc then memory_call t "__haven_gc_pin" (ptr_type t) [| value |]
      else value
  | _ -> value

let borrow_collection_buffer t resolved payload =
  match resolved with
  | Analysis.ResolvedManaged (Gc, _) ->
      let slot =
        Llvm.build_struct_gep (sequence_type t) payload 0 "collection.buffer"
          t.builder
      in
      let buffer =
        Llvm.build_load (ptr_type t) slot "collection.buffer.owner" t.builder
      in
      dereference_pointer t
        (Analysis.ResolvedManaged (Gc, Analysis.ResolvedInt (Unsigned, 8)))
        buffer
  | _ ->
      let slot =
        Llvm.build_struct_gep (sequence_type t) payload 0 "collection.buffer"
          t.builder
      in
      Llvm.build_load (ptr_type t) slot "collection.buffer.data" t.builder

let emit_after_expr_actions t (expr : Core.expression) value =
  List.iter
    (fun (action : Analysis.ownership_action) ->
      match (action.kind, action.subject, action.resolved_type) with
      | kind, Analysis.OwnershipExpr (id, _), Some resolved
        when String.equal id (expr_id expr) ->
          emit_ownership_on_value t kind resolved value
      | _ -> ())
    (Analysis.Ownership.actions_after_expr t.pipeline.ownership expr)

let emit_before_expr_actions t (expr : Core.expression) =
  List.iter
    (fun (action : Analysis.ownership_action) ->
      match (action.kind, action.subject, action.resolved_type) with
      | kind, Analysis.OwnershipTarget (id, _), Some resolved -> (
          match Hashtbl.find_opt t.ownership_target_storage id with
          | Some storage -> emit_ownership_on_storage t kind resolved storage
          | None ->
              fail ~loc:expr.loc
                "missing ownership target storage for expression during LLVM \
                 lowering")
      | _ -> ())
    (Analysis.Ownership.actions_before_expr t.pipeline.ownership expr)

let owned_key name loc =
  Printf.sprintf "%s:%d:%d" name loc.Loc.start_pos.pos_cnum loc.end_pos.pos_cnum

let emit_scope_action t (action : Analysis.ownership_action) =
  match (action.kind, action.subject, action.resolved_type) with
  | kind, Analysis.OwnershipBinding name, Some resolved
  | kind, Analysis.OwnershipParam name, Some resolved -> (
      match Hashtbl.find_opt t.owned_storage (owned_key name action.loc) with
      | Some storage ->
          emit_ownership_on_storage ~root:true t kind resolved storage
      | _ -> fail "missing storage for ownership subject %s" name)
  | _ -> ()

let emit_before_stmt_actions t stmt =
  List.iter (emit_scope_action t)
    (Analysis.Ownership.actions_before_stmt t.pipeline.ownership stmt)

let emit_block_exit_actions t block =
  List.iter (emit_scope_action t)
    (Analysis.Ownership.actions_on_block_exit t.pipeline.ownership block)

let emit_loop_exit_actions t stmt =
  List.iter (emit_scope_action t)
    (Analysis.Ownership.actions_on_loop_exit t.pipeline.ownership stmt)

let emit_function_exit_actions t fn_decl =
  List.iter (emit_scope_action t)
    (Analysis.Ownership.actions_on_function_exit t.pipeline.ownership fn_decl)

let load_variable t storage resolved =
  Llvm.build_load (llvm_type_of_resolved t resolved) storage "load" t.builder

let emit_to_bool t (expr : Core.expression) value =
  match expr_resolved_type t expr with
  | Analysis.ResolvedInt (_, 1) -> value
  | Analysis.ResolvedInt _ ->
      Llvm.build_icmp Llvm.Icmp.Ne value
        (Llvm.const_int (Llvm.type_of value) 0)
        "tobool" t.builder
  | Analysis.ResolvedFloat | Analysis.ResolvedF64 ->
      Llvm.build_fcmp Llvm.Fcmp.Une value
        (Llvm.const_float (Llvm.type_of value) 0.0)
        "tobool" t.builder
  | ty when Analysis.resolved_is_pointerish ty ->
      Llvm.build_is_not_null value "tobool" t.builder
  | ty ->
      fail ~loc:expr.loc "cannot convert %s to bool during LLVM lowering"
        (mangle_resolved_ty ty)

let rec emit_lvalue t (expr : Core.expression) =
  match expr.value with
  | Core.Identifier id -> (
      match lookup_symbol t id.value with
      | Variable_symbol { storage; _ } -> storage
      | Function_symbol _ ->
          fail ~loc:expr.loc "function %s is not addressable as an lvalue"
            id.value)
  | Core.Field field -> emit_field_lvalue t expr field
  | Core.Index index -> emit_index_lvalue t expr index
  | Core.Load inner ->
      dereference_pointer t (expr_resolved_type t inner) (emit_expr t inner)
  | _ -> fail ~loc:expr.loc "expression is not an lvalue in LLVM lowering"

and emit_addressable_struct t (expr : Core.expression) =
  match expr.value with
  | Core.Identifier _ | Core.Field _ | Core.Index _ | Core.Load _ ->
      emit_lvalue t expr
  | _ -> ensure_storage t (expr_resolved_type t expr) (emit_expr t expr)

and emit_field_lvalue t (expr : Core.expression) (field : Core.field) =
  let target_resolved = expr_resolved_type t field.value.target in
  let target_storage, target_value_resolved =
    if field.value.arrow then
      let pointer_value = emit_expr t field.value.target in
      let pointee =
        match target_resolved with
        | Analysis.ResolvedManaged ((Gc | Rc), inner)
        | Analysis.ResolvedPointer inner
        | Analysis.ResolvedCell inner ->
            (dereference_pointer t target_resolved pointer_value, inner)
        | _ ->
            fail ~loc:expr.loc "arrow field access requires pointer-like target"
      in
      pointee
    else
      let storage = emit_addressable_struct t field.value.target in
      (storage, target_resolved)
  in
  match target_value_resolved with
  | Analysis.ResolvedVec vec -> (
      match Analysis.vector_field_index field.value.field.value with
      | Some idx when idx < vec.Haven_token.Token.dimension ->
          Llvm.build_in_bounds_gep
            (llvm_type_of_resolved t target_value_resolved)
            target_storage
            [| const_i32 t 0; const_i32 t idx |]
            "vec.field" t.builder
      | _ ->
          fail ~loc:expr.loc "unknown vector field %s during LLVM lowering"
            field.value.field.value)
  | Analysis.ResolvedMatrix mat -> (
      match Analysis.vector_field_index field.value.field.value with
      | Some idx when idx < mat.rows ->
          matrix_row_base_ptr t target_storage mat (const_i32 t idx)
      | _ ->
          fail ~loc:expr.loc "unknown matrix row %s during LLVM lowering"
            field.value.field.value)
  | _ -> (
      match
        Analysis.lookup_struct_fields t.type_env expr.loc target_value_resolved
      with
      | Some fields ->
          let rec find_index index = function
            | [] ->
                fail ~loc:expr.loc "unknown field %s during LLVM lowering"
                  field.value.field.value
            | (name, _) :: rest ->
                if String.equal name field.value.field.value then index
                else find_index (index + 1) rest
          in
          let struct_ty = llvm_type_of_resolved t target_value_resolved in
          Llvm.build_struct_gep struct_ty target_storage (find_index 0 fields)
            "field.ptr" t.builder
      | None ->
          fail ~loc:expr.loc
            "field access requires a struct target during LLVM lowering")

and emit_index_lvalue t (expr : Core.expression) (index : Core.index) =
  let target_ty = expr_resolved_type t index.value.target in
  match target_ty with
  | target_ty
    when Collection_types.list_element target_ty <> None
         || Collection_types.text_value target_ty <> None ->
      let owner = emit_expr t index.value.target in
      let payload = borrow_collection t target_ty owner in
      let idx = emit_expr t index.value.index in
      let idx =
        emit_cast t idx
          (expr_resolved_type t index.value.index)
          (Analysis.ResolvedInt (Unsigned, 64))
      in
      if target_ty = Collection_types.cstr then
        memory_call t "__haven_cstr_at" (ptr_type t) [| payload; idx |]
      else
        let slot =
          memory_call t "__haven_sequence_at" (ptr_type t) [| payload; idx |]
        in
        (match Collection_types.owner target_ty with
        | Some (Gc, _) -> ignore (borrow_collection_buffer t target_ty payload)
        | _ -> ());
        slot
  | Analysis.ResolvedManaged ((Gc | Rc), inner) | Analysis.ResolvedPointer inner
    ->
      let target =
        dereference_pointer t target_ty (emit_expr t index.value.target)
      in
      let idx = emit_expr t index.value.index in
      Llvm.build_in_bounds_gep
        (llvm_type_of_resolved t inner)
        target [| idx |] "ptr.index" t.builder
  | Analysis.ResolvedArray (_inner, _) ->
      let target = emit_addressable_struct t index.value.target in
      let idx = emit_expr t index.value.index in
      Llvm.build_in_bounds_gep
        (llvm_type_of_resolved t target_ty)
        target
        [| const_i32 t 0; idx |]
        "array.index" t.builder
  | Analysis.ResolvedVec _ ->
      let target = emit_addressable_struct t index.value.target in
      let idx = emit_expr t index.value.index in
      Llvm.build_in_bounds_gep
        (llvm_type_of_resolved t target_ty)
        target
        [| const_i32 t 0; idx |]
        "vec.index" t.builder
  | Analysis.ResolvedMatrix mat ->
      let target = emit_addressable_struct t index.value.target in
      let idx = emit_expr t index.value.index in
      matrix_row_base_ptr t target mat idx
  | _ ->
      fail ~loc:expr.loc "indexing unsupported for %s during LLVM lowering"
        (mangle_resolved_ty target_ty)

and matrix_row_type t (expr : Core.expression) =
  let base =
    match expr.value with
    | Core.Index i -> Some (expr_resolved_type t i.value.target)
    | Core.Field f ->
        let ty = expr_resolved_type t f.value.target in
        Some
          (if f.value.arrow then
             match ty with
             | Analysis.ResolvedManaged ((Gc | Rc), inner)
             | Analysis.ResolvedPointer inner
             | Analysis.ResolvedCell inner ->
                 inner
             | _ -> ty
           else ty)
    | _ -> None
  in
  match base with Some (Analysis.ResolvedMatrix mat) -> Some mat | _ -> None

and matrix_row_access t (expr : Core.expression) =
  match expr.value with
  | Core.Index index -> (
      match expr_resolved_type t index.value.target with
      | Analysis.ResolvedMatrix mat -> Some (mat, emit_index_lvalue t expr index)
      | _ -> None)
  | Core.Field field -> (
      let target_ty =
        if field.value.arrow then
          match expr_resolved_type t field.value.target with
          | Analysis.ResolvedManaged ((Gc | Rc), inner)
          | Analysis.ResolvedPointer inner
          | Analysis.ResolvedCell inner ->
              Some inner
          | _ -> None
        else Some (expr_resolved_type t field.value.target)
      in
      match target_ty with
      | Some (Analysis.ResolvedMatrix mat) ->
          Some (mat, emit_field_lvalue t expr field)
      | _ -> None)
  | _ -> None

and emit_identifier t (_expr : Core.expression) (id : Core.identifier) =
  match lookup_symbol t id.value with
  | Variable_symbol { storage; resolved_type; _ } ->
      load_variable t storage resolved_type
  | Function_symbol { fn; _ } -> fn

and emit_float_vector_op t op lhs rhs =
  match op with
  | Core.Add -> Llvm.build_fadd lhs rhs "fadd" t.builder
  | Core.Subtract -> Llvm.build_fsub lhs rhs "fsub" t.builder
  | Core.Multiply -> Llvm.build_fmul lhs rhs "fmul" t.builder
  | Core.Divide -> Llvm.build_fdiv lhs rhs "fdiv" t.builder
  | Core.Modulo -> Llvm.build_frem lhs rhs "frem" t.builder
  | _ -> fail "unexpected vector or matrix operator during LLVM lowering"

and emit_splat_float_vector t width scalar =
  let vector_ty = llvm_vector_type t width in
  build_vector_value t vector_ty (List.init width (fun _ -> scalar))

and emit_splat_matrix t (mat : Haven_token.Token.mat_type) scalar =
  let count = mat.rows * mat.columns in
  build_vector_value t
    (llvm_matrix_flat_type t mat)
    (List.init count (fun _ -> scalar))

and emit_matrix_multiply t ?loc result_ty lhs rhs lhs_ty rhs_ty ~rows ~columns
    ~inner =
  let intrinsic, fn_ty =
    declare_matrix_multiply_intrinsic t ?loc result_ty rhs_ty lhs_ty
  in
  (* Haven flattens rows, while LLVM interprets flat vectors as columns.
     Compute B^T * A^T = (A * B)^T so the returned column-major lanes
     are already the row-major lanes expected by Haven row access. *)
  Llvm.build_call fn_ty intrinsic
    [| rhs; lhs; const_i32 t columns; const_i32 t inner; const_i32 t rows |]
    "matrix.multiply" t.builder

and emit_vector_or_matrix_binary t (expr : Core.expression)
    (binary : Core.binary) lhs rhs lhs_ty rhs_ty result_ty =
  match (binary.value.op, lhs_ty, rhs_ty, result_ty) with
  | ( (Core.Add | Core.Subtract | Core.Multiply | Core.Divide | Core.Modulo),
      Analysis.ResolvedVec _,
      Analysis.ResolvedVec _,
      Analysis.ResolvedVec _ ) ->
      emit_float_vector_op t binary.value.op lhs rhs
  | ( (Core.Multiply | Core.Divide | Core.Modulo),
      Analysis.ResolvedVec vec,
      Analysis.ResolvedFloat,
      Analysis.ResolvedVec _ ) ->
      let rhs = emit_splat_float_vector t vec.Haven_token.Token.dimension rhs in
      emit_float_vector_op t binary.value.op lhs rhs
  | ( (Core.Multiply | Core.Divide | Core.Modulo),
      Analysis.ResolvedFloat,
      Analysis.ResolvedVec vec,
      Analysis.ResolvedVec _ ) ->
      let lhs = emit_splat_float_vector t vec.Haven_token.Token.dimension lhs in
      emit_float_vector_op t binary.value.op lhs rhs
  | ( Core.Multiply,
      Analysis.ResolvedVec _,
      Analysis.ResolvedMatrix mat,
      Analysis.ResolvedVec _ ) ->
      emit_matrix_multiply t ~loc:expr.loc result_ty lhs rhs lhs_ty rhs_ty
        ~rows:1 ~columns:mat.columns ~inner:mat.rows
  | ( (Core.Add | Core.Subtract),
      Analysis.ResolvedMatrix _,
      Analysis.ResolvedMatrix _,
      Analysis.ResolvedMatrix _ ) ->
      emit_float_vector_op t binary.value.op lhs rhs
  | ( Core.Multiply,
      Analysis.ResolvedMatrix left,
      Analysis.ResolvedMatrix right,
      Analysis.ResolvedMatrix _ ) ->
      emit_matrix_multiply t ~loc:expr.loc result_ty lhs rhs lhs_ty rhs_ty
        ~rows:left.rows ~columns:right.columns ~inner:left.columns
  | ( Core.Multiply,
      Analysis.ResolvedMatrix mat,
      Analysis.ResolvedFloat,
      Analysis.ResolvedMatrix _ ) ->
      let rhs = emit_splat_matrix t mat rhs in
      Llvm.build_fmul lhs rhs "fmul" t.builder
  | ( Core.Multiply,
      Analysis.ResolvedFloat,
      Analysis.ResolvedMatrix mat,
      Analysis.ResolvedMatrix _ ) ->
      let lhs = emit_splat_matrix t mat lhs in
      Llvm.build_fmul lhs rhs "fmul" t.builder
  | _ -> emit_nonfloat_binary t expr binary lhs rhs lhs_ty rhs_ty result_ty

and emit_literal t (expr : Core.expression) lit =
  let resolved = expr_resolved_type t expr in
  match constant_of_literal t expr.loc resolved lit with
  | Some value -> value
  | None -> (
      match (lit.value, resolved) with
      | Core.Vector vec, Analysis.ResolvedVec resolved_vec ->
          let elements =
            List.map
              (fun element ->
                let value = emit_expr t element in
                emit_cast t value
                  (expr_resolved_type t element)
                  Analysis.ResolvedFloat)
              vec.value.elements
          in
          build_vector_value t
            (llvm_vector_type t resolved_vec.Haven_token.Token.dimension)
            elements
      | Core.Matrix mat, Analysis.ResolvedMatrix resolved_mat ->
          let elements =
            List.concat_map
              (fun (row : Core.expression) ->
                match expr_resolved_type t row with
                | Analysis.ResolvedVec vec
                  when vec.dimension = resolved_mat.columns ->
                    let row_value = emit_expr t row in
                    List.init resolved_mat.columns (fun index ->
                        Llvm.build_extractelement row_value (const_i32 t index)
                          "matrix.row.element" t.builder)
                | Analysis.ResolvedVec vec ->
                    fail ~loc:row.loc
                      "matrix row has width %d but the matrix expects width %d \
                       during LLVM lowering"
                      vec.dimension resolved_mat.columns
                | _ ->
                    fail ~loc:row.loc
                      "matrix rows must be vector expressions during LLVM \
                       lowering")
              mat.value.rows
          in
          build_vector_value t (llvm_matrix_flat_type t resolved_mat) elements
      | _ ->
          fail ~loc:expr.loc
            "non-constant literal form unsupported during LLVM lowering")

and emit_initializer t (expr : Core.expression) (init : Core.init_list) =
  let resolved = expr_resolved_type t expr in
  match resolved with
  | Analysis.ResolvedArray (inner, _) ->
      let elements =
        List.map
          (fun element ->
            let value = emit_expr t element in
            emit_cast t value (expr_resolved_type t element) inner)
          init.value.exprs
      in
      List.fold_left
        (fun aggregate (value, index) ->
          Llvm.build_insertvalue aggregate value index "insert" t.builder)
        (Llvm.undef (llvm_type_of_resolved t resolved))
        (List.mapi (fun index value -> (value, index)) elements)
  | Analysis.ResolvedNamed _ -> (
      match Analysis.lookup_struct_fields t.type_env expr.loc resolved with
      | Some fields ->
          let elements =
            List.map2
              (fun element (_, field_ty) ->
                let value = emit_expr t element in
                emit_cast t value (expr_resolved_type t element) field_ty)
              init.value.exprs fields
          in
          List.fold_left
            (fun aggregate (value, index) ->
              Llvm.build_insertvalue aggregate value index "insert" t.builder)
            (Llvm.undef (llvm_type_of_resolved t resolved))
            (List.mapi (fun index value -> (value, index)) elements)
      | None ->
          fail ~loc:expr.loc
            "initializer expects struct target during LLVM lowering")
  | Analysis.ResolvedVec vec ->
      let elements =
        List.map
          (fun element ->
            let value = emit_expr t element in
            emit_cast t value
              (expr_resolved_type t element)
              Analysis.ResolvedFloat)
          init.value.exprs
      in
      build_vector_value t
        (llvm_vector_type t vec.Haven_token.Token.dimension)
        elements
  | Analysis.ResolvedMatrix mat ->
      let elements =
        List.map
          (fun element ->
            let value = emit_expr t element in
            emit_cast t value
              (expr_resolved_type t element)
              Analysis.ResolvedFloat)
          init.value.exprs
      in
      build_vector_value t (llvm_matrix_flat_type t mat) elements
  | _ ->
      fail ~loc:expr.loc
        "initializer unsupported for this type during LLVM lowering"

and emit_enum_literal t (expr : Core.expression) (enum_lit : Core.enum_literal)
    =
  let resolved = expr_resolved_type t expr in
  match resolved with
  | Analysis.ResolvedNamed _ -> (
      match
        Analysis.lookup_enum_variant t.type_env expr.loc resolved
          enum_lit.value.enum_variant.value
      with
      | Some (_, []) ->
          Llvm.const_int (i32_type t)
            (enum_tag_value enum_lit.value.enum_variant.value resolved
               t.type_env expr.loc)
      | Some (_, payload_tys) ->
          let enum_ty = llvm_type_of_resolved t resolved in
          let slot = build_alloca t enum_ty "enum.literal" in
          let tag_ptr =
            Llvm.build_struct_gep enum_ty slot 0 "enum.tag" t.builder
          in
          let buf_ptr =
            Llvm.build_struct_gep enum_ty slot 1 "enum.buf" t.builder
          in
          ignore
            (Llvm.build_store
               (Llvm.const_int (i32_type t)
                  (enum_tag_value enum_lit.value.enum_variant.value resolved
                     t.type_env expr.loc))
               tag_ptr t.builder);
          if List.length enum_lit.value.wrapped <> List.length payload_tys then
            fail ~loc:expr.loc
              "enum constructor payload count does not match the variant";
          List.iter2
            (fun wrapped (payload_ty, payload_ptr) ->
              let payload = emit_expr t wrapped in
              let payload_slot =
                ensure_storage t payload_ty
                  (emit_cast t payload
                     (expr_resolved_type t wrapped)
                     payload_ty)
              in
              let payload_value =
                Llvm.build_load
                  (llvm_type_of_resolved t payload_ty)
                  payload_slot "enum.payload" t.builder
              in
              ignore (Llvm.build_store payload_value payload_ptr t.builder))
            enum_lit.value.wrapped
            (enum_payload_fields t ~loc:expr.loc payload_tys buf_ptr);
          Llvm.build_load enum_ty slot "enum.literal.value" t.builder
      | None ->
          fail ~loc:expr.loc
            "failed to resolve enum literal during LLVM lowering")
  | _ ->
      fail ~loc:expr.loc "enum literal requires enum type during LLVM lowering"

and emit_binary t (expr : Core.expression) (binary : Core.binary) =
  match binary.value.op with
  | Core.LogicAnd | Core.LogicOr -> emit_logical_binary t expr binary
  | _ -> emit_eager_binary t expr binary

and emit_eager_binary t (expr : Core.expression) (binary : Core.binary) =
  let lhs = emit_expr t binary.value.left in
  let rhs = emit_expr t binary.value.right in
  let lhs_ty = expr_resolved_type t binary.value.left in
  let rhs_ty = expr_resolved_type t binary.value.right in
  let result_ty = expr_resolved_type t expr in
  match (binary.value.op, lhs_ty, rhs_ty, result_ty) with
  | ( (Core.Add | Core.Subtract | Core.Multiply | Core.Divide | Core.Modulo),
      _,
      _,
      (Analysis.ResolvedFloat | Analysis.ResolvedF64) ) -> (
      let lhs = emit_cast t lhs lhs_ty result_ty in
      let rhs = emit_cast t rhs rhs_ty result_ty in
      match binary.value.op with
      | Core.Add -> Llvm.build_fadd lhs rhs "fadd" t.builder
      | Core.Subtract -> Llvm.build_fsub lhs rhs "fsub" t.builder
      | Core.Multiply -> Llvm.build_fmul lhs rhs "fmul" t.builder
      | Core.Divide -> Llvm.build_fdiv lhs rhs "fdiv" t.builder
      | Core.Modulo -> Llvm.build_frem lhs rhs "frem" t.builder
      | _ -> assert false)
  | ( ( Core.IsEqual | Core.NotEqual | Core.LessThan | Core.LessThanOrEqual
      | Core.GreaterThan | Core.GreaterThanOrEqual ),
      _,
      _,
      Analysis.ResolvedInt (_, 1) )
    when resolved_is_float lhs_ty || resolved_is_float rhs_ty ->
      let cmp_ty =
        if lhs_ty = Analysis.ResolvedF64 || rhs_ty = Analysis.ResolvedF64 then
          Analysis.ResolvedF64
        else Analysis.ResolvedFloat
      in
      let lhs = emit_cast t lhs lhs_ty cmp_ty in
      let rhs = emit_cast t rhs rhs_ty cmp_ty in
      let pred =
        match binary.value.op with
        | Core.IsEqual -> Llvm.Fcmp.Oeq
        | Core.NotEqual -> Llvm.Fcmp.Une
        | Core.LessThan -> Llvm.Fcmp.Olt
        | Core.LessThanOrEqual -> Llvm.Fcmp.Ole
        | Core.GreaterThan -> Llvm.Fcmp.Ogt
        | Core.GreaterThanOrEqual -> Llvm.Fcmp.Oge
        | _ -> assert false
      in
      Llvm.build_fcmp pred lhs rhs "fcmp" t.builder
  | _, _, _, (Analysis.ResolvedVec _ | Analysis.ResolvedMatrix _) ->
      emit_vector_or_matrix_binary t expr binary lhs rhs lhs_ty rhs_ty result_ty
  | _ -> emit_nonfloat_binary t expr binary lhs rhs lhs_ty rhs_ty result_ty

and emit_logical_binary t (expr : Core.expression) (binary : Core.binary) =
  let result_ty = expr_resolved_type t expr in
  if
    not
      (Analysis.equal_resolved_type result_ty
         (Analysis.ResolvedInt (Unsigned, 1)))
  then fail ~loc:expr.loc "logical operator lowering bug";
  let lhs = emit_expr t binary.value.left in
  let lhs_bool = emit_to_bool t binary.value.left lhs in
  let current_block = Llvm.insertion_block t.builder in
  let fn_value = Llvm.block_parent current_block in
  let rhs_block = Llvm.append_block t.context "logic.rhs" fn_value in
  let end_block = Llvm.append_block t.context "logic.end" fn_value in
  ignore
    (Llvm.build_cond_br lhs_bool
       (if binary.value.op = Core.LogicAnd then rhs_block else end_block)
       (if binary.value.op = Core.LogicAnd then end_block else rhs_block)
       t.builder);
  Llvm.position_at_end rhs_block t.builder;
  let rhs_value = emit_expr t binary.value.right in
  let rhs_bool = emit_to_bool t binary.value.right rhs_value in
  let rhs_block_final = Llvm.insertion_block t.builder in
  ignore (Llvm.build_br end_block t.builder);
  Llvm.position_at_end end_block t.builder;
  let incoming =
    if binary.value.op = Core.LogicAnd then
      [
        (Llvm.const_int (i1_type t) 0, current_block);
        (rhs_bool, rhs_block_final);
      ]
    else
      [
        (Llvm.const_int (i1_type t) 1, current_block);
        (rhs_bool, rhs_block_final);
      ]
  in
  Llvm.build_phi incoming "logic.phi" t.builder

and emit_nonfloat_binary t (expr : Core.expression) binary lhs rhs lhs_ty rhs_ty
    result_ty =
  let cast_to_result lhs rhs =
    if Analysis.resolved_is_numeric result_ty then
      ( emit_cast t lhs lhs_ty result_ty,
        emit_cast t rhs rhs_ty result_ty,
        result_ty )
    else (lhs, rhs, lhs_ty)
  in
  match binary.value.op with
  | Core.IsEqual ->
      emit_integer_or_pointer_cmp t expr Llvm.Icmp.Eq lhs rhs lhs_ty rhs_ty
  | Core.NotEqual ->
      emit_integer_or_pointer_cmp t expr Llvm.Icmp.Ne lhs rhs lhs_ty rhs_ty
  | Core.LessThan ->
      emit_integer_or_pointer_cmp t expr
        (if resolved_is_signed lhs_ty then Llvm.Icmp.Slt else Llvm.Icmp.Ult)
        lhs rhs lhs_ty rhs_ty
  | Core.LessThanOrEqual ->
      emit_integer_or_pointer_cmp t expr
        (if resolved_is_signed lhs_ty then Llvm.Icmp.Sle else Llvm.Icmp.Ule)
        lhs rhs lhs_ty rhs_ty
  | Core.GreaterThan ->
      emit_integer_or_pointer_cmp t expr
        (if resolved_is_signed lhs_ty then Llvm.Icmp.Sgt else Llvm.Icmp.Ugt)
        lhs rhs lhs_ty rhs_ty
  | Core.GreaterThanOrEqual ->
      emit_integer_or_pointer_cmp t expr
        (if resolved_is_signed lhs_ty then Llvm.Icmp.Sge else Llvm.Icmp.Uge)
        lhs rhs lhs_ty rhs_ty
  | Core.Add when Analysis.resolved_is_pointerish result_ty ->
      Llvm.build_in_bounds_gep
        (llvm_type_of_resolved t
           (match result_ty with
           | Analysis.ResolvedManaged ((Gc | Rc), inner)
           | Analysis.ResolvedPointer inner ->
               inner
           | _ -> result_ty))
        (if Analysis.resolved_is_pointerish lhs_ty then lhs else rhs)
        [| (if Analysis.resolved_is_pointerish lhs_ty then rhs else lhs) |]
        "ptr.add" t.builder
  | Core.Add ->
      let lhs, rhs, _ = cast_to_result lhs rhs in
      Llvm.build_add lhs rhs "add" t.builder
  | Core.Subtract ->
      let lhs, rhs, _ = cast_to_result lhs rhs in
      Llvm.build_sub lhs rhs "sub" t.builder
  | Core.Multiply ->
      let lhs, rhs, _ = cast_to_result lhs rhs in
      Llvm.build_mul lhs rhs "mul" t.builder
  | Core.Divide ->
      let lhs, rhs, op_ty = cast_to_result lhs rhs in
      if resolved_is_signed op_ty then Llvm.build_sdiv lhs rhs "sdiv" t.builder
      else Llvm.build_udiv lhs rhs "udiv" t.builder
  | Core.Modulo ->
      let lhs, rhs, op_ty = cast_to_result lhs rhs in
      if resolved_is_signed op_ty then Llvm.build_srem lhs rhs "srem" t.builder
      else Llvm.build_urem lhs rhs "urem" t.builder
  | Core.LeftShift ->
      let lhs, rhs, _ = cast_to_result lhs rhs in
      Llvm.build_shl lhs rhs "shl" t.builder
  | Core.RightShift ->
      let lhs, rhs, op_ty = cast_to_result lhs rhs in
      if resolved_is_signed op_ty then Llvm.build_ashr lhs rhs "ashr" t.builder
      else Llvm.build_lshr lhs rhs "lshr" t.builder
  | Core.BitwiseAnd ->
      let lhs, rhs, _ = cast_to_result lhs rhs in
      Llvm.build_and lhs rhs "and" t.builder
  | Core.BitwiseXor ->
      let lhs, rhs, _ = cast_to_result lhs rhs in
      Llvm.build_xor lhs rhs "xor" t.builder
  | Core.BitwiseOr ->
      let lhs, rhs, _ = cast_to_result lhs rhs in
      Llvm.build_or lhs rhs "or" t.builder
  | Core.LogicAnd | Core.LogicOr ->
      fail ~loc:expr.loc "logical operator lowering bug"

and emit_integer_or_pointer_cmp t (_expr : Core.expression) pred lhs rhs lhs_ty
    _rhs_ty =
  let lhs, rhs =
    if Analysis.resolved_is_pointerish lhs_ty then
      ( emit_cast t lhs lhs_ty (Analysis.ResolvedInt (Unsigned, 64)),
        emit_cast t rhs lhs_ty (Analysis.ResolvedInt (Unsigned, 64)) )
    else
      let cmp_ty =
        match
          Analysis.resolved_arithmetic_binary_result Core.Add lhs_ty _rhs_ty
        with
        | Some cmp_ty when Analysis.resolved_is_numeric cmp_ty -> cmp_ty
        | _ -> lhs_ty
      in
      (emit_cast t lhs lhs_ty cmp_ty, emit_cast t rhs _rhs_ty cmp_ty)
  in
  Llvm.build_icmp pred lhs rhs "icmp" t.builder

and emit_enum_constructor_call t (expr : Core.expression) (call : Core.call)
    (enum_lit : Core.enum_literal) =
  emit_enum_literal t expr
    {
      enum_lit with
      value = { enum_lit.value with wrapped = call.value.params };
    }

and emit_text_source t resolved value =
  match Collection_types.owner resolved with
  | Some (kind, inner) when Collection_types.is_text inner ->
      memory_call t "__haven_text_lease" (ptr_type t)
        [|
          value;
          const_i32 t (collection_kind kind);
          const_i32 t (if inner = Collection_types.cstr then 1 else 0);
        |]
  | _ -> value

and end_text_source t resolved value =
  match Collection_types.owner resolved with
  | Some (kind, inner) when Collection_types.is_text inner ->
      ignore
        (memory_call t "__haven_text_end_lease" (void_type t)
           [| value; const_i32 t (collection_kind kind) |])
  | _ -> ()

and collection_failure t failure pointer =
  if failure = Abort then (
    let fn = Llvm.block_parent (Llvm.insertion_block t.builder) in
    let bad = Llvm.append_block t.context "collection.abort" fn in
    let done_block = Llvm.append_block t.context "collection.ready" fn in
    ignore
      (Llvm.build_cond_br
         (Llvm.build_is_not_null pointer "collection.ok" t.builder)
         done_block bad t.builder);
    Llvm.position_at_end bad t.builder;
    ignore (memory_call t "__haven_allocation_abort" (void_type t) [||]);
    ignore (Llvm.build_unreachable t.builder);
    Llvm.position_at_end done_block t.builder)

and emit_collection_allocate t mode failure inner initial arguments =
  let args =
    match (initial, arguments) with
    | Some arg, _ -> [ arg ]
    | _, Some args -> args
    | _ -> []
  in
  let values =
    List.map (fun arg -> (expr_resolved_type t arg, emit_expr t arg)) args
  in
  let kind = const_i32 t (collection_kind mode) in
  let result =
    match inner with
    | Analysis.ResolvedNamed ("list", [ element ]) -> (
        let layout = llvm_type_of_resolved t element in
        if
          mode = Manual
          && Llvm_target.DataLayout.abi_align layout t.data_layout > 16
        then fail "over-aligned manual list elements are not supported";
        let size =
          Llvm.const_of_int64 (i64_type t)
            (Llvm_target.DataLayout.abi_size layout t.data_layout)
            false
        in
        let alignment =
          Llvm.const_int (i64_type t)
            (Llvm_target.DataLayout.abi_align layout t.data_layout)
        in
        let visit = memory_visitor t mode element in
        let copy = collection_copy_visitor t mode element in
        match values with
        | [] ->
            memory_call t "__haven_sequence_new" (ptr_type t)
              [| size; alignment; visit; copy; kind |]
        | [ (source, value) ] ->
            let payload = borrow_collection t source value in
            memory_call t "__haven_sequence_clone" (ptr_type t)
              [| payload; size; alignment; visit; copy; kind |]
        | _ -> fail "invalid list construction")
    | text when Collection_types.is_text text ->
        let source, value =
          match values with
          | [] ->
              ( text,
                if text = Analysis.ResolvedString then
                  create_unicode_string_literal t ""
                else create_string_literal t "" )
          | [ value ] -> value
          | _ -> fail "invalid text construction"
        in
        let input = emit_text_source t source value in
        let bytes =
          const_i32 t (if text = Collection_types.cstr then 1 else 0)
        in
        let result =
          memory_call t "__haven_text_new" (ptr_type t)
            [| input; bytes; bytes; const_i32 t 0; kind |]
        in
        end_text_source t source value;
        result
    | _ -> fail "invalid opaque allocation"
  in
  List.iter
    (fun (ty, value) -> emit_ownership_on_value t Analysis.Release ty value)
    values;
  collection_failure t failure result;
  result

and emit_collection_call t (_expr : Core.expression) name (call : Core.call) =
  let values =
    List.map
      (fun arg -> (expr_resolved_type t arg, emit_expr t arg))
      call.value.params
  in
  let first, value = List.hd values in
  match Collection_types.conversion name with
  | Some (kind, abort, encoding) ->
      let input = emit_text_source t first value in
      let result =
        match values with
        | [ _; (count_ty, count) ] when encoding = 1 ->
            memory_call t "__haven_str_from_utf8_bytes" (ptr_type t)
              [|
                input;
                emit_cast t count count_ty (Analysis.ResolvedInt (Unsigned, 64));
                const_i32 t (collection_kind kind);
              |]
        | _ ->
            memory_call t "__haven_text_new" (ptr_type t)
              [|
                input;
                const_i32 t (if encoding = 1 then 1 else 0);
                const_i32 t (if encoding = 2 then 1 else 0);
                const_i32 t encoding;
                const_i32 t (collection_kind kind);
              |]
      in
      end_text_source t first value;
      List.iter
        (fun (ty, v) -> emit_ownership_on_value t Analysis.Release ty v)
        values;
      collection_failure t (if abort then Abort else ReturnNil) result;
      result
  | None ->
      let payload = borrow_collection t first value in
      let intarg i =
        let ty, v = List.nth values i in
        emit_cast t v ty (Analysis.ResolvedInt (Unsigned, 64))
      in
      let result =
        match name with
        | "length" when first = Collection_types.cstr ->
            memory_call t "__haven_cstr_length" (i64_type t) [| value |]
        | "length" ->
            memory_call t "__haven_sequence_length" (i64_type t) [| payload |]
        | "reserve" ->
            memory_call t "__haven_sequence_reserve" (i32_type t)
              [| payload; intarg 1 |]
        | "append" ->
            let ty, v = List.nth values 1 in
            let slot = ensure_storage t ty v in
            memory_call t "__haven_sequence_append" (i32_type t)
              [| payload; slot |]
        | "set" ->
            let ty, v = List.nth values 2 in
            let slot = ensure_storage t ty v in
            let old = build_alloca t (llvm_type_of_resolved t ty) "set.old" in
            memory_call t "__haven_sequence_set" (i32_type t)
              [| payload; intarg 1; slot; old |]
        | "get_or" ->
            let ty, fallback = List.nth values 2 in
            let out =
              build_alloca t (llvm_type_of_resolved t ty) "get.result"
            in
            let ok =
              memory_call t "__haven_sequence_get" (i32_type t)
                [| payload; intarg 1; out |]
            in
            let fn = Llvm.block_parent (Llvm.insertion_block t.builder) in
            let no = Llvm.append_block t.context "get.fallback" fn in
            let done_block = Llvm.append_block t.context "get.done" fn in
            ignore
              (Llvm.build_cond_br
                 (Llvm.build_is_not_null ok "get.found" t.builder)
                 done_block no t.builder);
            Llvm.position_at_end no t.builder;
            emit_ownership_on_value t Analysis.Retain ty fallback;
            ignore (Llvm.build_store fallback out t.builder);
            ignore (Llvm.build_br done_block t.builder);
            Llvm.position_at_end done_block t.builder;
            Llvm.build_load
              (llvm_type_of_resolved t ty)
              out "get.value" t.builder
        | _ -> fail "unsupported collection operation"
      in
      let result =
        if List.mem name [ "append"; "reserve"; "set" ] then
          Llvm.build_icmp Llvm.Icmp.Ne result (const_i32 t 0)
            "collection.success" t.builder
        else result
      in
      List.iter
        (fun (ty, v) -> emit_ownership_on_value t Analysis.Release ty v)
        values;
      result

and emit_call t (expr : Core.expression) (call : Core.call) =
  let emit_function_call params ret vararg =
    let target_value = emit_expr t call.value.target in
    let intrinsic =
      String.starts_with ~prefix:"llvm." (Llvm.value_name target_value)
    in
    let pack ty value =
      if intrinsic then value else pack_abi_value t ty value
    in
    let args =
      Array.of_list
        (List.mapi
           (fun index arg ->
             let arg_value = emit_expr t arg in
             let arg_resolved = expr_resolved_type t arg in
             if vararg && index >= List.length params then
               (* C default argument promotions apply only to the variadic
                  tail, not to declared parameters. All supported targets use
                  a 32-bit C int, which can represent every i8/u8/i16/u16. *)
               match arg_resolved with
               | Analysis.ResolvedFloat ->
                   Llvm.build_fpext arg_value (double_type t) "vararg.float"
                     t.builder
               | Analysis.ResolvedInt (_, bits) when bits < 32 ->
                   emit_cast t arg_value arg_resolved
                     (Analysis.ResolvedInt (Haven_token.Token.Signed, 32))
               | _ -> pack arg_resolved arg_value
             else
               let expected =
                 match List.nth_opt params index with
                 | Some ty -> ty
                 | None -> arg_resolved
               in
               pack expected (emit_cast t arg_value arg_resolved expected))
           call.value.params)
    in
    let fn_ty = abi_function_type t ~intrinsic params ret vararg in
    let result_slot =
      if (not intrinsic) && abi_indirect_result t ret then
        Some (build_alloca t (llvm_type_of_resolved t ret) "abi.result")
      else None
    in
    let args =
      match result_slot with
      | Some slot -> Array.append [| slot |] args
      | None -> args
    in
    let result =
      Llvm.build_call fn_ty target_value args
        (if Llvm.return_type fn_ty = void_type t then "" else "call")
        t.builder
    in
    if not intrinsic then
      add_abi_attrs t Llvm.add_call_site_attr result params ret;
    if Analysis.equal_resolved_type ret Analysis.ResolvedVoid then unit_value t
    else if intrinsic then result
    else
      unpack_abi_value t ~result:true ret
        (Option.value ~default:result result_slot)
  in
  let emit_expected_enum_constructor (id : Core.identifier) enum_ty enum_name =
    match Analysis.lookup_enum_variant t.type_env call.loc enum_ty id.value with
    | Some _ ->
        Some
          (emit_enum_literal t expr
             {
               value =
                 {
                   enum_name = { id with value = enum_name };
                   enum_variant = id;
                   types = [];
                   wrapped = call.value.params;
                 };
               loc = call.loc;
               analysis_scope = call.analysis_scope;
             })
    | None -> None
  in
  match call.value.target.value with
  | Core.Identifier id
    when Collection_types.is_builtin id.value
         && not (Hashtbl.mem t.functions id.value) ->
      emit_collection_call t expr id.value call
  | Core.Identifier id -> (
      match expr_resolved_type t expr with
      | Analysis.ResolvedNamed (enum_name, _) as enum_ty -> (
          match emit_expected_enum_constructor id enum_ty enum_name with
          | Some value -> value
          | None -> (
              match expr_resolved_type t call.value.target with
              | Analysis.ResolvedFunction (params, ret, vararg) ->
                  emit_function_call params ret vararg
              | Analysis.ResolvedNamed _ ->
                  fail ~loc:expr.loc
                    "call target is not callable during LLVM lowering"
              | _ ->
                  fail ~loc:expr.loc
                    "call target is not callable during LLVM lowering"))
      | _ -> (
          match expr_resolved_type t call.value.target with
          | Analysis.ResolvedFunction (params, ret, vararg) ->
              emit_function_call params ret vararg
          | Analysis.ResolvedNamed _ ->
              fail ~loc:expr.loc
                "call target is not callable during LLVM lowering"
          | _ ->
              fail ~loc:expr.loc
                "call target is not callable during LLVM lowering"))
  | _ -> (
      match expr_resolved_type t call.value.target with
      | Analysis.ResolvedNamed _ -> (
          match call.value.target.value with
          | Core.Literal literal -> (
              match literal.value with
              | Core.Enum enum_lit ->
                  emit_enum_constructor_call t expr call enum_lit
              | _ ->
                  fail ~loc:expr.loc
                    "call target is not callable during LLVM lowering")
          | _ ->
              fail ~loc:expr.loc
                "call target is not callable during LLVM lowering")
      | Analysis.ResolvedFunction (params, ret, vararg) ->
          emit_function_call params ret vararg
      | _ ->
          fail ~loc:expr.loc "call target is not callable during LLVM lowering")

and emit_match t (expr : Core.expression) (match_expr : Core.match_expr) =
  let result_ty = expr_resolved_type t expr in
  let result_slot =
    match result_ty with
    | Analysis.ResolvedVoid -> None
    | ty -> Some (build_alloca t (llvm_type_of_resolved t ty) "match.result")
  in
  let scrutinee_ty = expr_resolved_type t match_expr.value.expr in
  let scrutinee_value = emit_expr t match_expr.value.expr in
  let scrutinee_storage =
    if Analysis.equal_resolved_type scrutinee_ty Analysis.ResolvedVoid then None
    else Some (ensure_storage t scrutinee_ty scrutinee_value)
  in
  let switch_value =
    match (scrutinee_ty, scrutinee_storage) with
    | Analysis.ResolvedNamed _, Some storage
      when Llvm.classify_type (llvm_type_of_resolved t scrutinee_ty)
           = Llvm.TypeKind.Struct ->
        let enum_ty = llvm_type_of_resolved t scrutinee_ty in
        let tag_ptr =
          Llvm.build_struct_gep enum_ty storage 0 "match.tag" t.builder
        in
        Llvm.build_load (i32_type t) tag_ptr "match.tag.value" t.builder
    | _, _ -> scrutinee_value
  in
  let current_block = Llvm.insertion_block t.builder in
  let fn_value = Llvm.block_parent current_block in
  let end_block = Llvm.append_block t.context "match.end" fn_value in
  let default_block = Llvm.append_block t.context "match.default" fn_value in
  let cases =
    List.filter_map
      (fun (arm : Core.match_arm) ->
        match arm.value.pattern.value with
        | Core.PatternDefault -> None
        | _ -> Some arm)
      match_expr.value.arms
  in
  let switch =
    Llvm.build_switch switch_value default_block (List.length cases) t.builder
  in
  List.iter
    (fun (arm : Core.match_arm) ->
      let arm_block = Llvm.append_block t.context "match.arm" fn_value in
      Llvm.add_case switch
        (match_pattern_value t scrutinee_ty arm.value.pattern)
        arm_block;
      emit_match_arm t result_ty scrutinee_ty scrutinee_storage result_slot
        end_block arm arm_block)
    cases;
  Llvm.position_at_end default_block t.builder;
  (match
     List.find_opt
       (fun (arm : Core.match_arm) ->
         arm.value.pattern.value = Core.PatternDefault)
       match_expr.value.arms
   with
  | Some default_arm ->
      emit_match_arm t result_ty scrutinee_ty scrutinee_storage result_slot
        end_block default_arm default_block
  | None -> ignore (Llvm.build_br end_block t.builder));
  Llvm.position_at_end end_block t.builder;
  match result_slot with
  | Some slot ->
      Llvm.build_load
        (llvm_type_of_resolved t result_ty)
        slot "match.result" t.builder
  | None -> unit_value t

and match_pattern_value t scrutinee_ty (pattern : Core.match_pattern) =
  match pattern.value with
  | Core.PatternDefault ->
      fail ~loc:pattern.loc "default pattern cannot be lowered as a switch case"
  | Core.PatternLiteral lit -> (
      match constant_of_literal t pattern.loc scrutinee_ty lit with
      | Some value -> value
      | None ->
          fail ~loc:pattern.loc "non-constant pattern during LLVM lowering")
  | Core.PatternEnum enum_pat ->
      Llvm.const_int (i32_type t)
        (enum_tag_value enum_pat.value.enum_variant.value scrutinee_ty
           t.type_env pattern.loc)

and emit_match_arm t result_ty scrutinee_ty scrutinee_storage result_slot
    end_block arm arm_block =
  Llvm.position_at_end arm_block t.builder;
  push_scope t;
  (match (arm.value.pattern.value, scrutinee_ty, scrutinee_storage) with
  | Core.PatternEnum enum_pat, Analysis.ResolvedNamed _, Some storage ->
      bind_enum_pattern_payload t enum_pat scrutinee_ty storage
  | _ -> ());
  let value = emit_expr t arm.value.expr in
  (match result_slot with
  | Some slot ->
      let cast_value =
        emit_cast t value (expr_resolved_type t arm.value.expr) result_ty
      in
      ignore (Llvm.build_store cast_value slot t.builder)
  | None -> ());
  pop_scope t;
  if not (current_block_terminated t) then
    ignore (Llvm.build_br end_block t.builder)

and bind_enum_pattern_payload t enum_pat scrutinee_ty storage =
  match
    Analysis.lookup_enum_variant t.type_env enum_pat.loc scrutinee_ty
      enum_pat.value.enum_variant.value
  with
  | Some (_, []) -> ()
  | Some (_, payload_tys) ->
      if List.length enum_pat.value.binding <> List.length payload_tys then
        fail ~loc:enum_pat.loc
          "enum pattern payload binding count does not match the variant";
      let enum_ty = llvm_type_of_resolved t scrutinee_ty in
      let buf_ptr =
        Llvm.build_struct_gep enum_ty storage 1 "match.buf" t.builder
      in
      List.iter2
        (fun (binding : Core.pattern_binding) (payload_ty, payload_ptr) ->
          match binding.value with
          | Core.BindingIgnored -> ()
          | Core.BindingNamed id ->
              let payload_value =
                Llvm.build_load
                  (llvm_type_of_resolved t payload_ty)
                  payload_ptr "match.payload" t.builder
              in
              let slot =
                build_alloca t (llvm_type_of_resolved t payload_ty) id.value
              in
              ignore (Llvm.build_store payload_value slot t.builder);
              add_symbol t id.value
                (Variable_symbol
                   {
                     storage = slot;
                     resolved_type = payload_ty;
                     is_mutable = false;
                   }))
        enum_pat.value.binding
        (enum_payload_fields t ~loc:enum_pat.loc payload_tys buf_ptr)
  | None -> ()

and emit_deferred_exprs ?scope_count t =
  let fn = current_function t in
  if not fn.emitting_defers then (
    let saved_scopes = fn.scopes in
    fn.emitting_defers <- true;
    let frames =
      match scope_count with
      | None -> fn.defer_scopes
      | Some n -> List.filteri (fun i _ -> i < n) fn.defer_scopes
    in
    List.iter
      (List.iter (fun (expr, scopes) ->
           fn.scopes <- scopes;
           emit_discard_expr t expr))
      frames;
    fn.scopes <- saved_scopes;
    fn.emitting_defers <- false)

and emit_expr t (expr : Core.expression) =
  let fn = current_function t in
  let guards = ref [] in
  fn.guard_frames <- (List.length fn.scopes, guards) :: fn.guard_frames;
  let value =
    match expr.value with
    | Core.Memory mem -> emit_memory t expr mem
    | Core.Identifier id -> emit_identifier t expr id
    | Core.Literal lit -> emit_literal t expr lit
    | Core.Binary binary -> emit_binary t expr binary
    | Core.Unary unary -> emit_unary t expr unary
    | Core.Block block -> emit_block_expr t expr block
    | Core.ToBool inner ->
        let inner_value = emit_expr t inner in
        emit_to_bool t inner inner_value
    | Core.Initializer init -> emit_initializer t expr init
    | Core.As cast ->
        let value = emit_expr t cast.value.inner in
        emit_cast t value
          (expr_resolved_type t cast.value.inner)
          (expr_resolved_type t expr)
    | Core.SizeExpr _ | Core.SizeType _ -> (
        match constant_of_expr t expr with
        | Some value -> value
        | None -> fail ~loc:expr.loc "failed to lower size expression")
    | Core.Nil ->
        Llvm.const_null (llvm_type_of_resolved t (expr_resolved_type t expr))
    | Core.Zero -> zero_constant t (expr_resolved_type t expr)
    | Core.Fill inner ->
        let scalar = emit_expr t inner in
        let scalar =
          emit_cast t scalar (expr_resolved_type t inner) Analysis.ResolvedFloat
        in
        let target = expr_resolved_type t expr in
        let count =
          match target with
          | Analysis.ResolvedVec vec -> vec.dimension
          | Analysis.ResolvedMatrix mat -> mat.rows * mat.columns
          | _ -> fail ~loc:expr.loc "invalid fill target"
        in
        let initial =
          Llvm.build_insertelement
            (Llvm.undef (llvm_type_of_resolved t target))
            scalar
            (Llvm.const_int (i32_type t) 0)
            "fill.scalar" t.builder
        in
        let mask =
          Llvm.const_vector (Array.make count (Llvm.const_int (i32_type t) 0))
        in
        Llvm.build_shufflevector initial initial mask "fill" t.builder
    | Core.Match match_expr -> emit_match t expr match_expr
    | Core.ConstructAllocation allocation ->
        let inner =
          resolved_type_of_core_type t allocation.loc allocation.value.ty
        in
        emit_allocate t expr allocation.value.kind allocation.value.failure
          inner 1 None (Some allocation.value.args)
    | Core.Ref inner -> emit_lvalue t inner
    | Core.Load inner ->
        let ptr =
          dereference_pointer t (expr_resolved_type t inner) (emit_expr t inner)
        in
        Llvm.build_load
          (llvm_type_of_resolved t (expr_resolved_type t expr))
          ptr "load" t.builder
    | Core.Call call -> emit_call t expr call
    | Core.Index index -> (
        match matrix_row_access t expr with
        | Some (mat, row_ptr) -> load_matrix_row t row_ptr mat
        | None ->
            let ptr = emit_index_lvalue t expr index in
            Llvm.build_load
              (llvm_type_of_resolved t (expr_resolved_type t expr))
              ptr "index.load" t.builder)
    | Core.Field field -> (
        match matrix_row_access t expr with
        | Some (mat, row_ptr) -> load_matrix_row t row_ptr mat
        | None ->
            let ptr = emit_field_lvalue t expr field in
            Llvm.build_load
              (llvm_type_of_resolved t (expr_resolved_type t expr))
              ptr "field.load" t.builder)
    | Core.Assign write -> emit_assign t expr write
    | Core.Mutate write -> emit_mutate t expr write
  in
  emit_after_expr_actions t expr value;
  List.iter (release_guard t) !guards;
  fn.guard_frames <- List.tl fn.guard_frames;
  value

and emit_memory t (expr : Core.expression) (mem : Core.memory_expr) =
  let operand () =
    match mem.value.operand with
    | Some e -> e
    | None -> fail ~loc:expr.loc "missing memory operand"
  in
  match mem.value.op with
  | Allocate (mode, failure) ->
      let allocated =
        match mem.value.ty with
        | Some ty -> resolved_type_of_core_type t ty.loc ty
        | None -> expr_resolved_type t (operand ())
      in
      let inner, count =
        match (mem.value.ty, allocated) with
        | Some _, Analysis.ResolvedArray (ty, count) -> (ty, count)
        | _, ty -> (ty, 1)
      in
      emit_allocate t expr mode failure inner count mem.value.operand None
  | Move ->
      let inner = operand () in
      let ptr = emit_lvalue t inner in
      let ty = llvm_type_of_resolved t (expr_resolved_type t inner) in
      let value = Llvm.build_load ty ptr "move.handle" t.builder in
      (match expr_resolved_type t inner with
      | Analysis.ResolvedManaged (Gc, _) ->
          ignore
            (memory_call t "__haven_gc_move_out" (void_type t) [| ptr; value |])
      | _ -> ());
      ignore (Llvm.build_store (Llvm.const_null ty) ptr t.builder);
      value
  | Lease _ -> (
      let value = emit_expr t (operand ()) in
      match expr_resolved_type t (operand ()) with
      | resolved
        when Option.fold ~none:false
               ~some:(fun (_, inner) -> Collection_types.is_text inner)
               (Collection_types.owner resolved) ->
          let kind, inner = Option.get (Collection_types.owner resolved) in
          memory_call t "__haven_text_lease" (ptr_type t)
            [|
              value;
              const_i32 t (collection_kind kind);
              const_i32 t (if inner = Collection_types.cstr then 1 else 0);
            |]
      | Analysis.ResolvedManaged (Gc, _) ->
          memory_call t "__haven_gc_pin" (ptr_type t) [| value |]
      | Analysis.ResolvedManaged (Rc, _) -> value
      | _ -> fail "invalid lease target")
  | EndLease ->
      let value = emit_expr t (operand ()) in
      (match expr_resolved_type t (operand ()) with
      | resolved
        when Option.fold ~none:false
               ~some:(fun (_, inner) -> Collection_types.is_text inner)
               (Collection_types.owner resolved) ->
          let kind, _ = Option.get (Collection_types.owner resolved) in
          ignore
            (memory_call t "__haven_text_end_lease" (void_type t)
               [| value; const_i32 t (collection_kind kind) |])
      | Analysis.ResolvedManaged (Gc, _) ->
          ignore (memory_call t "__haven_gc_unpin" (void_type t) [| value |])
      | Analysis.ResolvedManaged (Rc, _) -> ()
      | _ -> fail "invalid lease cleanup");
      unit_value t
  | Free ->
      let value = emit_expr t (operand ()) in
      let name =
        if
          Option.bind
            (Some (expr_resolved_type t (operand ())))
            Collection_types.owner
          <> None
        then "__haven_sequence_free"
        else "free"
      in
      ignore (memory_call t name (void_type t) [| value |]);
      unit_value t
  | Downgrade ->
      memory_call t "__haven_downgrade" (ptr_type t)
        [| emit_expr t (operand ()) |]
  | Upgrade ->
      memory_call t "__haven_upgrade" (ptr_type t)
        [| emit_expr t (operand ()) |]
  | Collect ->
      ignore (memory_call t "__haven_gc_collect" (void_type t) [||]);
      unit_value t

and emit_allocate t (expr : Core.expression) mode failure_policy inner count
    initial_value_ast arguments =
  if Collection_types.is_opaque inner then
    emit_collection_allocate t mode failure_policy inner initial_value_ast
      arguments
  else
    let llvm_ty = llvm_type_of_resolved t ~loc:expr.loc inner in
    let size = Llvm_target.DataLayout.abi_size llvm_ty t.data_layout in
    let align = Llvm_target.DataLayout.abi_align llvm_ty t.data_layout in
    if
      size <= 0L || count <= 0
      || size > Int64.div Int64.max_int (Int64.of_int count)
    then
      fail ~loc:expr.loc
        "typed allocation size overflows the supported address range";
    let value = Option.map (emit_expr t) initial_value_ast in
    let param_types =
      match inner with
      | Analysis.ResolvedNamed (name, _) -> (
          match Analysis.lookup_type_lifecycle t.type_env name with
          | Some { construct = Some ctor; _ } ->
              List.map
                (fun (p : Core.param) ->
                  resolved_type_of_core_type t p.loc p.value.ty)
                (Analysis.lifecycle_user_params ctor)
          | _ -> [])
      | _ -> []
    in
    let args =
      Option.map
        (List.mapi (fun i e ->
             let value = emit_expr t e in
             let expected = List.nth param_types i in
             (expected, emit_cast t value (expr_resolved_type t e) expected)))
        arguments
    in
    let size_value n = Llvm.const_of_int64 (i64_type t) n false in
    let pointer =
      if mode = Manual then (
        if align > 16 then
          fail ~loc:expr.loc
            "over-aligned manual allocation is not yet supported";
        memory_call t "__haven_manual_alloc" (ptr_type t)
          [| size_value (Int64.of_int count); size_value size |])
      else (
        ignore (require_preamble t ~loc:expr.loc "managed allocation");
        let callback = memory_visitor t mode inner in
        memory_call t "__haven_managed_alloc" (ptr_type t)
          [|
            size_value size;
            size_value (Int64.of_int align);
            size_value (Int64.of_int count);
            callback;
            const_i32 t (if mode = Gc then 1 else 0);
          |])
    in
    (* Payload initialization and constructors never dereference allocation failure.
     Ownership already acquired for initializers/arguments is released on failure. *)
    if mode = Rc || value <> None || args <> None || failure_policy = Abort then (
      let fn = Llvm.block_parent (Llvm.insertion_block t.builder) in
      let success = Llvm.append_block t.context "allocation.init" fn in
      let failure = Llvm.append_block t.context "allocation.nil" fn in
      let done_block = Llvm.append_block t.context "allocation.done" fn in
      ignore
        (Llvm.build_cond_br
           (Llvm.build_is_not_null pointer "allocation.ok" t.builder)
           success failure t.builder);
      Llvm.position_at_end failure t.builder;
      Option.iter (emit_ownership_on_value t Analysis.Release inner) value;
      Option.iter
        (List.iter (fun (ty, v) ->
             emit_ownership_on_value t Analysis.Release ty v))
        args;
      (match failure_policy with
      | ReturnNil -> ignore (Llvm.build_br done_block t.builder)
      | Abort ->
          ignore (memory_call t "__haven_allocation_abort" (void_type t) [||]);
          ignore (Llvm.build_unreachable t.builder));
      Llvm.position_at_end success t.builder;
      let payload =
        if mode = Gc then
          memory_call t "__haven_gc_pin" (ptr_type t) [| pointer |]
        else pointer
      in
      (match value with
      | Some value ->
          ignore (Llvm.build_store value payload t.builder);
          finish_gc_store t inner payload
      | None ->
          if mode = Rc then
            for index = 0 to count - 1 do
              let slot =
                Llvm.build_in_bounds_gep llvm_ty payload
                  [| const_i32 t index |]
                  "allocation.element" t.builder
              in
              emit_default_initialize_storage
                ~run_constructor:(mode = Rc && arguments = None)
                t inner slot;
              Option.iter
                (fun args ->
                  emit_constructor_call t inner slot (List.map snd args))
                args
            done);
      if mode = Gc then
        ignore (memory_call t "__haven_gc_unpin" (void_type t) [| pointer |]);
      ignore (Llvm.build_br done_block t.builder);
      Llvm.position_at_end done_block t.builder);
    pointer

and emit_assign t (expr : Core.expression) (write : Core.write) =
  let target_ptr = emit_lvalue t write.value.target in
  Hashtbl.replace t.ownership_target_storage
    (expr_id write.value.target)
    target_ptr;
  let target_resolved = expr_resolved_type t write.value.target in
  let value = emit_expr t write.value.value in
  let cast_value =
    coerce_store_value t ~loc:expr.loc value
      (expr_resolved_type t write.value.value)
      target_resolved
  in
  emit_before_expr_actions t expr;
  (match matrix_row_type t write.value.target with
  | Some mat -> store_matrix_row t target_ptr mat cast_value
  | None -> ignore (Llvm.build_store cast_value target_ptr t.builder));
  finish_gc_store t target_resolved target_ptr;
  cast_value

and emit_mutate t (expr : Core.expression) (write : Core.write) =
  let target_value = emit_expr t write.value.target in
  let target_resolved = expr_resolved_type t write.value.target in
  let pointee, target_ptr =
    match target_resolved with
    | Analysis.ResolvedManaged ((Gc | Rc), inner)
    | Analysis.ResolvedPointer inner
    | Analysis.ResolvedCell inner ->
        (inner, dereference_pointer t target_resolved target_value)
    | _ ->
        fail ~loc:expr.loc
          "mutate requires pointer-like target during LLVM lowering"
  in
  Hashtbl.replace t.ownership_target_storage
    (expr_id write.value.target)
    target_ptr;
  let value = emit_expr t write.value.value in
  let cast_value =
    emit_cast t value (expr_resolved_type t write.value.value) pointee
  in
  emit_before_expr_actions t expr;
  ignore (Llvm.build_store cast_value target_ptr t.builder);
  finish_gc_store t pointee target_ptr;
  cast_value

and emit_unary t (expr : Core.expression) (unary : Core.unary) =
  let inner = emit_expr t unary.value.inner in
  match (unary.value.op, expr_resolved_type t unary.value.inner) with
  | ( Core.Negate,
      ( Analysis.ResolvedFloat | Analysis.ResolvedF64 | Analysis.ResolvedVec _
      | Analysis.ResolvedMatrix _ ) ) ->
      Llvm.build_fneg inner "fneg" t.builder
  | Core.Negate, Analysis.ResolvedInt _ ->
      let inner_cast =
        emit_cast t inner
          (expr_resolved_type t unary.value.inner)
          (expr_resolved_type t expr)
      in
      Llvm.build_neg inner_cast "neg" t.builder
  | Core.Not, _ ->
      let bool_value = emit_to_bool t unary.value.inner inner in
      Llvm.build_not bool_value "not" t.builder
  | Core.Complement, Analysis.ResolvedInt _ ->
      let inner_cast =
        emit_cast t inner
          (expr_resolved_type t unary.value.inner)
          (expr_resolved_type t expr)
      in
      Llvm.build_not inner_cast "compl" t.builder
  | _ -> fail ~loc:expr.loc "unsupported unary operator during LLVM lowering"

and emit_block_expr t (expr : Core.expression) block =
  let slot =
    match expr_resolved_type t expr with
    | Analysis.ResolvedVoid -> None
    | ty -> Some (build_alloca t (llvm_type_of_resolved t ty) "block.result")
  in
  let end_block =
    Llvm.append_block t.context "block.end" (current_function t).fn_value
  in
  push_scope t;
  emit_statements t block.value.statements;
  if not (current_block_terminated t) then (
    Option.iter
      (fun result ->
        let value = emit_expr t result in
        match slot with
        | Some slot ->
            ignore
              (Llvm.build_store
                 (emit_cast t value
                    (expr_resolved_type t result)
                    (expr_resolved_type t expr))
                 slot t.builder)
        | None -> ())
      block.value.result;
    emit_deferred_exprs ~scope_count:1 t;
    emit_block_exit_actions t block;
    ignore (Llvm.build_br end_block t.builder));
  pop_scope t;
  Llvm.position_at_end end_block t.builder;
  match slot with
  | Some slot ->
      Llvm.build_load
        (llvm_type_of_resolved t (expr_resolved_type t expr))
        slot "block.result" t.builder
  | None -> unit_value t

and emit_discard_expr t (expr : Core.expression) =
  let value = emit_expr t expr in
  match expr.value with
  | Core.Memory
      { value = { op = Allocate _ | Move | Downgrade | Upgrade; _ }; _ }
  | Core.Call _ | Core.ConstructAllocation _ ->
      let ty = expr_resolved_type t expr in
      if Analysis.resolved_contains_ownership t.type_env [] expr.loc ty then
        emit_ownership_on_value t Analysis.Release ty value
  | _ -> ()

and emit_statements t statements = List.iter (emit_statement t) statements

and emit_statement t (stmt : Core.statement) =
  match stmt.value with
  | Core.Expression expr -> emit_discard_expr t expr
  | Core.CompileAssert _ ->
      fail ~loc:stmt.loc "compile-time assert reached LLVM lowering"
  | Core.Let binding ->
      let resolved = binding_resolved_type t binding in
      let slot =
        build_alloca t
          (llvm_type_of_resolved t resolved)
          binding.value.name.value
      in
      Hashtbl.replace t.owned_storage
        (owned_key binding.value.name.value binding.loc)
        slot;
      let value = emit_expr t binding.value.init_expr in
      ignore
        (Llvm.build_store
           (coerce_store_value t ~loc:binding.loc value
              (expr_resolved_type t binding.value.init_expr)
              resolved)
           slot t.builder);
      add_symbol t binding.value.name.value
        (Variable_symbol
           {
             storage = slot;
             resolved_type = resolved;
             is_mutable = binding.value.mut;
           })
  | Core.Return expr ->
      let fn = current_function t in
      Option.iter
        (fun returned ->
          let value = emit_expr t returned in
          match fn.return_slot with
          | Some slot ->
              ignore
                (Llvm.build_store
                   (emit_cast t value
                      (expr_resolved_type t returned)
                      fn.return_resolved_type)
                   slot t.builder)
          | None -> ())
        expr;
      emit_deferred_exprs t;
      emit_guard_exits t 0;
      emit_before_stmt_actions t stmt;
      ignore (Llvm.build_br fn.return_block t.builder);
      let dead_block = Llvm.append_block t.context "after.return" fn.fn_value in
      Llvm.position_at_end dead_block t.builder
  | Core.Defer expr -> (
      let fn = current_function t in
      match fn.defer_scopes with
      | frame :: rest -> fn.defer_scopes <- ((expr, fn.scopes) :: frame) :: rest
      | [] -> fail "missing defer scope")
  | Core.Loop loop -> emit_loop t stmt loop
  | Core.Break ->
      let _, break_block, depth =
        match (current_function t).loop_stack with
        | loop :: _ -> loop
        | [] ->
            fail ~loc:stmt.loc "break used outside a loop during LLVM lowering"
      in
      emit_deferred_exprs
        ~scope_count:(List.length (current_scopes t) - depth)
        t;
      emit_guard_exits t (depth + 1);
      emit_before_stmt_actions t stmt;
      ignore (Llvm.build_br break_block t.builder);
      let dead_block =
        Llvm.append_block t.context "after.break" (current_function t).fn_value
      in
      Llvm.position_at_end dead_block t.builder
  | Core.Continue ->
      let continue_block, _, depth =
        match (current_function t).loop_stack with
        | loop :: _ -> loop
        | [] ->
            fail ~loc:stmt.loc
              "continue used outside a loop during LLVM lowering"
      in
      emit_deferred_exprs
        ~scope_count:(List.length (current_scopes t) - depth)
        t;
      emit_guard_exits t (depth + 1);
      emit_before_stmt_actions t stmt;
      ignore (Llvm.build_br continue_block t.builder);
      let dead_block =
        Llvm.append_block t.context "after.continue"
          (current_function t).fn_value
      in
      Llvm.position_at_end dead_block t.builder

and emit_loop t stmt (loop : Core.loop_stmt) =
  push_scope t;
  emit_statements t loop.value.init;
  let fn = current_function t in
  let cond_block = Llvm.append_block t.context "loop.cond" fn.fn_value in
  let body_block = Llvm.append_block t.context "loop.body" fn.fn_value in
  let step_block = Llvm.append_block t.context "loop.step" fn.fn_value in
  let end_block = Llvm.append_block t.context "loop.end" fn.fn_value in
  ignore (Llvm.build_br cond_block t.builder);
  fn.loop_stack <-
    (step_block, end_block, List.length fn.scopes) :: fn.loop_stack;
  Llvm.position_at_end cond_block t.builder;
  let cond_value = emit_expr t loop.value.cond in
  ignore
    (Llvm.build_cond_br
       (emit_to_bool t loop.value.cond cond_value)
       body_block end_block t.builder);
  Llvm.position_at_end body_block t.builder;
  emit_block_statements t loop.value.body;
  if not (current_block_terminated t) then
    ignore (Llvm.build_br step_block t.builder);
  Llvm.position_at_end step_block t.builder;
  emit_statements t loop.value.step;
  if not (current_block_terminated t) then
    ignore (Llvm.build_br cond_block t.builder);
  Llvm.position_at_end end_block t.builder;
  fn.loop_stack <- List.tl fn.loop_stack;
  emit_deferred_exprs ~scope_count:1 t;
  emit_loop_exit_actions t stmt;
  pop_scope t

and emit_block_statements t (block : Core.block) =
  push_scope t;
  emit_statements t block.value.statements;
  if not (current_block_terminated t) then (
    Option.iter (emit_discard_expr t) block.value.result;
    emit_deferred_exprs ~scope_count:1 t;
    emit_block_exit_actions t block);
  pop_scope t

let rec single_expression_body (body : Core.block) =
  match (body.value.statements, body.value.result) with
  | [], Some { value = Core.Block nested; _ } -> single_expression_body nested
  | [], Some _ -> true
  | _ -> false

let declare_function_symbol t (fn : Core.function_decl) =
  let resolved = function_resolved_type t fn in
  match resolved with
  | Analysis.ResolvedFunction (params, ret, vararg) ->
      let fn_ty =
        abi_function_type t
          ~intrinsic:(Option.is_some fn.value.intrinsic)
          params ret vararg
      in
      let fn_value =
        match fn.value.intrinsic with
        | Some intr ->
            let overloads =
              List.map
                (fun (ty : Core.haven_type) ->
                  let resolved_ty = resolved_type_of_core_type t ty.loc ty in
                  llvm_intrinsic_suffix ~loc:ty.loc resolved_ty)
                intr.value.types
            in
            let name =
              match overloads with
              | [] -> intr.value.name.value
              | _ -> String.concat "." (intr.value.name.value :: overloads)
            in
            declare_function_if_missing t name fn_ty
        | None ->
            let fn_value =
              Llvm.declare_function fn.value.name.value fn_ty t.llmodule
            in
            Llvm.set_linkage
              (if Visibility.is_external fn.value.visibility then
                 Llvm.Linkage.External
               else Llvm.Linkage.Internal)
              fn_value;
            Llvm.set_function_call_conv Llvm.CallConv.c fn_value;
            add_abi_attrs t Llvm.add_function_attr fn_value params ret;
            (* Advisory only: body shape, not source spelling, controls the hint.
               Declaration-only imports have no body and retain their attributes. *)
            if
              Option.fold ~none:false ~some:single_expression_body
                fn.value.definition
            then
              Llvm.add_function_attr fn_value
                (Llvm.create_enum_attr t.context "inlinehint" 0L)
                Llvm.AttrIndex.Function;
            fn_value
      in
      let symbol =
        Function_symbol
          {
            fn = fn_value;
            fn_type = fn_ty;
            resolved_type = resolved;
            vararg;
            named_params = List.length params;
          }
      in
      Hashtbl.replace t.functions fn.value.name.value symbol;
      symbol
  | _ ->
      fail ~loc:fn.loc "function declaration did not resolve to function type"

let declare_global_symbol t (decl : Core.var_decl) =
  let resolved = resolved_type_of_core_type t decl.loc decl.value.ty in
  let storage =
    Llvm.declare_global
      (llvm_type_of_resolved t resolved)
      decl.value.name.value t.llmodule
  in
  Llvm.set_linkage
    (if Visibility.is_external decl.value.visibility then Llvm.Linkage.External
     else Llvm.Linkage.Internal)
    storage;
  Llvm.set_global_constant (not decl.value.is_mutable) storage;
  if
    decl.value.init_expr = None
    && not (Visibility.is_external decl.value.visibility)
  then Llvm.set_initializer (zero_constant t resolved) storage;
  let symbol =
    Variable_symbol
      { storage; resolved_type = resolved; is_mutable = decl.value.is_mutable }
  in
  Hashtbl.replace t.globals decl.value.name.value symbol;
  symbol

let rec declare_toplevel t (decl : Core.top_decl) =
  match decl.value with
  | Core.TDecl ty -> declare_type_decl t ty
  | Core.FDecl fn -> ignore (declare_function_symbol t fn)
  | Core.Foreign foreign ->
      List.iter
        (fun (fn : Core.function_decl) ->
          ignore
            (declare_function_symbol t
               { fn with value = { fn.value with definition = None } }))
        foreign.value.decls
  | Core.VDecl binding -> ignore (declare_global_symbol t binding)
  | Core.Import _ | Core.CImport _ -> ()

and declare_type_decl t (ty : Core.type_decl) =
  match ty.value.data with
  | Core.TypeDeclStruct decl ->
      ignore
        (llvm_struct_type t
           (Analysis.ResolvedNamed (ty.value.name.value, []))
           decl)
  | Core.TypeDeclEnum decl ->
      if decl.value.generics = [] then
        ignore
          (llvm_enum_type t
             (Analysis.ResolvedNamed (ty.value.name.value, []))
             decl)
  | Core.TypeDeclAlias _ | Core.TypeDeclForward -> ()

let lower_global_initializer t (decl : Core.var_decl) =
  match lookup_global_symbol t decl.value.name.value with
  | Variable_symbol { storage; resolved_type; _ } -> (
      match decl.value.init_expr with
      | None ->
          if not (Visibility.is_external decl.value.visibility) then (
            Llvm.set_global_constant false storage;
            Llvm.set_initializer (zero_constant t resolved_type) storage;
            t.global_inits_rev <- { decl; storage } :: t.global_inits_rev)
      | Some init -> (
          match constant_for_type t resolved_type init with
          | Some constant -> Llvm.set_initializer constant storage
          | None ->
              Llvm.set_global_constant false storage;
              Llvm.set_initializer (zero_constant t resolved_type) storage;
              t.global_inits_rev <- { decl; storage } :: t.global_inits_rev))
  | Function_symbol _ ->
      fail "global %s unexpectedly resolved to function" decl.value.name.value

let lower_globals t =
  List.iter
    (fun (decl : Core.top_decl) ->
      match decl.value with
      | Core.VDecl binding -> lower_global_initializer t binding
      | _ -> ())
    t.pipeline.cleaned.program.value.decls

let emit_global_ctor t =
  match List.rev t.global_inits_rev with
  | [] -> ()
  | inits ->
      let fn_ty = Llvm.function_type (void_type t) [||] in
      let fn = Llvm.declare_function "__haven_global_init" fn_ty t.llmodule in
      Llvm.set_linkage Llvm.Linkage.Internal fn;
      Llvm.set_function_call_conv Llvm.CallConv.c fn;
      let entry = Llvm.append_block t.context "entry" fn in
      let fn_state =
        {
          fn_decl =
            {
              value =
                {
                  visibility = Visibility.File;
                  impure = true;
                  name =
                    {
                      value = "__haven_global_init";
                      loc = dummy_loc;
                      analysis_scope = None;
                    };
                  definition = None;
                  intrinsic = None;
                  params =
                    {
                      value = { params = []; vararg = false };
                      loc = dummy_loc;
                      analysis_scope = None;
                    };
                  return_type =
                    Some
                      {
                        value = Core.VoidType;
                        loc = dummy_loc;
                        analysis_scope = None;
                      };
                  vararg = false;
                };
              loc = dummy_loc;
              analysis_scope = None;
            };
          fn_value = fn;
          entry_block = entry;
          return_block = Llvm.append_block t.context "return" fn;
          return_slot = None;
          return_resolved_type = Analysis.ResolvedVoid;
          scopes = [ String_map.empty ];
          defer_scopes = [ [] ];
          loop_stack = [];
          emitting_defers = false;
          guard_frames = [];
        }
      in
      t.current_function <- Some fn_state;
      Llvm.position_at_end entry t.builder;
      List.iter
        (fun { decl; storage } ->
          let resolved = resolved_type_of_core_type t decl.loc decl.value.ty in
          match decl.value.init_expr with
          | None -> emit_default_initialize_storage t resolved storage
          | Some init ->
              let value = emit_expr t init in
              ignore
                (Llvm.build_store
                   (coerce_store_value t ~loc:init.loc value
                      (expr_resolved_type t init)
                      resolved)
                   storage t.builder))
        inits;
      ignore (Llvm.build_br fn_state.return_block t.builder);
      Llvm.position_at_end fn_state.return_block t.builder;
      ignore (Llvm.build_ret_void t.builder);
      t.current_function <- None;
      let ctor_ty =
        Llvm.struct_type t.context [| i32_type t; ptr_type t; ptr_type t |]
      in
      let entry =
        Llvm.const_struct t.context
          [|
            Llvm.const_int (i32_type t) 65535;
            Llvm.const_pointercast fn (ptr_type t);
            Llvm.const_null (ptr_type t);
          |]
      in
      let global =
        Llvm.define_global "llvm.global_ctors"
          (Llvm.const_array ctor_ty [| entry |])
          t.llmodule
      in
      Llvm.set_linkage Llvm.Linkage.Appending global

let lower_function_body t (fn_decl : Core.function_decl) =
  let symbol_fn, symbol_resolved_type =
    match lookup_function_symbol t fn_decl.value.name.value with
    | Function_symbol { fn; resolved_type; _ } -> (fn, resolved_type)
    | Variable_symbol _ ->
        fail ~loc:fn_decl.loc "function symbol %s resolved to variable"
          fn_decl.value.name.value
  in
  match fn_decl.value.definition with
  | None -> ()
  | Some body ->
      let entry =
        match Llvm.block_begin symbol_fn with
        | Llvm.Before block -> block
        | Llvm.At_end _ -> Llvm.append_block t.context "entry" symbol_fn
      in
      let return_block = Llvm.append_block t.context "return" symbol_fn in
      Llvm.position_at_end entry t.builder;
      let return_resolved_type =
        match symbol_resolved_type with
        | Analysis.ResolvedFunction (_, ret, _) -> ret
        | _ -> Analysis.ResolvedVoid
      in
      let return_slot =
        match return_resolved_type with
        | Analysis.ResolvedVoid -> None
        | ret when abi_indirect_result t ret -> Some (Llvm.param symbol_fn 0)
        | ret ->
            Some
              (Llvm.build_alloca
                 (llvm_type_of_resolved t ret)
                 "retval" t.builder)
      in
      let fn_state =
        {
          fn_decl;
          fn_value = symbol_fn;
          entry_block = entry;
          return_block;
          return_slot;
          return_resolved_type;
          scopes = [ String_map.empty ];
          defer_scopes = [ [] ];
          loop_stack = [];
          emitting_defers = false;
          guard_frames = [];
        }
      in
      t.current_function <- Some fn_state;
      Llvm.position_at_end entry t.builder;
      List.iteri
        (fun index (param : Core.param) ->
          let resolved =
            resolved_type_of_core_type t param.loc param.value.ty
          in
          let slot =
            build_alloca t
              (llvm_type_of_resolved t resolved)
              param.value.name.value
          in
          Hashtbl.replace t.owned_storage
            (owned_key param.value.name.value param.loc)
            slot;
          let param_value =
            let offset =
              if abi_indirect_result t return_resolved_type then 1 else 0
            in
            unpack_abi_value t resolved (Llvm.param symbol_fn (index + offset))
          in
          ignore (Llvm.build_store param_value slot t.builder);
          add_symbol t param.value.name.value
            (Variable_symbol
               { storage = slot; resolved_type = resolved; is_mutable = false }))
        fn_decl.value.params.value.params;
      push_scope t;
      emit_statements t body.value.statements;
      if not (current_block_terminated t) then (
        Option.iter
          (fun result ->
            let value = emit_expr t result in
            match return_slot with
            | Some slot ->
                ignore
                  (Llvm.build_store
                     (emit_cast t value
                        (expr_resolved_type t result)
                        return_resolved_type)
                     slot t.builder)
            | None -> ())
          body.value.result;
        emit_deferred_exprs t;
        emit_block_exit_actions t body;
        pop_scope t;
        emit_function_exit_actions t fn_decl;
        ignore (Llvm.build_br return_block t.builder));
      if List.length (current_scopes t) > 1 then pop_scope t;
      Llvm.position_at_end return_block t.builder;
      (match return_slot with
      | Some _ when abi_indirect_result t return_resolved_type ->
          ignore (Llvm.build_ret_void t.builder)
      | Some slot ->
          ignore
            (Llvm.build_ret
               (pack_abi_value t ~result:true return_resolved_type
                  (Llvm.build_load
                     (llvm_type_of_resolved t return_resolved_type)
                     slot "retval" t.builder))
               t.builder)
      | None -> ignore (Llvm.build_ret_void t.builder));
      t.current_function <- None

let lower_functions t =
  List.iter
    (fun (decl : Core.top_decl) ->
      match decl.value with
      | Core.FDecl fn -> lower_function_body t fn
      | Core.Foreign _ -> ()
      | Core.TDecl _ | Core.VDecl _ | Core.Import _ | Core.CImport _ -> ())
    t.pipeline.cleaned.program.value.decls

let verify_and_run_passes ?(options = default_codegen_options) t =
  match Llvm_analysis.verify_module t.llmodule with
  | Some reason -> fail "LLVM module verification failed:\n%s" reason
  | None -> (
      let opts = Llvm_passbuilder.create_passbuilder_options () in
      Llvm_passbuilder.passbuilder_options_set_debug_logging opts
        options.debug_llvm;
      let result =
        Llvm_passbuilder.run_passes t.llmodule
          (pass_pipeline options.opt_level)
          t.target_machine opts
      in
      Llvm_passbuilder.dispose_passbuilder_options opts;
      match result with
      | Ok () -> ()
      | Error msg -> fail "LLVM pass pipeline failed: %s" msg)

let compile ?(options = default_codegen_options) pipeline =
  let t = create_context ~options pipeline in
  List.iter (declare_toplevel t) pipeline.cleaned.program.value.decls;
  lower_globals t;
  emit_global_ctor t;
  lower_functions t;
  verify_and_run_passes ~options t;
  t

let emit_module ?(options = default_codegen_options) pipeline =
  (compile ~options pipeline).llmodule

let emit_ir_string ?(options = default_codegen_options) pipeline =
  let compiled = compile ~options pipeline in
  Llvm.string_of_llmodule compiled.llmodule

let emit_assembly_file compiled path =
  Llvm_target.TargetMachine.emit_to_file compiled.llmodule
    Llvm_target.CodeGenFileType.AssemblyFile path compiled.target_machine

let emit_object_file compiled path =
  Llvm_target.TargetMachine.emit_to_file compiled.llmodule
    Llvm_target.CodeGenFileType.ObjectFile path compiled.target_machine

let emit_bitcode_file compiled path =
  if not (Llvm_bitwriter.write_bitcode_file compiled.llmodule path) then
    fail "failed to write LLVM bitcode to %s" path
