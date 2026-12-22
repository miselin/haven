open Analysis_types
open Haven_token.Token
module Paths = Set.Make (String)

type lease = { scope : int; unsafe : bool }
type binding = { depth : int; leases : lease list; managed : bool }

type loop = {
  outer : Paths.t;
  entry : Paths.t;
  mutable breaks : Paths.t list;
  defer_depth : int;
}

type state = {
  typed : typing_result;
  types : type_env;
  mutable moved : Paths.t;
  mutable diagnostics : diagnostic list;
  mutable loops : loop list;
  mutable defers : (Core.expression * binding String_map.t * int) list list;
}

let error st loc message =
  st.diagnostics <-
    { category = Ownership; level = Error; loc; message } :: st.diagnostics

let ty st (e : Core.expression) =
  Option.bind
    (Hashtbl.find_opt st.typed.annotations.exprs (expr_id e))
    (fun a -> a.resolved_type)

let starts a b = String.equal a b || String.starts_with ~prefix:(a ^ ".") b

let rec path (e : Core.expression) =
  match e.value with
  | Core.Identifier id -> Some id.value
  | Core.Field f ->
      Option.map (fun p -> p ^ "." ^ f.value.field.value) (path f.value.target)
  | Core.Index i -> (
      match i.value.index.value with
      | Core.Literal { value = Core.Integer n; _ } ->
          Option.map (fun p -> p ^ "." ^ string_of_int n) (path i.value.target)
      | _ -> None)
  | _ -> None

let rec managed_members st active t =
  match t with
  | ResolvedManaged (mode, _) -> [ mode ]
  | ResolvedArray (inner, _) -> managed_members st active inner
  | ResolvedNamed (name, _) when not (List.mem name active) -> (
      match lookup_struct_fields st.types dummy_loc t with
      | Some fields ->
          List.concat_map
            (fun (_, t) -> managed_members st (name :: active) t)
            fields
      | None -> (
          match lookup_enum_decl st.types dummy_loc t with
          | Some (decl, subst) ->
              List.concat_map
                (fun (v : Core.enum_variant) ->
                  List.concat_map
                    (fun core ->
                      Option.fold ~none:[]
                        ~some:(managed_members st (name :: active))
                        (resolve_core_type st.types [] subst v.loc core))
                    v.value.inner_tys)
                decl.value.variants
          | None -> []))
  | _ -> []

let rec inline_list st active = function
  | ResolvedNamed ("list", [ _ ]) -> true
  | ResolvedArray (t, _) -> inline_list st active t
  | ResolvedNamed (name, _) as t when not (List.mem name active) ->
      Option.fold ~none:false
        ~some:(List.exists (fun (_, t) -> inline_list st (name :: active) t))
        (lookup_struct_fields st.types dummy_loc t)
  | _ -> false

let new_owned st t =
  List.exists (fun kind -> kind <> Manual) (managed_members st [] t)

let rec validate_layout st loc mode active t =
  match t with
  | ResolvedManaged (child, _)
    when mode <> child && not (mode = Rc && child = WeakRc) ->
      error st loc
        "mixed managed heaps and managed fields in manual allocations are not \
         supported"
  | ResolvedNamed ("list", [ element ]) ->
      validate_layout st loc mode active element;
      let rec safe active = function
        | ResolvedNamed ("list", [ _ ]) ->
            error st loc "list elements require explicit owner pointers"
        | ResolvedNamed (name, _) as t when not (List.mem name active) ->
            (match lookup_type_lifecycle st.types name with
            | Some { construct = Some _; _ } | Some { destruct = Some _; _ } ->
                error st loc
                  "inline list elements with lifecycle hooks are not supported"
            | _ -> ());
            Option.iter
              (List.iter (fun (_, ty) -> safe (name :: active) ty))
              (lookup_struct_fields st.types loc t)
        | ResolvedArray (t, _) -> safe active t
        | _ -> ()
      in
      safe [] element
  | ResolvedNamed ("cstr", []) -> ()
  | ResolvedArray (inner, count) ->
      if Collection_types.is_opaque inner then
        error st loc
          "allocation arrays of opaque collections/text are not supported";
      if count <= 0 then
        error st loc "typed allocation arrays require a positive constant count";
      validate_layout st loc mode active inner
  | ResolvedNamed (name, _) when not (List.mem name active) -> (
      match lookup_named_type st.types name with
      | Some (TypeStruct _) ->
          (match lookup_type_lifecycle st.types name with
          | Some { construct = Some _; _ } | Some { destruct = Some _; _ } ->
              if mode <> Rc then
                error st loc
                  "custom lifecycle is supported only by RC allocation"
          | _ -> ());
          Option.iter
            (List.iter (fun (_, t) ->
                 validate_layout st loc mode (name :: active) t))
            (lookup_struct_fields st.types loc t)
      | Some (TypeEnum _) when mode = Rc ->
          if new_owned st t then
            error st loc "managed enum payloads are not yet supported"
      | _ ->
          error st loc
            "typed allocation currently supports concrete structs, scalars and \
             fixed arrays")
  | ResolvedFunction _ ->
      (* Function values are pointer-sized code addresses, not owned closures.
         Their signatures must be concrete before generating an indirect call. *)
      if type_has_specialization_hole (core_type_of_resolved_ty loc t) then
        error st loc "allocated function values require a concrete signature"
  | ResolvedVoid | ResolvedGenericParam _ | ResolvedVecHole | ResolvedMatrixHole
    ->
      error st loc "typed allocation requires a concrete non-void object type"
  | _ -> ()

