open Analysis_types
open Haven_token.Token

let cstr = ResolvedNamed ("cstr", [])

let is_text = function
  | ResolvedString | ResolvedNamed ("cstr", []) -> true
  | _ -> false

let is_opaque = function
  | ResolvedNamed ("list", [ _ ]) -> true
  | t -> is_text t

let owner = function
  | ResolvedManaged (((Gc | Rc) as kind), inner) when is_opaque inner ->
      Some (kind, inner)
  | ResolvedPointer inner when is_opaque inner -> Some (Manual, inner)
  | _ -> None

let list_element = function
  | ResolvedManaged ((Gc | Rc), ResolvedNamed ("list", [ inner ]))
  | ResolvedPointer (ResolvedNamed ("list", [ inner ])) ->
      Some inner
  | _ -> None

let text_value = function
  | t when is_text t -> Some t
  | (ResolvedManaged ((Gc | Rc), t) | ResolvedPointer t) when is_text t ->
      Some t
  | _ -> None

let builtin_names = [ "append"; "reserve"; "length"; "set"; "get_or" ]
let is_builtin name = List.mem name builtin_names

let conversion name =
  let names =
    [
      ("str_from_utf8", Manual, false, 1);
      ("str_to_utf8", Manual, false, 2);
      ("rc_str_from_utf8", Rc, false, 1);
      ("gc_str_from_utf8", Gc, false, 1);
      ("rc_str_to_utf8", Rc, false, 2);
      ("gc_str_to_utf8", Gc, false, 2);
      ("str_from_utf8_or_abort", Manual, true, 1);
      ("str_to_utf8_or_abort", Manual, true, 2);
      ("rc_str_from_utf8_or_abort", Rc, true, 1);
      ("gc_str_from_utf8_or_abort", Gc, true, 1);
      ("rc_str_to_utf8_or_abort", Rc, true, 2);
      ("gc_str_to_utf8_or_abort", Gc, true, 2);
    ]
  in
  List.find_map
    (fun (n, k, a, e) -> if n = name then Some (k, a, e) else None)
    names

let is_builtin name = is_builtin name || conversion name <> None