let check_use st e =
  Option.iter
    (fun used ->
      let aggregate =
        match ty st e with
        | Some (ResolvedNamed _ | ResolvedArray _) -> true
        | _ -> false
      in
      if
        Paths.exists
          (fun moved -> starts moved used || (aggregate && starts used moved))
          st.moved
      then
        error st e.Core.loc
          ("use after move of " ^ used ^ "; reassign it before use"))
    (path e)

let reset st p =
  st.moved <- Paths.filter (fun moved -> not (starts p moved)) st.moved

let is_managed = function Some (ResolvedManaged _) -> true | _ -> false

let is_raw = function
  | Some (ResolvedPointer _ | ResolvedCell _) -> true
  | _ -> false

let rec has_managed_address st (e : Core.expression) =
  match e.value with
  | Core.Field f ->
      is_managed (ty st f.value.target) || has_managed_address st f.value.target
  | Core.Index i ->
      is_managed (ty st i.value.target) || has_managed_address st i.value.target
  | Core.Load inner -> is_managed (ty st inner) || has_managed_address st inner
  | _ -> false

let merge xs = List.concat xs

let rec contains_raw st active = function
  | ResolvedPointer _ | ResolvedCell _ | ResolvedString
  | ResolvedNamed ("cstr", []) ->
      true
  | ResolvedArray (inner, _) -> contains_raw st active inner
  | ResolvedNamed (name, _) as t when not (List.mem name active) ->
      Option.fold ~none:false
        ~some:(List.exists (fun (_, ty) -> contains_raw st (name :: active) ty))
        (lookup_struct_fields st.types dummy_loc t)
  | _ -> false

let lease_result st e ls =
  if Option.fold ~none:false ~some:(contains_raw st []) (ty st e) then ls
  else []

let check_backedge st loc loop =
  if
    Paths.exists
      (fun p ->
        Paths.exists (fun root -> starts root p) loop.outer
        && not (Paths.mem p loop.entry))
      st.moved
  then
    error st loc
      "a handle moved in a loop must be reassigned before the next iteration"

let rec producer st (e : Core.expression) =
  match e.value with
  | Core.Memory
      { value = { op = Allocate _ | Move | Downgrade | Upgrade; _ }; _ }
  | Core.Call _ | Core.ConstructAllocation _ ->
      Option.fold ~none:false ~some:(new_owned st) (ty st e)
  | Core.As a -> producer st a.value.inner
  | Core.Block _ | Core.Match _ | Core.Initializer _ ->
      Option.fold ~none:false ~some:(new_owned st) (ty st e)
  | _ -> false

let borrowed st e =
  if producer st e then
    error st e.Core.loc "bind an owned temporary before borrowing it"

let rec expr st env depth ?(address = false) (e : Core.expression) =
  let visit = expr st env depth in
  if not address then check_use st e;
  (match ty st e with
  | Some (ResolvedNamed _ as t)
    when new_owned st t && lookup_enum_decl st.types e.loc t <> None ->
      error st e.loc "managed enum payloads are not yet supported"
  | _ -> ());
  match e.value with
  | Core.Identifier id ->
      Option.value ~default:[]
        (Option.map (fun b -> b.leases) (String_map.find_opt id.value env))
  | Core.Memory mem -> (
      match mem.value.op with
      | Allocate (mode, _) ->
          Option.iter
            (fun core ->
              Option.iter
                (validate_layout st e.loc mode [])
                (resolve_core_type st.types [] [] core.Core.loc core))
            mem.value.ty;
          Option.iter
            (fun operand ->
              ignore (visit operand);
              (match ty st operand with
              | Some t when inline_list st [] t ->
                  error st operand.loc
                    "list values cannot initialize allocations; clone an \
                     explicit owner"
              | _ -> ());
              Option.iter
                (validate_layout st operand.loc mode [])
                (ty st operand))
            mem.value.operand;
          []
      | Collect -> []
      | EndLease -> []
      | Lease unsafe ->
          (match mem.value.operand with
          | Some e
            when Option.bind (ty st e) Collection_types.list_element <> None ->
              error st e.loc
                "list headers and buffers are opaque; use value operations"
          | _ -> ());
          [ { scope = depth; unsafe } ]
      | Move ->
          Option.iter
            (fun inner ->
              ignore (visit inner);
              if
                (not (is_managed (ty st inner)))
                && Option.bind (ty st inner) Collection_types.owner = None
              then
                error st e.loc "move currently requires a managed handle lvalue";
              match path inner with
              | Some p
                when String_map.mem (List.hd (String.split_on_char '.' p)) env
                ->
                  st.moved <- Paths.add p st.moved
              | _ ->
                  error st e.loc
                    "move requires a local handle or a statically named \
                     field/array element")
            mem.value.operand;
          []
      | Free ->
          Option.iter
            (fun inner ->
              let ls = visit inner in
              if not (is_raw (ty st inner)) then
                error st e.loc
                  "free requires a raw pointer; managed pointers release \
                   automatically";
              if ls <> [] then error st e.loc "a scoped lease cannot be freed")
            mem.value.operand;
          []
      | Downgrade | Upgrade ->
          Option.iter
            (fun inner ->
              ignore (visit inner);
              borrowed st inner)
            mem.value.operand;
          [])
  | Core.ConstructAllocation allocation ->
      if
        allocation.value.kind <> Rc
        && not
             (Option.fold ~none:false ~some:Collection_types.is_opaque
                (resolve_core_type st.types [] [] e.loc allocation.value.ty))
      then error st e.loc "constructor allocation currently requires rc new";
      Option.iter
        (validate_layout st e.loc allocation.value.kind [])
        (resolve_core_type st.types [] [] e.loc allocation.value.ty);
      List.iter
        (fun arg ->
          let leases = visit arg in
          match ty st arg with
          | Some t when inline_list st [] t ->
              error st arg.loc "list cloning requires an owner"
          | _ -> ignore leases)
        allocation.value.args;
      []
  | Core.As cast ->
      let ls = visit cast.value.inner in
      let target = ty st e and source = ty st cast.value.inner in
      (match (source, target) with
      | Some a, Some b
        when (not (equal_resolved_type a b))
             && (Collection_types.owner a <> None
                || Collection_types.owner b <> None
                || a = ResolvedString || b = ResolvedString
                || b = Collection_types.cstr) ->
          error st e.loc "opaque collection/text representations cannot be cast"
      | _ -> ());
      (match (source, target) with
      | Some a, Some b
        when (new_owned st a || new_owned st b) && not (equal_resolved_type a b)
        ->
          error st e.loc "casts cannot erase, forge or change managed ownership"
      | _ -> ());
      if
        ls <> []
        && match target with Some (ResolvedPointer _) -> false | _ -> true
      then
        error st e.loc
          "scoped raw addresses can only be cast to raw pointer types";
      ls
  | Core.Ref inner ->
      (match inner.value with
      | Core.Index i
        when Option.bind (ty st i.value.target) Collection_types.list_element
             <> None
             || Option.bind (ty st i.value.target) Collection_types.text_value
                <> None ->
          error st e.loc
            "collection/text element addresses cannot escape; read a value or \
             use set"
      | _ -> ());
      borrowed st inner;
      let ls = expr st env depth ~address:true inner in
      if has_managed_address st inner && ls = [] then
        error st e.loc "take managed interior addresses inside with";
      (match ty st inner with
      | Some t when new_owned st t ->
          error st e.loc
            "raw addresses of managed handle storage are not supported"
      | _ -> ());
      ls
  | Core.Load inner ->
      if Option.bind (ty st inner) Collection_types.owner <> None then
        error st e.loc
          "opaque collection/text owners cannot be loaded as detached values";
      borrowed st inner;
      lease_result st e (visit inner)
  | Core.Field f ->
      borrowed st f.value.target;
      let ls = expr st env depth ~address:(not f.value.arrow) f.value.target in
      if address then ls else lease_result st e ls
  | Core.Index i ->
      borrowed st i.value.target;
      let ls =
        expr st env depth
          ~address:
            (not
               (resolved_is_pointerish
                  (Option.value ~default:ResolvedVoid (ty st i.value.target))))
          i.value.target
      in
      ignore (visit i.value.index);
      if address then ls else lease_result st e ls
  | Core.Assign w | Core.Mutate w ->
      (match w.value.target.value with
      | Core.Index i
        when Option.bind (ty st i.value.target) Collection_types.list_element
             <> None ->
          error st e.loc
            "list indexing reads values; use set(owner, index, value)"
      | Core.Index i
        when Option.bind (ty st i.value.target) Collection_types.text_value
             <> None ->
          error st e.loc "str and cstr are immutable"
      | _ -> ());
      (match e.value with
      | Core.Mutate _
        when Option.bind (ty st w.value.target) Collection_types.owner <> None
        ->
          error st e.loc "opaque owners cannot be overwritten through :="
      | _ -> ());
      borrowed st w.value.target;
      ignore (expr st env depth ~address:true w.value.target);
      let ls = visit w.value.value in
      (if ls <> [] then
         let local =
           match w.value.target.value with
           | Core.Identifier id -> String_map.find_opt id.value env
           | _ -> None
         in
         if
           not
             (Option.fold ~none:false
                ~some:(fun b -> List.for_all (fun l -> b.depth >= l.scope) ls)
                local)
         then error st e.loc "scoped raw lease escapes through a store");
      Option.iter (reset st) (path w.value.target);
      if ls <> [] then
        error st e.loc
          "reassigning scoped raw aliases is not supported; bind a new local \
           alias";
      []
  | Core.Block b ->
      let _, ls = block st env (depth + 1) b in
      ls
  | Core.Match m ->
      ignore (visit m.value.expr);
      let entry = st.moved in
      let states =
        List.map
          (fun (arm : Core.match_arm) ->
            st.moved <- entry;
            let alive, ls =
              match arm.value.expr.value with
              | Core.Block b -> block st env (depth + 1) b
              | _ -> (true, visit arm.value.expr)
            in
            (alive, st.moved, ls))
          m.value.arms
      in
      let boolean_arm flag =
        List.exists
          (fun (a : Core.match_arm) ->
            match a.value.pattern.value with
            | Core.PatternLiteral { value = Core.Bool b; _ } -> b = flag
            | _ -> false)
          m.value.arms
      in
      let exhaustive =
        List.exists
          (fun (a : Core.match_arm) ->
            a.value.pattern.value = Core.PatternDefault)
          m.value.arms
        || (boolean_arm true && boolean_arm false)
      in
      let base = if exhaustive then Paths.empty else entry in
      st.moved <-
        List.fold_left
          (fun acc (alive, moved, _) ->
            if alive then Paths.union acc moved else acc)
          base states;
      merge (List.map (fun (_, _, ls) -> ls) states)
  | Core.Call c ->
      ignore (visit c.value.target);
      let ls =
        List.concat_map
          (fun arg ->
            let ls = visit arg in
            if
              ls <> []
              &&
              match c.value.target.value with
              | Core.Identifier id -> List.mem id.value [ "append"; "set" ]
              | _ -> false
            then
              error st arg.loc
                "collection stores cannot retain a scoped raw text lease";
            if List.exists (fun l -> not l.unsafe) ls then
              error st arg.loc
                "passing a scoped raw lease requires unsafe with; the callee \
                 must not retain it";
            ls)
          c.value.params
      in
      lease_result st e ls
  | Core.Binary b ->
      if
        List.mem b.value.op [ Core.Add; Core.Subtract ]
        && (Option.bind (ty st b.value.left) Collection_types.owner <> None
           || Option.bind (ty st b.value.right) Collection_types.owner <> None)
      then
        error st e.loc
          "collection/text owners do not support pointer arithmetic";
      borrowed st b.value.left;
      borrowed st b.value.right;
      let ls = visit b.value.left @ visit b.value.right in
      (if is_managed (ty st b.value.left) || is_managed (ty st b.value.right)
       then
         match b.value.op with
         | Core.IsEqual | Core.NotEqual -> ()
         | _ ->
             error st e.loc
               "managed handles do not support pointer arithmetic or ordering");
      lease_result st e ls
  | Core.Initializer i -> merge (List.map visit i.value.exprs)
  | Core.Literal l -> (
      match l.value with
      | Core.Enum en -> merge (List.map visit en.value.wrapped)
      | Core.Vector v ->
          ignore (List.map visit v.value.elements);
          []
      | Core.Matrix m ->
          ignore (List.map visit m.value.rows);
          []
      | _ -> [])
  | Core.Unary u ->
      borrowed st u.value.inner;
      ignore (visit u.value.inner);
      []
  | Core.ToBool inner | Core.Fill inner ->
      borrowed st inner;
      ignore (visit inner);
      []
  | Core.SizeExpr _ | Core.SizeType _ | Core.Nil | Core.Zero -> []

and run_defers st count =
  List.iter
    (List.iter (fun (e, env, depth) -> ignore (expr st env depth e)))
    (List.filteri (fun i _ -> i < count) st.defers)

and block st env depth (b : Core.block) =
  st.defers <- [] :: st.defers;
  let env = ref env and alive = ref true in
  List.iter
    (fun s ->
      if !alive then (
        let next, remains = stmt st !env depth s in
        env := next;
        alive := remains))
    b.value.statements;
  let ls =
    if !alive then
      Option.fold ~none:[] ~some:(expr st !env depth) b.value.result
    else []
  in
  if !alive then run_defers st 1;
  st.defers <- List.tl st.defers;
  if List.exists (fun l -> l.scope >= depth) ls then
    error st b.loc "scoped raw lease escapes as a block result";
  (!alive, ls)

and stmt st env depth (s : Core.statement) =
  match s.value with
  | Core.Let b ->
      let ls = expr st env depth b.value.init_expr in
      (match ty st b.value.init_expr with
      | Some t when inline_list st [] t ->
          error st b.loc
            "list values require explicit new owners; bare list values are not \
             supported"
      | _ -> ());
      let managed =
        Option.fold ~none:false ~some:(new_owned st) (ty st b.value.init_expr)
      in
      if
        (managed
        || Option.fold ~none:false
             ~some:(fun old -> old.managed)
             (String_map.find_opt b.value.name.value env))
        && String_map.mem b.value.name.value env
      then error st b.loc "shadowing managed bindings is not yet supported";
      (match ty st b.value.init_expr with
      | Some (ResolvedPointer inner) when new_owned st inner && ls = [] ->
          error st b.loc
            "raw pointers to managed layouts require a scoped lease"
      | _ -> ());
      reset st b.value.name.value;
      ( String_map.add b.value.name.value { depth; leases = ls; managed } env,
        true )
  | Core.Expression e ->
      (match e.value with
      | (Core.Block _ | Core.Match _ | Core.As _ | Core.Initializer _)
        when producer st e ->
          error st e.loc
            "bind or transfer managed block/aggregate results explicitly"
      | _ -> ());
      ignore (expr st env depth e);
      (env, true)
  | Core.Return e ->
      Option.iter
        (fun e ->
          if expr st env depth e <> [] then
            error st e.loc "scoped raw lease escapes through return")
        e;
      run_defers st (List.length st.defers);
      (env, false)
  | Core.Defer e ->
      let saved = st.moved in
      ignore (expr st env depth e);
      st.moved <- saved;
      (match st.defers with
      | frame :: rest -> st.defers <- ((e, env, depth) :: frame) :: rest
      | [] -> ());
      (env, true)
  | Core.CompileAssert _ -> (env, true)
  | Core.Break ->
      (match st.loops with
      | l :: _ ->
          run_defers st (List.length st.defers - l.defer_depth);
          l.breaks <- st.moved :: l.breaks
      | [] -> ());
      (env, false)
  | Core.Continue ->
      (match st.loops with
      | l :: _ ->
          run_defers st (List.length st.defers - l.defer_depth);
          check_backedge st s.loc l
      | [] -> ());
      (env, false)
  | Core.Loop l ->
      let loop_env =
        List.fold_left
          (fun env s -> fst (stmt st env (depth + 1) s))
          env l.value.init
      in
      ignore (expr st loop_env (depth + 1) l.value.cond);
      let loop =
        {
          outer =
            String_map.fold
              (fun name _ acc -> Paths.add name acc)
              env Paths.empty;
          entry = st.moved;
          breaks = [];
          defer_depth = List.length st.defers;
        }
      in
      st.loops <- loop :: st.loops;
      let alive, _ = block st loop_env (depth + 2) l.value.body in
      if alive then (
        List.iter
          (fun s -> ignore (stmt st loop_env (depth + 1) s))
          l.value.step;
        check_backedge st s.loc loop);
      st.moved <- List.fold_left Paths.union loop.entry loop.breaks;
      st.loops <- List.tl st.loops;
      (env, true)

let run typed =
  let st =
    {
      typed;
      types = type_env_of_program typed.program.program;
      moved = Paths.empty;
      diagnostics = [];
      loops = [];
      defers = [];
    }
  in
  let signature (fn : Core.function_decl) foreign =
    let params =
      List.map
        (fun (p : Core.param) -> (p.loc, p.value.ty))
        fn.value.params.value.params
    in
    List.iter
      (fun (loc, core) ->
        Option.iter
          (fun t ->
            if inline_list st [] t then
              error st loc "list values require explicit owner pointers";
            if foreign && Collection_types.owner t <> None then
              error st loc
                "foreign signatures cannot expose opaque collection/text \
                 owners; use cstr bytes or explicit value operations";
            if foreign && t = ResolvedString then
              error st loc
                "foreign text signatures require cstr byte values, not native \
                 UTF-32 str";
            if foreign && new_owned st t then
              error st loc
                "foreign managed signatures are not supported; use unsafe with \
                 and raw parameters")
          (resolve_core_type st.types [] [] loc core))
      (params
      @ Option.to_list (Option.map (fun t -> (fn.loc, t)) fn.value.return_type)
      );
    match fn.value.definition with
    | None -> ()
    | Some body ->
        st.moved <- Paths.empty;
        let env =
          List.fold_left
            (fun env (p : Core.param) ->
              String_map.add p.value.name.value
                {
                  depth = 0;
                  leases = [];
                  managed =
                    Option.fold ~none:false ~some:(new_owned st)
                      (resolve_core_type st.types [] [] p.loc p.value.ty);
                }
                env)
            String_map.empty fn.value.params.value.params
        in
        ignore (block st env 1 body)
  in
  List.iter
    (fun (decl : Core.top_decl) ->
      match decl.value with
      | Core.FDecl fn ->
          signature fn (fn.value.definition = None && fn.value.intrinsic = None)
      | Core.Foreign f -> List.iter (fun fn -> signature fn true) f.value.decls
      | Core.VDecl v ->
          Option.iter
            (fun t ->
              if inline_list st [] t then
                error st v.loc "list values require explicit owner pointers";
              if new_owned st t then
                error st v.loc "managed globals are not yet supported")
            (resolve_core_type st.types [] [] v.loc v.value.ty)
      | Core.TDecl t -> (
          match t.value.data with
          | Core.TypeDeclStruct fields ->
              List.iter
                (fun (field : Core.struct_field) ->
                  Option.iter
                    (fun t ->
                      if inline_list st [] t then
                        error st field.loc
                          "inline list fields require explicit owner pointers")
                    (resolve_core_type st.types [] [] field.loc field.value.ty))
                fields.value.fields
          | Core.TypeDeclEnum en ->
              List.iter
                (fun (v : Core.enum_variant) ->
                  List.iter
                    (fun core ->
                      Option.iter
                        (fun t ->
                          if new_owned st t then
                            error st v.loc
                              "managed enum payloads are not yet supported")
                        (resolve_core_type st.types [] [] v.loc core))
                    v.value.inner_tys)
                en.value.variants
          | _ -> ())
      | Core.Import _ | Core.CImport _ -> ())
    typed.program.program.value.decls;
  List.rev st.diagnostics
