open Analysis_types
module Cst = Haven_cst.Cst
module Parser = Haven_parser.Parser
module Yojson = Yojson.Basic

(* TODO: replace the clang CLI bridge with a proper libclang integration once the
   OCaml toolchain situation is less hostile. Keeping this logic in one module
   should make that swap straightforward. *)

type command_result = {
  status : Unix.process_status;
  stdout : string;
  stderr : string;
}

type target_info = {
  char_bits : int;
  short_bits : int;
  int_bits : int;
  long_bits : int;
  long_long_bits : int;
  pointer_bits : int;
  char_unsigned : bool;
  apple_arm64 : bool;
  long_double_is_f64 : bool;
  predefined_macro_names : string list;
}

type c_type =
  | CVoid
  | CInt of Haven_token.Token.signedness * int
  | CFloat
  | CDouble
  | CUnsupported of string
  | CString
  | CPointer of c_type
  | CArray of c_type * int
  | CFunction of c_type list * c_type * bool
  | CNamed of string

type c_decl =
  | CTypeForward of string
  | CTypeStruct of string * (string * c_type) list
  | CTypeAlias of string * c_type
  | CFunctionDecl of {
      name : string;
      params : (string * c_type) list;
      return_type : c_type;
      vararg : bool;
    }
  | CVarDecl of { name : string; ty : c_type; is_const : bool }
  | CConstDecl of { name : string; ty : c_type; value : string }
  | CStaticConstDecl of { name : string; ty : c_type; value : string }

type result = { decls : Cst.top_decl list; diagnostics : diagnostic list }

let target_info_cache : target_info option ref = ref None

let read_file path =
  let ch = open_in path in
  Fun.protect
    ~finally:(fun () -> close_in_noerr ch)
    (fun () ->
      let len = in_channel_length ch in
      really_input_string ch len)

let write_file path contents =
  let ch = open_out path in
  Fun.protect
    ~finally:(fun () -> close_out_noerr ch)
    (fun () -> output_string ch contents)

let rec waitpid_nointr pid =
  try Unix.waitpid [] pid
  with Unix.Unix_error (Unix.EINTR, "waitpid", _) -> waitpid_nointr pid

let run_command_capture ?stdin ~prog ~args () =
  let stdout_path = Filename.temp_file "haven-cimport-stdout" ".txt" in
  let stderr_path = Filename.temp_file "haven-cimport-stderr" ".txt" in
  let stdin_path =
    match stdin with
    | Some contents ->
        let path = Filename.temp_file "haven-cimport-stdin" ".txt" in
        write_file path contents;
        Some path
    | None -> None
  in
  let stdin_fd =
    match stdin_path with
    | Some path -> Unix.openfile path [ Unix.O_RDONLY ] 0
    | None -> Unix.stdin
  in
  let stdout_fd =
    Unix.openfile stdout_path
      [ Unix.O_WRONLY; Unix.O_CREAT; Unix.O_TRUNC ]
      0o600
  in
  let stderr_fd =
    Unix.openfile stderr_path
      [ Unix.O_WRONLY; Unix.O_CREAT; Unix.O_TRUNC ]
      0o600
  in
  let argv = Array.of_list (prog :: args) in
  let pid =
    Unix.create_process_env prog argv (Unix.environment ()) stdin_fd stdout_fd
      stderr_fd
  in
  if stdin_fd <> Unix.stdin then Unix.close stdin_fd;
  Unix.close stdout_fd;
  Unix.close stderr_fd;
  let _, status = waitpid_nointr pid in
  let stdout = read_file stdout_path in
  let stderr = read_file stderr_path in
  Sys.remove stdout_path;
  Sys.remove stderr_path;
  Option.iter Sys.remove stdin_path;
  { status; stdout; stderr }

let starts_with ~prefix text =
  let prefix_len = String.length prefix in
  String.length text >= prefix_len
  && String.equal prefix (String.sub text 0 prefix_len)

let ends_with ~suffix text =
  let suffix_len = String.length suffix in
  let len = String.length text in
  len >= suffix_len
  && String.equal suffix (String.sub text (len - suffix_len) suffix_len)

let trim = String.trim

let starts_with_at text ~index ~prefix =
  let prefix_len = String.length prefix in
  index + prefix_len <= String.length text
  && String.equal prefix (String.sub text index prefix_len)

let contains_substring text needle =
  let needle_len = String.length needle in
  let len = String.length text in
  if needle_len = 0 then true
  else
    let rec loop index =
      index + needle_len <= len
      && (String.equal needle (String.sub text index needle_len)
         || loop (index + 1))
    in
    loop 0

let skip_spaces text index =
  let len = String.length text in
  let rec loop index =
    if index < len then
      match text.[index] with
      | ' ' | '\t' | '\n' | '\r' -> loop (index + 1)
      | _ -> index
    else index
  in
  loop index

let skip_balanced text index =
  let len = String.length text in
  if index >= len || text.[index] <> '(' then index
  else
    let rec loop index depth =
      if index >= len then len
      else
        match text.[index] with
        | '(' -> loop (index + 1) (depth + 1)
        | ')' -> if depth = 1 then index + 1 else loop (index + 1) (depth - 1)
        | _ -> loop (index + 1) depth
    in
    loop index 0

let c_identifier_char = function
  | 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' -> true
  | _ -> false

let remove_gnu_attributes text =
  let prefixes = [ "__attribute__"; "__attribute" ] in
  let len = String.length text in
  let buffer = Buffer.create len in
  let rec loop index =
    if index >= len then ()
    else
      match
        List.find_opt
          (fun prefix ->
            (index = 0 || not (c_identifier_char text.[index - 1]))
            && starts_with_at text ~index ~prefix
            &&
            let after = skip_spaces text (index + String.length prefix) in
            after < len && text.[after] = '(')
          prefixes
      with
      | Some prefix ->
          let after_prefix = index + String.length prefix |> skip_spaces text in
          let after_attr =
            if after_prefix < len && text.[after_prefix] = '(' then
              skip_balanced text after_prefix
            else after_prefix
          in
          loop after_attr
      | None ->
          Buffer.add_char buffer text.[index];
          loop (index + 1)
  in
  loop 0;
  Buffer.contents buffer

let split_lines text =
  if String.equal text "" then [] else String.split_on_char '\n' text

let remove_prefix prefix text =
  if starts_with ~prefix text then
    String.sub text (String.length prefix)
      (String.length text - String.length prefix)
  else text

let strip_tag_prefix text =
  text |> remove_prefix "struct " |> fun text ->
  remove_prefix "union " text |> fun text -> remove_prefix "enum " text |> trim

let should_skip_exported_name name =
  String.equal name "" || starts_with ~prefix:"__" name

let is_valid_identifier = Parser.is_identifier

let add_diagnostic diagnostics_rev loc message =
  diagnostics_rev :=
    { category = Import; level = Error; loc; message } :: !diagnostics_rev

let get_macro_define name lines =
  let prefix = Printf.sprintf "#define %s " name in
  let rec loop = function
    | [] -> None
    | line :: rest ->
        if starts_with ~prefix line then
          Some
            (String.trim
               (String.sub line (String.length prefix)
                  (String.length line - String.length prefix)))
        else loop rest
  in
  loop lines

let macro_definitions text =
  split_lines text
  |> List.filter_map (fun line ->
      if not (starts_with ~prefix:"#define " line) then None
      else
        let definition = remove_prefix "#define " line in
        let len = String.length definition in
        let rec name_end index =
          if index < len && c_identifier_char definition.[index] then
            name_end (index + 1)
          else index
        in
        let finish = name_end 0 in
        let name = String.sub definition 0 finish in
        if finish = 0 then None
        else if finish < len && definition.[finish] = '(' then
          Option.bind (String.index_from_opt definition finish ')')
            (fun close ->
              let params =
                String.sub definition (finish + 1) (close - finish - 1) |> trim
              in
              let params =
                if params = "" then []
                else String.split_on_char ',' params |> List.map trim
              in
              if
                List.exists
                  (fun param ->
                    param = "" || not (String.for_all c_identifier_char param))
                  params
              then None
              else
                Some
                  ( name,
                    ( Some params,
                      String.sub definition (close + 1) (len - close - 1)
                      |> trim ) ))
        else
          Some
            (name, (None, String.sub definition finish (len - finish) |> trim)))

let load_target_info () =
  match !target_info_cache with
  | Some info -> Ok info
  | None -> (
      let result =
        run_command_capture ~prog:"clang"
          ~args:[ "-dM"; "-E"; "-x"; "c"; "/dev/null" ]
          ()
      in
      match result.status with
      | Unix.WEXITED 0 ->
          let lines = split_lines result.stdout in
          let find_int name =
            match get_macro_define name lines with
            | Some value -> int_of_string value
            | None -> failwith ("missing clang macro " ^ name)
          in
          let apple_arm64 =
            Option.is_some (get_macro_define "__APPLE__" lines)
            && (Option.is_some (get_macro_define "__aarch64__" lines)
               || Option.is_some (get_macro_define "__arm64__" lines))
          in
          (* Only this target's long double ABI has been validated. Equal size
             alone would not prove its precision, range, or record alignment. *)
          let long_double_is_f64 =
            apple_arm64
            &&
            let probe =
              run_command_capture ~prog:"clang"
                ~args:[ "-fsyntax-only"; "-x"; "c"; "-" ]
                ~stdin:
                  {|_Static_assert(sizeof(double) == 8 && sizeof(long double) == 8,
                                   "binary64 size");
_Static_assert(_Alignof(double) == 8 && _Alignof(long double) == 8,
               "binary64 alignment");
_Static_assert(__FLT_RADIX__ == 2 && __DBL_MANT_DIG__ == 53 &&
               __LDBL_MANT_DIG__ == 53 && __DBL_MIN_EXP__ == -1021 &&
               __LDBL_MIN_EXP__ == -1021 && __DBL_MAX_EXP__ == 1024 &&
               __LDBL_MAX_EXP__ == 1024, "binary64 precision and range");
|}
                ()
            in
            probe.status = Unix.WEXITED 0
          in
          let info =
            {
              char_bits = find_int "__CHAR_BIT__";
              short_bits = find_int "__SIZEOF_SHORT__" * 8;
              int_bits = find_int "__SIZEOF_INT__" * 8;
              long_bits = find_int "__SIZEOF_LONG__" * 8;
              long_long_bits = find_int "__SIZEOF_LONG_LONG__" * 8;
              pointer_bits = find_int "__SIZEOF_POINTER__" * 8;
              apple_arm64;
              long_double_is_f64;
              char_unsigned =
                Option.is_some (get_macro_define "__CHAR_UNSIGNED__" lines);
              predefined_macro_names =
                List.map fst (macro_definitions result.stdout);
            }
          in
          target_info_cache := Some info;
          Ok info
      | Unix.WEXITED code ->
          Error
            (Printf.sprintf "clang macro query failed with exit code %d\n%s"
               code result.stderr)
      | Unix.WSIGNALED signal ->
          Error
            (Printf.sprintf "clang macro query terminated by signal %d" signal)
      | Unix.WSTOPPED signal ->
          Error (Printf.sprintf "clang macro query stopped by signal %d" signal)
      )

let yojson_member_opt name (json : Yojson.t) =
  match json with `Assoc fields -> List.assoc_opt name fields | _ -> None

let yojson_string_opt name json =
  match yojson_member_opt name json with
  | Some (`String value) -> Some value
  | _ -> None

let yojson_bool name json =
  match yojson_member_opt name json with
  | Some (`Bool value) -> value
  | _ -> false

let yojson_list name json =
  match yojson_member_opt name json with Some (`List items) -> items | _ -> []

let loc_file json =
  match yojson_member_opt "loc" json with
  | Some loc -> (
      match yojson_string_opt "file" loc with
      | Some _ as file -> file
      | None -> (
          match yojson_member_opt "range" json with
          | Some range -> (
              match yojson_member_opt "begin" range with
              | Some begin_loc -> yojson_string_opt "file" begin_loc
              | None -> None)
          | None -> None))
  | None -> None

let node_kind json = Option.value ~default:"" (yojson_string_opt "kind" json)
let node_name json = Option.value ~default:"" (yojson_string_opt "name" json)
let node_id json = Option.value ~default:"" (yojson_string_opt "id" json)

let qual_type json =
  match yojson_member_opt "type" json with
  | Some ty -> yojson_string_opt "qualType" ty
  | None -> None

let split_top_level text ~on_char =
  let len = String.length text in
  let rec loop index paren_depth bracket_depth current acc =
    if index >= len then
      let part = String.sub text current (len - current) |> trim in
      List.rev (if String.equal part "" then acc else part :: acc)
    else
      let ch = text.[index] in
      let paren_depth, bracket_depth =
        match ch with
        | '(' -> (paren_depth + 1, bracket_depth)
        | ')' -> (paren_depth - 1, bracket_depth)
        | '[' -> (paren_depth, bracket_depth + 1)
        | ']' -> (paren_depth, bracket_depth - 1)
        | _ -> (paren_depth, bracket_depth)
      in
      if ch = on_char && paren_depth = 0 && bracket_depth = 0 then
        let part = String.sub text current (index - current) |> trim in
        loop (index + 1) paren_depth bracket_depth (index + 1)
          (if String.equal part "" then acc else part :: acc)
      else loop (index + 1) paren_depth bracket_depth current acc
  in
  loop 0 0 0 0 []

let find_matching_left text right_index left_char right_char =
  let rec loop index depth =
    if index < 0 then None
    else
      let ch = text.[index] in
      if ch = right_char then loop (index - 1) (depth + 1)
      else if ch = left_char then
        if depth = 0 then Some index else loop (index - 1) (depth - 1)
      else loop (index - 1) depth
  in
  loop (right_index - 1) 0

let split_array_suffix text =
  let text = trim text in
  let len = String.length text in
  if len = 0 || text.[len - 1] <> ']' then None
  else
    match find_matching_left text (len - 1) '[' ']' with
    | None -> None
    | Some left ->
        let before = String.sub text 0 left |> trim in
        let size = String.sub text (left + 1) (len - left - 2) |> trim in
        Some (before, size)

let split_call_suffix text =
  let text = trim text in
  let len = String.length text in
  if len = 0 || text.[len - 1] <> ')' then None
  else
    match find_matching_left text (len - 1) '(' ')' with
    | None -> None
    | Some left ->
        let before = String.sub text 0 left |> trim in
        let inside = String.sub text (left + 1) (len - left - 2) |> trim in
        Some (before, inside)

let remove_qualifiers text =
  let text = remove_gnu_attributes text in
  let qualifiers =
    [
      "const";
      "__const";
      "__const__";
      "volatile";
      "__volatile";
      "__volatile__";
      "restrict";
      "__restrict";
      "__restrict__";
      "_Nonnull";
      "_Nullable";
      "_Noreturn";
      "noreturn";
    ]
  in
  let buffer = Buffer.create (String.length text) in
  let rec token_end index =
    if index < String.length text && c_identifier_char text.[index] then
      token_end (index + 1)
    else index
  in
  let rec loop index =
    if index < String.length text then
      if c_identifier_char text.[index] then (
        let finish = token_end index in
        let token = String.sub text index (finish - index) in
        if not (List.mem token qualifiers) then Buffer.add_string buffer token;
        loop finish)
      else (
        Buffer.add_char buffer text.[index];
        loop (index + 1))
  in
  loop 0;
  Buffer.contents buffer |> String.split_on_char ' '
  |> List.filter (fun token -> not (String.equal token ""))
  |> String.concat " "

let has_unsupported_c_syntax text =
  String.contains text '^'
  || contains_substring text "__bsearch_noescape"
  || contains_substring text "noescape"
  || List.exists (contains_substring text)
       [
         "vector_size";
         "ext_vector_type";
         "neon_vector_type";
         "neon_polyvector_type";
         "swiftcall";
         "preserve_most";
         "preserve_all";
         "preserve_none";
         "swiftasynccall";
         "ms_abi";
         "sysv_abi";
         "vectorcall";
         "fastcall";
         "stdcall";
         "regcall";
         "aarch64_vector_pcs";
         "aarch64_sve_pcs";
       ]

let rec object_has_qualifier ?(seen = []) node_by_id qualifier json =
  let text =
    match yojson_member_opt "type" json with
    | Some ty -> (
        match yojson_string_opt "desugaredQualType" ty with
        | Some text -> text
        | None -> Option.value ~default:"" (yojson_string_opt "qualType" ty))
    | None -> ""
  in
  let text = remove_gnu_attributes text in
  (* A callback's return and parameter qualifiers do not qualify its pointer.
     Arrays inherit their element qualification; an ordinary pointer only
     inherits qualifiers after its outermost '*'. *)
  let text =
    match split_call_suffix text with
    | Some (before, _) when ends_with ~suffix:"(*)" (remove_qualifiers before)
      ->
        before
    | _ -> text
  in
  let qualifiers =
    match String.rindex_opt text '*' with
    | Some index -> String.sub text (index + 1) (String.length text - index - 1)
    | None -> text
  in
  qualifiers
  |> String.map (fun ch -> if c_identifier_char ch then ch else ' ')
  |> String.split_on_char ' ' |> List.mem qualifier
  || (not (String.contains text '*'))
     &&
     let base =
       match String.index_opt text '[' with
       | Some index -> String.sub text 0 index
       | None -> text
     in
     let base = trim (remove_qualifiers base) in
     Hashtbl.fold
       (fun _ node found ->
         found
         || node_kind node = "TypedefDecl"
            && node_name node = base
            && (not (List.mem base seen))
            && object_has_qualifier ~seen:(base :: seen) node_by_id qualifier
                 node)
       node_by_id false

let rec parse_c_type target_info text =
  let text = text |> remove_qualifiers |> trim in
  if String.equal text "" then failwith "empty C type"
  else
    match split_array_suffix text with
    | Some (before, _) when not (String.equal before "") ->
        let rec dimensions text sizes =
          match split_array_suffix text with
          | Some (before, size) when not (String.equal before "") ->
              dimensions before (size :: sizes)
          | _ -> (text, sizes)
        in
        let base, sizes = dimensions text [] in
        let inner, pointers =
          match split_call_suffix base with
          | Some (before, stars)
            when stars <> ""
                 && String.for_all (fun ch -> ch = '*' || ch = ' ') stars ->
              if List.mem "" sizes then failwith "pointer to incomplete C array";
              ( parse_c_type target_info before,
                String.fold_left
                  (fun count ch -> if ch = '*' then count + 1 else count)
                  0 stars )
          | _ -> (parse_c_type target_info base, 0)
        in
        (* C's leftmost dimension is outermost; Haven's type suffixes build
           arrays from the inside out. Grouped pointers wrap the whole array,
           unlike the element pointers in double *[3]. *)
        let array =
          List.fold_right
            (fun size inner ->
              if String.equal size "" then CPointer inner
              else CArray (inner, int_of_string size))
            sizes inner
        in
        let rec wrap count ty =
          if count = 0 then ty else wrap (count - 1) (CPointer ty)
        in
        wrap pointers array
    | _ -> (
        match split_call_suffix text with
        | Some (before, args_text) ->
            let before = trim before in
            if ends_with ~suffix:"(*)" before then
              let ret_text =
                String.sub before 0 (String.length before - String.length "(*)")
                |> trim
              in
              let ret = parse_c_type target_info ret_text in
              let params, vararg = parse_param_types target_info args_text in
              CFunction (params, ret, vararg)
            else if not (String.equal before "") then
              let ret = parse_c_type target_info before in
              let params, vararg = parse_param_types target_info args_text in
              CFunction (params, ret, vararg)
            else parse_base_type target_info text
        | None ->
            let len = String.length text in
            if text.[len - 1] = '*' then
              let pointee = String.sub text 0 (len - 1) |> trim in
              if String.equal pointee "char" then CString
              else CPointer (parse_c_type target_info pointee)
            else parse_base_type target_info text)

and parse_param_types target_info args_text =
  let args_text = trim args_text in
  if String.equal args_text "" || String.equal args_text "void" then ([], false)
  else
    let items = split_top_level args_text ~on_char:',' in
    let rec loop params vararg = function
      | [] -> (List.rev params, vararg)
      | item :: rest ->
          let item = trim item in
          if String.equal item "..." then loop params true rest
          else loop (parse_c_type target_info item :: params) vararg rest
    in
    loop [] false items

and parse_base_type target_info text =
  let text = strip_tag_prefix text in
  match text with
  | "void" -> CVoid
  | "_Bool" | "bool" -> CInt (Haven_token.Token.Unsigned, 1)
  | "__builtin_va_list" | "__builtin_ms_va_list" -> CPointer CVoid
  | "float" -> CFloat
  | "double" -> CDouble
  | "long double" when target_info.long_double_is_f64 -> CDouble
  | "long double" -> CUnsupported text
  | "char" ->
      CInt
        ( (if target_info.char_unsigned then Haven_token.Token.Unsigned
           else Haven_token.Token.Signed),
          target_info.char_bits )
  | "signed char" -> CInt (Haven_token.Token.Signed, target_info.char_bits)
  | "unsigned char" -> CInt (Haven_token.Token.Unsigned, target_info.char_bits)
  | "short" | "short int" | "signed short" | "signed short int" ->
      CInt (Haven_token.Token.Signed, target_info.short_bits)
  | "unsigned short" | "unsigned short int" ->
      CInt (Haven_token.Token.Unsigned, target_info.short_bits)
  | "int" | "signed" | "signed int" ->
      CInt (Haven_token.Token.Signed, target_info.int_bits)
  | "unsigned" | "unsigned int" ->
      CInt (Haven_token.Token.Unsigned, target_info.int_bits)
  | "long" | "long int" | "signed long" | "signed long int" ->
      CInt (Haven_token.Token.Signed, target_info.long_bits)
  | "unsigned long" | "unsigned long int" ->
      CInt (Haven_token.Token.Unsigned, target_info.long_bits)
  | "long long" | "long long int" | "signed long long" | "signed long long int"
    ->
      CInt (Haven_token.Token.Signed, target_info.long_long_bits)
  | "unsigned long long" | "unsigned long long int" ->
      CInt (Haven_token.Token.Unsigned, target_info.long_long_bits)
  | other -> CNamed other

let rec c_type_to_haven = function
  | CVoid -> "void"
  | CInt (signedness, bits) ->
      Printf.sprintf "%c%d"
        (match signedness with
        | Haven_token.Token.Signed -> 'i'
        | Haven_token.Token.Unsigned -> 'u')
        bits
  | CFloat -> "float"
  | CDouble -> "f64"
  | CUnsupported name -> failwith ("unsupported C type: " ^ name)
  | CString -> "cstr"
  | CPointer CString -> "cstr[1]*"
  | CPointer inner -> Printf.sprintf "%s*" (c_type_to_haven inner)
  | CArray (inner, count) ->
      Printf.sprintf "%s[%d]" (c_type_to_haven inner) count
  | CFunction (params, ret, true) ->
      Printf.sprintf "VAFunction<(%s) -> %s>"
        (String.concat ", " (List.map c_type_to_haven params))
        (c_type_to_haven ret)
  | CFunction (params, ret, false) ->
      Printf.sprintf "Function<(%s) -> %s>"
        (String.concat ", " (List.map c_type_to_haven params))
        (c_type_to_haven ret)
  | CNamed name -> name

let rec is_renderable_type = function
  | CVoid | CInt _ | CFloat | CDouble | CString | CNamed _ -> true
  | CUnsupported _ -> false
  | CPointer inner -> is_renderable_type inner
  | CArray (inner, _) -> is_renderable_type inner
  | CFunction (params, ret, _) ->
      is_renderable_type ret && List.for_all is_renderable_type params

let rec collect_named_types acc = function
  | CVoid | CInt _ | CFloat | CDouble | CString | CUnsupported _ -> acc
  | CPointer inner -> collect_named_types acc inner
  | CArray (inner, _) -> collect_named_types acc inner
  | CFunction (params, ret, _) ->
      List.fold_left collect_named_types (collect_named_types acc ret) params
  | CNamed name -> name :: acc

let decl_defined_names = function
  | CTypeForward name | CTypeStruct (name, _) | CTypeAlias (name, _) -> [ name ]
  | CFunctionDecl _ | CVarDecl _ | CConstDecl _ | CStaticConstDecl _ -> []

let decl_value_defined_names = function
  | CTypeStruct (name, _) | CTypeAlias (name, _) -> [ name ]
  | CTypeForward _ | CFunctionDecl _ | CVarDecl _ | CConstDecl _
  | CStaticConstDecl _ ->
      []

let decl_referenced_names = function
  | CTypeForward _ -> []
  | CTypeStruct (_, fields) ->
      List.fold_left (fun acc (_, ty) -> collect_named_types acc ty) [] fields
  | CTypeAlias (_, ty) -> collect_named_types [] ty
  | CFunctionDecl { params; return_type; _ } ->
      List.fold_left
        (fun acc (_, ty) -> collect_named_types acc ty)
        (collect_named_types [] return_type)
        params
  | CVarDecl { ty; _ } -> collect_named_types [] ty
  | CConstDecl { ty; _ } | CStaticConstDecl { ty; _ } ->
      collect_named_types [] ty

let rec collect_value_named_types acc ?(behind_pointer = false) = function
  | CVoid | CInt _ | CFloat | CDouble | CString | CUnsupported _ -> acc
  | CPointer inner -> collect_value_named_types acc ~behind_pointer:true inner
  | CArray (inner, _) -> collect_value_named_types acc ~behind_pointer inner
  | CFunction (params, ret, _) ->
      List.fold_left
        (fun acc ty -> collect_value_named_types acc ~behind_pointer ty)
        (collect_value_named_types acc ~behind_pointer ret)
        params
  | CNamed name -> if behind_pointer then acc else name :: acc

let decl_value_referenced_names = function
  | CTypeForward _ -> []
  | CTypeStruct (_, fields) ->
      List.fold_left
        (fun acc (_, ty) -> collect_value_named_types acc ty)
        [] fields
  | CTypeAlias (_, ty) -> collect_value_named_types [] ty
  | CFunctionDecl { params; return_type; _ } ->
      List.fold_left
        (fun acc (_, ty) -> collect_value_named_types acc ty)
        (collect_value_named_types [] return_type)
        params
  | CVarDecl { ty; _ } -> collect_value_named_types [] ty
  | CConstDecl { ty; _ } | CStaticConstDecl { ty; _ } ->
      collect_value_named_types [] ty

let escape_string text =
  let buf = Buffer.create (String.length text) in
  String.iter
    (function
      | '\\' -> Buffer.add_string buf "\\\\"
      | '"' -> Buffer.add_string buf "\\\""
      | '\n' -> Buffer.add_string buf "\\n"
      | '\r' -> Buffer.add_string buf "\\r"
      | '\t' -> Buffer.add_string buf "\\t"
      | ch -> Buffer.add_char buf ch)
    text;
  Buffer.contents buf

let render_decl = function
  | CTypeForward name -> Printf.sprintf "type %s;" name
  | CTypeStruct (name, fields) ->
      let rendered_fields =
        fields
        |> List.map (fun (field_name, ty) ->
            Printf.sprintf "  %s %s;" (c_type_to_haven ty) field_name)
        |> String.concat "\n"
      in
      Printf.sprintf "type %s = struct {\n%s\n};" name rendered_fields
  | CTypeAlias (name, ty) ->
      Printf.sprintf "type %s = %s;" name (c_type_to_haven ty)
  | CFunctionDecl { name; params; return_type; vararg } ->
      let fixed =
        params
        |> List.map (fun (param_name, ty) ->
            Printf.sprintf "%s %s" (c_type_to_haven ty) param_name)
      in
      let params =
        if vararg then
          match fixed with [] -> "*" | _ -> String.concat ", " fixed ^ ", *"
        else String.concat ", " fixed
      in
      Printf.sprintf "pub impure fn %s(%s) -> %s;" name params
        (c_type_to_haven return_type)
  | CVarDecl { name; ty; is_const } ->
      Printf.sprintf "pub %s %s %s;"
        (if is_const then "data" else "state")
        (c_type_to_haven ty) name
  | CConstDecl { name; ty; value } ->
      Printf.sprintf "pub data %s %s = %s;" (c_type_to_haven ty) name value
  | CStaticConstDecl { name; ty; value } ->
      Printf.sprintf "data %s %s = %s;" (c_type_to_haven ty) name value

let integer_value_source ty value =
  let magnitude = remove_prefix "-" value in
  match int_of_string_opt magnitude with
  | Some _ -> Some value
  | None ->
      (* Haven literal payloads are OCaml ints. Build wider C constants out of
         two representable halves instead of overflowing the generated parser. *)
      let encoded =
        if starts_with ~prefix:"-" value then value else "0u" ^ value
      in
      Option.map
        (fun bits ->
          Printf.sprintf "as<%s>((as<u64>(%Ld) << 32) | as<u64>(%Ld))"
            (c_type_to_haven ty)
            (Int64.shift_right_logical bits 32)
            (Int64.logand bits 0xffffffffL))
        (Int64.of_string_opt encoded)

let rec constant_expression node =
  if node_kind node = "ConstantExpr" then Some node
  else
    match yojson_list "inner" node with
    | [ child ] -> constant_expression child
    | _ -> None

let has_layout_attributes json =
  List.exists
    (fun child ->
      List.mem (node_kind child)
        [ "PackedAttr"; "AlignedAttr"; "MaxFieldAlignmentAttr"; "ModeAttr" ])
    (yojson_list "inner" json)

let rec object_is_static node_by_id json =
  yojson_string_opt "storageClass" json = Some "static"
  || Option.fold ~none:false
       ~some:(object_is_static node_by_id)
       (Option.bind
          (yojson_string_opt "previousDecl" json)
          (Hashtbl.find_opt node_by_id))

let static_integer_array_source target_info ty json =
  let rec literal node =
    match (node_kind node, yojson_list "inner" node) with
    | "IntegerLiteral", [] -> yojson_string_opt "value" node
    | ("ParenExpr" | "ImplicitCastExpr"), [ child ] -> literal child
    | "UnaryOperator", [ child ] -> (
        match yojson_string_opt "opcode" node with
        | Some "+" -> literal child
        | Some "-" -> (
            match
              parse_c_type target_info
                (Option.value ~default:"" (qual_type child))
            with
            | CInt (Haven_token.Token.Signed, _) ->
                Option.map
                  (fun value ->
                    if starts_with ~prefix:"-" value then
                      remove_prefix "-" value
                    else if String.equal value "0" then value
                    else "-" ^ value)
                  (literal child)
            | _ -> None)
        | _ -> None)
    | _ -> None
  in
  let representable sign bits value =
    match sign with
    | Haven_token.Token.Signed -> (
        match Int64.of_string_opt value with
        | Some _ when bits = 64 -> true
        | Some number when bits > 0 && bits < 64 ->
            let bound = Int64.shift_left 1L (bits - 1) in
            number >= Int64.neg bound && number < bound
        | _ -> false)
    | Haven_token.Token.Unsigned -> (
        (not (starts_with ~prefix:"-" value))
        &&
        match Int64.of_string_opt ("0u" ^ value) with
        | Some _ when bits = 64 -> true
        | Some number when bits > 0 && bits < 64 ->
            number >= 0L && number < Int64.shift_left 1L bits
        | _ -> false)
  in
  let children =
    List.filter
      (fun child -> node_kind child <> "FullComment")
      (yojson_list "inner" json)
  in
  match (ty, children) with
  | CArray ((CInt (sign, bits) as element), count), [ init ]
    when count > 0
         && node_kind init = "InitListExpr"
         && yojson_list "array_filler" init = [] ->
      let entries = yojson_list "inner" init in
      if List.length entries <> count then None
      else
        let values =
          List.map
            (fun entry ->
              Option.bind (literal entry) (fun value ->
                  if representable sign bits value then
                    integer_value_source element value
                  else None))
            entries
        in
        if List.for_all Option.is_some values then
          Some ("{ " ^ String.concat ", " (List.map Option.get values) ^ " }")
        else None
  | _ -> None

let field_decls target_info node_by_id fields =
  let rec loop acc = function
    | [] -> Some (List.rev acc)
    | field :: rest -> (
        let name = node_name field in
        let ty_text = Option.value ~default:"" (qual_type field) in
        if
          should_skip_exported_name name
          || not (Parser.is_field_identifier name)
        then None
        else if yojson_bool "isBitfield" field || has_layout_attributes field
        then None
        else if
          object_has_qualifier node_by_id "const" field
          || object_has_qualifier node_by_id "volatile" field
        then None
        else if ends_with ~suffix:"[]" ty_text then None
        else if has_unsupported_c_syntax ty_text then None
        else
          try
            let ty = parse_c_type target_info ty_text in
            if is_renderable_type ty then loop ((name, ty) :: acc) rest
            else None
          with Failure _ -> None)
  in
  loop [] fields

let record_is_union json qual =
  match yojson_string_opt "tagUsed" json with
  | Some "union" -> true
  | _ -> starts_with ~prefix:"union " qual

let rec record_definition node_by_id json =
  if yojson_bool "completeDefinition" json || has_layout_attributes json then
    json
  else
    match yojson_string_opt "previousDecl" json with
    | Some id -> (
        match Hashtbl.find_opt node_by_id id with
        | Some previous -> record_definition node_by_id previous
        | None -> json)
    | None -> json

let make_struct_decl target_info node_by_id ~name json qual =
  (* A tag typedef may own a later, incomplete redeclaration of a complete
     record, as CGPoint does in the macOS SDK. Keep the complete definition. *)
  let json = record_definition node_by_id json in
  let fields =
    yojson_list "inner" json
    |> List.filter (fun child -> String.equal (node_kind child) "FieldDecl")
  in
  if fields = [] then Some (CTypeForward name)
  else if record_is_union json qual || has_layout_attributes json then
    Some (CTypeForward name)
  else
    match field_decls target_info node_by_id fields with
    | Some rendered_fields -> Some (CTypeStruct (name, rendered_fields))
    | None -> Some (CTypeForward name)

let enum_decls enum_infos name json =
  match Hashtbl.find_opt enum_infos (node_id json) with
  | Some (Some underlying, constants) ->
      CTypeAlias (name, underlying) :: constants
  | Some (None, _) | None -> [ CTypeForward name ]

let typedef_owned_tag json =
  let rec find_owned_tag = function
    | [] -> None
    | child :: rest -> (
        match yojson_member_opt "ownedTagDecl" child with
        | Some tag -> Some tag
        | None -> find_owned_tag rest)
  in
  find_owned_tag (yojson_list "inner" json)

let rec enum_reference node_by_id node =
  match node_kind node with
  | "EnumType" ->
      Option.map (fun tag -> (tag, false)) (yojson_member_opt "decl" node)
  | "TypedefDecl" | "TypedefType" | "ElaboratedType" | "AttributedType"
  | "ParenType" ->
      let modified =
        has_layout_attributes node
        || Option.fold ~none:false
             ~some:(fun decl ->
               Option.fold ~none:false ~some:has_layout_attributes
                 (Hashtbl.find_opt node_by_id (node_id decl)))
             (yojson_member_opt "decl" node)
      in
      let children =
        yojson_list "inner" node
        |> List.filter (fun child -> ends_with ~suffix:"Type" (node_kind child))
      in
      Option.map
        (fun (tag, inner_modified) ->
          (tag, modified || inner_modified || List.length children <> 1))
        (List.find_map (enum_reference node_by_id) children)
  | _ -> None

let decls_of_node target_info node_by_id enum_infos blocked_enums json =
  let kind = node_kind json in
  let name = node_name json in
  if yojson_bool "isImplicit" json then []
  else if
    is_valid_identifier name
    && List.mem name blocked_enums
    && List.mem kind [ "EnumDecl"; "TypedefDecl" ]
  then [ CTypeForward name ]
  else
    match kind with
    | "FunctionDecl" -> (
        if
          should_skip_exported_name name
          || not (name = "free" || is_valid_identifier name)
        then []
        else
          try
            let ty_text = Option.value ~default:"" (qual_type json) in
            if has_unsupported_c_syntax ty_text then []
            else
              match parse_c_type target_info ty_text with
              | CFunction (param_types, return_type, vararg) ->
                  (* C parameter names have no linkage significance and may
                     be Haven keywords or collide with unnamed placeholders. *)
                  let params =
                    List.mapi
                      (fun index ty -> (Printf.sprintf "p%d" index, ty))
                      param_types
                  in
                  if
                    is_renderable_type return_type
                    && List.for_all
                         (fun (_, ty) -> is_renderable_type ty)
                         params
                  then [ CFunctionDecl { name; params; return_type; vararg } ]
                  else []
              | _ -> []
          with Failure _ -> [])
    | "VarDecl" -> (
        if should_skip_exported_name name || not (is_valid_identifier name) then
          []
        else
          try
            let ty_text = Option.value ~default:"" (qual_type json) in
            if
              has_unsupported_c_syntax ty_text
              || object_has_qualifier node_by_id "volatile" json
            then []
            else
              let ty = parse_c_type target_info ty_text in
              if object_is_static node_by_id json then
                (* Header-local objects have no external symbol. Only copy
                   literal integer tables whose values and layout we can retain. *)
                if
                  object_has_qualifier node_by_id "const" json
                  && (not (has_layout_attributes json))
                  && yojson_member_opt "tls" json = None
                then
                  Option.to_list
                    (Option.map
                       (fun value -> CStaticConstDecl { name; ty; value })
                       (static_integer_array_source target_info ty json))
                else []
              else if is_renderable_type ty then
                [
                  CVarDecl
                    {
                      name;
                      ty;
                      is_const = object_has_qualifier node_by_id "const" json;
                    };
                ]
              else []
          with Failure _ -> [])
    | "TypedefDecl" -> (
        if String.equal name "" || not (is_valid_identifier name) then []
        else if has_layout_attributes json then [ CTypeForward name ]
        else if enum_reference node_by_id json <> None then
          enum_decls enum_infos name json
        else
          match typedef_owned_tag json with
          | Some tag -> (
              let tag =
                match Hashtbl.find_opt node_by_id (node_id tag) with
                | Some node -> node
                | None -> tag
              in
              let tag_kind = node_kind tag in
              let typedef_qual = Option.value ~default:"" (qual_type json) in
              match tag_kind with
              | "RecordDecl" -> (
                  match
                    make_struct_decl target_info node_by_id ~name tag
                      typedef_qual
                  with
                  | Some decl -> [ decl ]
                  | None -> [])
              | "EnumDecl" -> enum_decls enum_infos name tag
              | _ -> [])
          | None -> (
              let typedef_qual = Option.value ~default:"" (qual_type json) in
              let stripped = strip_tag_prefix typedef_qual in
              if String.equal stripped name then []
              else if has_unsupported_c_syntax typedef_qual then []
              else
                try
                  let ty = parse_c_type target_info typedef_qual in
                  if is_renderable_type ty then [ CTypeAlias (name, ty) ]
                  else []
                with Failure _ -> []))
    | "RecordDecl" -> (
        if String.equal name "" || not (is_valid_identifier name) then []
        else
          let qual = Printf.sprintf "struct %s" name in
          match make_struct_decl target_info node_by_id ~name json qual with
          | Some decl -> [ decl ]
          | None -> [])
    | "EnumDecl" ->
        if String.equal name "" then
          match Hashtbl.find_opt enum_infos (node_id json) with
          | Some (_, constants) -> constants
          | None -> []
        else if not (is_valid_identifier name) then []
        else enum_decls enum_infos name json
    | _ -> []

let render_source decls =
  let defined_names =
    decls |> List.concat_map decl_defined_names |> List.sort_uniq String.compare
  in
  let referenced_names =
    decls
    |> List.concat_map decl_referenced_names
    |> List.sort_uniq String.compare
  in
  let forward_decls =
    referenced_names
    |> List.filter (fun name ->
        (not (List.mem name defined_names)) && is_valid_identifier name)
    |> List.map (fun name -> CTypeForward name)
  in
  String.concat "\n\n" (List.map render_decl (forward_decls @ decls))

(* Only plain typedef chains can prove scalar aggregate fields. Desugared
   spelling alone loses qualifiers, alignment and vectors. *)
let plain_scalar_aliases target_info nodes node_by_id =
  (* A later attributed redeclaration invalidates an earlier plain proof,
     including aliases that still reference the earlier declaration's ID. *)
  let typedefs = Hashtbl.create 128 in
  List.iter
    (fun node ->
      if node_kind node = "TypedefDecl" then
        let name = node_name node in
        let previous =
          Option.value ~default:[] (Hashtbl.find_opt typedefs name)
        in
        Hashtbl.replace typedefs name (node :: previous))
    nodes;
  let tag_names =
    nodes
    |> List.filter (fun node ->
        List.mem (node_kind node) [ "RecordDecl"; "EnumDecl" ])
    |> List.map node_name
  in
  let rec plain_scalar seen node =
    let children = yojson_list "inner" node in
    match (node_kind node, children) with
    | "BuiltinType", [] -> (
        match qual_type node with
        | Some "double" -> Some C_abi.Double
        | Some text -> (
            match parse_c_type target_info text with
            | CInt (_, 64) -> Some (C_abi.Integer 64)
            | _ -> None)
        | None -> None)
    | "TypedefDecl", _ -> (
        if List.mem (node_name node) tag_names then None
        else
          let fields =
            List.map
              (fun decl ->
                match yojson_list "inner" decl with
                | [ child ] -> plain_scalar seen child
                | _ -> None)
              (Hashtbl.find typedefs (node_name node))
          in
          match fields with
          | Some field :: rest when List.for_all (( = ) (Some field)) rest ->
              Some field
          | _ -> None)
    | ("ElaboratedType" | "ParenType"), [ child ] -> plain_scalar seen child
    | "TypedefType", _ -> (
        match yojson_member_opt "decl" node with
        | Some decl when not (List.mem (node_id decl) seen) ->
            Option.bind
              (Hashtbl.find_opt node_by_id (node_id decl))
              (plain_scalar (node_id decl :: seen))
        | _ -> None)
    | _ -> None
  in
  List.filter_map
    (fun node ->
      if node_kind node = "TypedefDecl" then
        Option.map (fun field -> (node_name node, field)) (plain_scalar [] node)
      else None)
    nodes

let modified_record_aliases nodes =
  let tag_names =
    nodes
    |> List.filter (fun node -> node_kind node = "RecordDecl")
    |> List.map node_name
  in
  let is_plain_record_alias node =
    let record_type =
      match yojson_list "inner" node with
      | [ child ] when node_kind child = "ElaboratedType" -> (
          match yojson_list "inner" child with
          | [ record_type ] -> Some record_type
          | _ -> None)
      | [ record_type ] -> Some record_type
      | _ -> None
    in
    Option.fold ~none:false
      ~some:(fun record_type ->
        node_kind record_type = "RecordType"
        && Option.fold ~none:false
             ~some:(fun decl ->
               node_kind decl = "RecordDecl" && node_name decl = node_name node)
             (yojson_member_opt "decl" record_type))
      record_type
  in
  nodes
  |> List.filter (fun node ->
      node_kind node = "TypedefDecl"
      && List.mem (node_name node) tag_names
      && not (is_plain_record_alias node))
  |> List.map node_name

(* LLVM aggregate values are not C ABI signatures. Keep unsupported records
   usable through pointers; admit only the explicitly proven classes. *)
let prune_unsupported_function_abis ~allow_aggregates ~scalar_aliases
    ~modified_record_aliases decls =
  let aliases =
    List.filter_map
      (function CTypeAlias (name, ty) -> Some (name, ty) | _ -> None)
      decls
  in
  let records =
    List.filter_map
      (function CTypeStruct (name, fields) -> Some (name, fields) | _ -> None)
      decls
  in
  let abi_scalar_field = function
    | CInt (_, bits) -> C_abi.Integer bits
    | CDouble -> C_abi.Double
    | CNamed name ->
        Option.value ~default:C_abi.Other (List.assoc_opt name scalar_aliases)
    | _ -> C_abi.Other
  in
  let abi_field = function
    | CNamed name
      when not
             (List.mem_assoc name aliases
             || List.mem name modified_record_aliases) -> (
        match List.assoc_opt name records with
        | Some [ (_, first); (_, second) ]
          when abi_scalar_field first = C_abi.Double
               && abi_scalar_field second = C_abi.Double ->
            C_abi.Record [ C_abi.Double; C_abi.Double ]
        | _ -> C_abi.Other)
    | ty -> abi_scalar_field ty
  in
  let rec abi_value seen = function
    | CVoid | CInt _ | CFloat | CDouble | CString | CPointer _ -> true
    | CArray _ | CUnsupported _ -> false
    | CFunction (params, ret, _) ->
        abi_value seen ret && List.for_all (abi_value seen) params
    | CNamed name -> (
        if List.mem name seen then false
        else
          match List.assoc_opt name aliases with
          | Some ty -> abi_value (name :: seen) ty
          | None ->
              allow_aggregates
              && Option.fold ~none:false
                   ~some:(fun fields ->
                     Option.is_some
                       (C_abi.aggregate_plan
                          (Llvm_target.Target.default_triple ())
                          (List.map (fun (_, ty) -> abi_field ty) fields)))
                   (List.assoc_opt name records))
  in
  let rec callbacks_supported = function
    | CFunction _ as ty -> abi_value [] ty
    | CPointer ty | CArray (ty, _) -> callbacks_supported ty
    | CVoid | CInt _ | CFloat | CDouble | CString | CNamed _ | CUnsupported _ ->
        true
  in
  List.filter
    (function
      | CFunctionDecl { params; return_type; _ } ->
          abi_value [] return_type
          && List.for_all (fun (_, ty) -> abi_value [] ty) params
      | CTypeAlias (_, ty)
      | CVarDecl { ty; _ }
      | CConstDecl { ty; _ }
      | CStaticConstDecl { ty; _ } ->
          callbacks_supported ty
      | CTypeStruct (_, fields) ->
          List.for_all (fun (_, ty) -> callbacks_supported ty) fields
      | CTypeForward _ -> true)
    decls

let prune_unlowerable_decls decls =
  let rec loop decls =
    let value_defined_names =
      decls
      |> List.concat_map decl_value_defined_names
      |> List.sort_uniq String.compare
    in
    let filtered =
      decls
      |> List.filter (fun decl ->
          decl_value_referenced_names decl
          |> List.for_all (fun name -> List.mem name value_defined_names))
    in
    if List.length filtered = List.length decls then decls else loop filtered
  in
  loop decls

let include_args ?sysroot search_dirs current_file =
  let current_dir = Filename.dirname current_file in
  let dirs =
    current_dir
    :: List.filter (fun dir -> not (String.equal dir current_dir)) search_dirs
  in
  let include_dirs = List.concat_map (fun dir -> [ "-I"; dir ]) dirs in
  match sysroot with
  | Some path -> "-isysroot" :: path :: include_dirs
  | None -> include_dirs

(* Enumerator types do not prove enum storage: small positive enums may be
   unsigned even though their constants have type int. C compatible types have
   the same representation and calling convention; additionally verify layout
   and exclude explicitly modified layouts rather than reconstructing them. *)
let enum_infos target_info ~nodes ~node_by_id ~include_flags ~include_source
    ~wrapper =
  let constants node =
    yojson_list "inner" node
    |> List.filter (fun child -> node_kind child = "EnumConstantDecl")
  in
  let definitions = Hashtbl.create 16 in
  List.iter
    (fun node ->
      if
        node_kind node = "EnumDecl"
        && node_name node <> ""
        && constants node <> []
      then Hashtbl.replace definitions (node_name node) node)
    nodes;
  let definition node =
    let node =
      Option.value ~default:node (Hashtbl.find_opt node_by_id (node_id node))
    in
    Option.value ~default:node (Hashtbl.find_opt definitions (node_name node))
  in
  let rec modified_layout node =
    has_layout_attributes node
    || Option.fold ~none:false
         ~some:(fun id ->
           Option.fold ~none:false ~some:modified_layout
             (Hashtbl.find_opt node_by_id id))
         (yojson_string_opt "previousDecl" node)
  in
  let candidates =
    List.filter_map
      (fun node ->
        let name = node_name node in
        let anonymous = node_kind node = "EnumDecl" && name = "" in
        if
          ((not anonymous) && not (is_valid_identifier name))
          || has_layout_attributes node
        then None
        else
          let tag =
            match node_kind node with
            | "EnumDecl" -> Some node
            | "TypedefDecl" ->
                Option.bind (enum_reference node_by_id node)
                  (fun (tag, modified) -> if modified then None else Some tag)
            | _ -> None
          in
          Option.bind tag (fun tag ->
              let tag = definition tag in
              if constants tag = [] || modified_layout tag then None
              else
                Some
                  ( node,
                    tag,
                    if anonymous then None
                    else
                      Some
                        (if node_kind node = "EnumDecl" then "enum " ^ name
                         else name) )))
      nodes
  in
  let integer_types =
    [
      "char";
      "signed char";
      "unsigned char";
      "short";
      "unsigned short";
      "int";
      "unsigned int";
      "long";
      "unsigned long";
      "long long";
      "unsigned long long";
    ]
  in
  let probes =
    List.mapi
      (fun index (node, tag, spelling) ->
        let type_probe =
          Option.map
            (fun _ -> Printf.sprintf "__haven_enum_type_%d" index)
            spelling
        in
        let values =
          constants tag
          |> List.filter (fun constant ->
              let name = node_name constant in
              is_valid_identifier name && not (should_skip_exported_name name))
          |> List.mapi (fun n constant ->
              let probe = Printf.sprintf "__haven_enum_value_%d_%d" index n in
              let value =
                match type_probe with
                | Some type_probe ->
                    Printf.sprintf "__builtin_choose_expr(%s != 0, (%s), 0)"
                      type_probe (node_name constant)
                | None -> node_name constant
              in
              ( constant,
                probe,
                Printf.sprintf
                  "#ifndef %s\n#undef %s\nenum { %s = (%s) };\n#endif\n"
                  (node_name constant) probe probe value ))
        in
        let value_source =
          String.concat "" (List.map (fun (_, _, source) -> source) values)
        in
        let source =
          match (type_probe, spelling) with
          | Some type_probe, Some spelling ->
              let branches =
                List.mapi
                  (fun code ty ->
                    Printf.sprintf
                      "%s: ((sizeof(%s) == sizeof(%s) && _Alignof(%s) == \
                       _Alignof(%s)) ? %d : 0)"
                      ty spelling ty spelling ty (code + 1))
                  integer_types
                |> String.concat ", "
              in
              Printf.sprintf
                "#ifndef %s\n\
                 #undef %s\n\
                 enum { %s = _Generic((%s)0, %s, default: 0) };\n\
                 %s#endif\n"
                (node_name node) type_probe type_probe spelling branches
                value_source
          | _ -> value_source
        in
        (node, tag, type_probe, values, source))
      candidates
  in
  let infos = Hashtbl.create 16 in
  if probes <> [] then (
    write_file wrapper
      (include_source
      ^ String.concat "\n"
          (List.map (fun (_, _, _, _, source) -> source) probes));
    let result =
      run_command_capture ~prog:"clang"
        ~args:
          ([
             "-Xclang";
             "-ast-dump=json";
             "-fsyntax-only";
             "-Werror=enum-too-large";
             "-Wsystem-headers";
             "-x";
             "c";
           ]
          @ include_flags @ [ wrapper ])
        ()
    in
    (match result.status with
    | Unix.WEXITED 0 ->
        let evaluated = Hashtbl.create 32 in
        yojson_list "inner" (Yojson.from_string result.stdout)
        |> List.filter (fun node -> node_kind node = "EnumDecl")
        |> List.concat_map constants
        |> List.iter (fun node ->
            Option.iter
              (fun expr -> Hashtbl.replace evaluated (node_name node) expr)
              (constant_expression node));
        List.iter
          (fun (node, tag, type_probe, values, _) ->
            let underlying =
              Option.bind type_probe (fun type_probe ->
                  Option.bind (Hashtbl.find_opt evaluated type_probe)
                    (fun expr ->
                      Option.bind (yojson_string_opt "value" expr) (fun code ->
                          Option.bind (int_of_string_opt code) (fun code ->
                              Option.bind
                                (if code <= 0 then None
                                 else List.nth_opt integer_types (code - 1))
                                (fun ty ->
                                  match parse_c_type target_info ty with
                                  | CInt (_, (8 | 16 | 32 | 64)) as ty ->
                                      Some ty
                                  | _ -> None)))))
            in
            (* Standalone anonymous enums expose constants, not a storage type.
               Their values need no compatible enum representation. *)
            if Option.is_none type_probe || Option.is_some underlying then (
              let decls =
                List.filter_map
                  (fun (constant, probe, _) ->
                    Option.bind (Hashtbl.find_opt evaluated probe) (fun expr ->
                        let ty =
                          match
                            Option.map (parse_c_type target_info)
                              (qual_type expr)
                          with
                          | Some (CInt (_, (8 | 16 | 32 | 64)) as ty) -> Some ty
                          | _ -> underlying
                        in
                        Option.bind ty (fun ty ->
                            Option.bind (yojson_string_opt "value" expr)
                              (fun value ->
                                Option.map
                                  (fun value ->
                                    CConstDecl
                                      { name = node_name constant; ty; value })
                                  (integer_value_source ty value)))))
                  values
              in
              Hashtbl.replace infos (node_id node) (underlying, decls);
              Hashtbl.replace infos (node_id tag) (underlying, decls)))
          probes
    | Unix.WEXITED _ | Unix.WSIGNALED _ | Unix.WSTOPPED _ ->
        failwith
          ("clang failed while verifying C enum representation\n"
         ^ result.stderr));
    write_file wrapper include_source);
  (* C tag and typedef namespaces collapse to one Haven type name. A conflicting
     typedef must not overwrite a proven tag representation (or vice versa). *)
  let blocked_enums =
    List.filter_map
      (fun node ->
        let name = node_name node in
        if node_kind node <> "TypedefDecl" then None
        else
          Option.bind (Hashtbl.find_opt definitions name) (fun tag ->
              match
                ( Hashtbl.find_opt infos (node_id node),
                  Hashtbl.find_opt infos (node_id tag) )
              with
              | Some (left, _), Some (right, _) when left = right -> None
              | _ -> Some name))
      nodes
    |> List.sort_uniq String.compare
  in
  (infos, blocked_enums)

(* Validate numeric macro dependencies before asking Clang to evaluate them.
   In particular, context-dependent builtins must not become constants at the
   generated probe's location. Function macros may paste integer suffixes, but
   not construct identifiers that could hide such a dependency. Known type
   names, record tags, and enum constants permit casts, sizeof, and enum-based
   expressions; active macros still take precedence. Private enumerators may
   back public macros without themselves becoming exported bindings. *)
let integer_macro_names ~type_names ~enum_names definitions =
  let definitions = List.to_seq definitions |> Hashtbl.of_seq in
  let checked = Hashtbl.create 64 in
  let type_names =
    [
      "char";
      "short";
      "int";
      "long";
      "signed";
      "unsigned";
      "_Bool";
      "float";
      "double";
      "void";
      "const";
      "volatile";
      "sizeof";
      "struct";
      "union";
    ]
    @ type_names
  in
  let rec uses_paste active name =
    if List.mem name active then false
    else
      match Hashtbl.find_opt definitions name with
      | None -> false
      | Some (params, text) ->
          contains_substring text "##"
          || text
             |> String.map (fun ch -> if c_identifier_char ch then ch else ' ')
             |> String.split_on_char ' '
             |> List.exists (fun token ->
                 (not (List.mem token (Option.value ~default:[] params)))
                 && uses_paste (name :: active) token)
  in
  let rec valid_macro active name =
    if List.mem name active then
      (* C headers also use self-aliases to make enumerators visible to #ifdef.
         Only the exact self-alias is safe, not arbitrary macro cycles. *)
      List.mem name enum_names
      && Hashtbl.find_opt definitions name = Some (None, name)
    else
      match Hashtbl.find_opt checked name with
      | Some valid -> valid
      | None ->
          let valid =
            match Hashtbl.find_opt definitions name with
            | None -> false
            | Some (params, text) ->
                valid_expression (name :: active)
                  (Option.value ~default:[] params)
                  text
          in
          Hashtbl.replace checked name valid;
          valid
  and valid_expression ?(literal_args = false) active params text =
    let len = String.length text in
    let rec token_end index =
      if index < len && c_identifier_char text.[index] then token_end (index + 1)
      else index
    in
    let rec loop index pastable =
      if index >= len then true
      else
        match text.[index] with
        | ' ' | '\t' | '\r' | '\n' -> loop (index + 1) pastable
        | '(' | ')' | '+' | '-' | '*' | '/' | '%' | '~' | '!' | '&' | '|' | '^'
        | '<' | '>' | '=' | '?' | ':' | ',' ->
            loop (index + 1) false
        | '0' .. '9' -> loop (token_end index) true
        | 'a' .. 'z' | 'A' .. 'Z' | '_' ->
            let finish = token_end index in
            let name = String.sub text index (finish - index) in
            let parameter = List.mem name params in
            let valid_reference =
              (not literal_args)
              && (if Hashtbl.mem definitions name then valid_macro active name
                  else List.mem name type_names || List.mem name enum_names)
              &&
              let after = skip_spaces text finish in
              if uses_paste [] name && after < len && text.[after] = '(' then
                (* Pasted arguments are not macro-expanded first. Requiring raw
                   numeric tokens prevents F(NAME) from producing NAMEL and
                   expanding a hidden context-dependent macro. *)
                let close = skip_balanced text after in
                valid_expression ~literal_args:true active params
                  (String.sub text after (close - after))
              else true
            in
            (parameter || valid_reference) && loop finish parameter
        | '#' when pastable && starts_with_at text ~index ~prefix:"##" ->
            let start = skip_spaces text (index + 2) in
            let finish = token_end start in
            let suffix = String.sub text start (finish - start) in
            (not (List.mem suffix params))
            && List.mem
                 (String.lowercase_ascii suffix)
                 [ "u"; "l"; "ll"; "ul"; "lu"; "ull"; "llu" ]
            && loop finish true
        | _ -> false
    in
    len > 0 && loop 0 false
  in
  Hashtbl.to_seq definitions |> List.of_seq
  |> List.filter_map (fun (name, (params, _)) ->
      if Option.is_none params && valid_macro [] name then Some name else None)
  |> List.sort String.compare

let direct_string_literals text =
  let len = String.length text in
  let rec literal index =
    index < len && text.[index] = '"' && contents (index + 1)
  and contents index =
    if index >= len then false
    else
      match text.[index] with
      | '"' ->
          let next = skip_spaces text (index + 1) in
          next = len || literal next
      | '\\' when index + 1 < len -> (
          match text.[index + 1] with
          | '\\' | '"' | '\'' | '?' | 'a' | 'b' | 'f' | 'n' | 'r' | 't' | 'v'
          | '0' .. '7'
          | 'x' | 'u' | 'U' ->
              contents (index + 2)
          | _ -> false)
      | '\\' -> false
      | ch -> ch >= ' ' && ch <= '~' && contents (index + 1)
  in
  literal 0

let string_literal_source target_info node =
  match (node_kind node, qual_type node, yojson_string_opt "value" node) with
  | "StringLiteral", Some ty, Some text
    when starts_with ~prefix:"\"" text && ends_with ~suffix:"\"" text -> (
      match parse_c_type target_info ty with
      | CArray (CInt (_, 8), size) ->
          (* Clang joins literals and normalizes C escapes. Its printed spelling
             still needs decoding: Haven's octal and control escapes differ. *)
          let len = String.length text in
          let buf = Buffer.create len in
          let rec add ch next =
            if ch = '\000' || Char.code ch > 127 then None
            else (
              Buffer.add_char buf ch;
              loop next)
          and loop index =
            if index = len - 1 then
              let value = Buffer.contents buf in
              if String.length value + 1 = size then
                Some (Printf.sprintf "\"%s\"" (escape_string value))
              else None
            else if index >= len - 1 then None
            else
              match text.[index] with
              | '"' -> None
              | '\\' when index + 1 < len - 1 -> (
                  let next = index + 2 in
                  match text.[index + 1] with
                  | 'a' -> add '\007' next
                  | 'b' -> add '\008' next
                  | 'f' -> add '\012' next
                  | 'n' -> add '\n' next
                  | 'r' -> add '\r' next
                  | 't' -> add '\t' next
                  | 'v' -> add '\011' next
                  | ('\\' | '"' | '\'' | '?') as ch -> add ch next
                  | '0' .. '7' ->
                      let rec octal index digits value =
                        if
                          digits < 3
                          && index < len - 1
                          && text.[index] >= '0'
                          && text.[index] <= '7'
                        then
                          octal (index + 1) (digits + 1)
                            ((value * 8)
                            + Char.code text.[index]
                            - Char.code '0')
                        else (index, value)
                      in
                      let next, value = octal (index + 1) 0 0 in
                      if value > 127 then None else add (Char.chr value) next
                  | _ -> None)
              | '\\' -> None
              | ch -> add ch (index + 1)
          in
          loop 1
      | _ -> None)
  | _ -> None

let direct_floating_literal text =
  let unsigned = text |> remove_prefix "-" |> remove_prefix "+" in
  let hex = starts_with ~prefix:"0x" (String.lowercase_ascii unsigned) in
  let has_exponent =
    String.exists
      (fun ch -> if hex then ch = 'p' || ch = 'P' else ch = 'e' || ch = 'E')
      text
  in
  (String.contains text '.' || has_exponent)
  &&
  let len = String.length text in
  let number =
    if len > 0 && List.mem text.[len - 1] [ 'f'; 'F'; 'l'; 'L' ] then
      String.sub text 0 (len - 1)
    else text
  in
  Option.is_some (float_of_string_opt number)

let rec floating_literal_value target_info node =
  match (node_kind node, yojson_list "inner" node) with
  | "FloatingLiteral", _ -> (
      match (qual_type node, yojson_string_opt "value" node) with
      | Some type_name, Some value -> (
          match
            (parse_c_type target_info type_name, float_of_string_opt value)
          with
          | ((CFloat | CDouble) as ty), Some value when Float.is_finite value ->
              Some (ty, value)
          | _ -> None)
      | _ -> None)
  | "ParenExpr", [ child ] -> floating_literal_value target_info child
  | "UnaryOperator", [ child ] -> (
      match yojson_string_opt "opcode" node with
      | Some "+" -> floating_literal_value target_info child
      | Some "-" ->
          Option.map
            (fun (ty, value) -> (ty, -.value))
            (floating_literal_value target_info child)
      | _ -> None)
  | _ -> None

let floating_value_source value =
  (* Haven literals have no exponent syntax. Every finite binary64 value has
     an exact decimal expansion within 1074 fractional places. *)
  let text = Printf.sprintf "%.1074f" value in
  let rec finish index =
    if text.[index] = '0' && text.[index - 1] <> '.' then finish (index - 1)
    else index + 1
  in
  String.sub text 0 (finish (String.length text - 1))

let constant_macro_decls target_info ~type_names ~enum_names ~include_flags
    ~include_source ~wrapper ~decls =
  let result =
    run_command_capture ~prog:"clang"
      ~args:([ "-dM"; "-E"; "-x"; "c" ] @ include_flags @ [ wrapper ])
      ()
  in
  match result.status with
  | Unix.WEXITED 0 ->
      let declared_names =
        List.concat_map
          (function
            | CTypeForward name | CTypeStruct (name, _) | CTypeAlias (name, _)
              ->
                [ name ]
            | CFunctionDecl { name; _ }
            | CVarDecl { name; _ }
            | CConstDecl { name; _ }
            | CStaticConstDecl { name; _ } ->
                [ name ])
          decls
      in
      let definitions = macro_definitions result.stdout in
      let exported name =
        is_valid_identifier name
        && (not (should_skip_exported_name name))
        && (not (List.mem name target_info.predefined_macro_names))
        && not (List.mem name declared_names)
      in
      let floating_names =
        List.filter_map
          (fun (name, (params, value)) ->
            if Option.is_none params && direct_floating_literal value then
              Some name
            else None)
          definitions
        |> List.filter exported
      in
      let string_names =
        List.filter_map
          (fun (name, (params, value)) ->
            if Option.is_none params && direct_string_literals value then
              Some name
            else None)
          definitions
        |> List.filter exported
      in
      let names =
        integer_macro_names ~type_names ~enum_names definitions
        |> List.filter (fun name ->
            exported name && not (List.mem name floating_names))
        |> fun names -> names @ floating_names @ string_names
      in
      let prefix = "__haven_cimport_macro_" in
      let decode names ast =
        yojson_list "inner" ast
        |> List.concat_map (fun node ->
            match node_kind node with
            | "EnumDecl" -> yojson_list "inner" node
            | "VarDecl" -> [ node ]
            | _ -> [])
        |> List.filter_map (fun node ->
            let raw_name = node_name node in
            let name = remove_prefix prefix raw_name in
            if not (starts_with ~prefix raw_name && List.mem name names) then
              None
            else if List.mem name string_names then
              Option.map
                (fun value -> CConstDecl { name; ty = CString; value })
                (match yojson_list "inner" node with
                | [ child ] -> string_literal_source target_info child
                | _ -> None)
            else if node_kind node = "VarDecl" then
              Option.map
                (fun (ty, value) ->
                  CConstDecl { name; ty; value = floating_value_source value })
                (match yojson_list "inner" node with
                | [ child ] -> floating_literal_value target_info child
                | _ -> None)
            else
              Option.bind (constant_expression node) (fun expr ->
                  let type_name =
                    match yojson_member_opt "type" expr with
                    | Some ty -> (
                        match yojson_string_opt "desugaredQualType" ty with
                        | Some _ as name -> name
                        | None -> qual_type expr)
                    | None -> None
                  in
                  match (type_name, yojson_string_opt "value" expr) with
                  | Some type_name, Some value -> (
                      match parse_c_type target_info type_name with
                      | CInt (_, bits) as ty when bits <= 64 ->
                          Option.map
                            (fun value -> CConstDecl { name; ty; value })
                            (integer_value_source ty value)
                      | _ -> None)
                  | _ -> None))
      in
      let rec evaluate = function
        | [] -> []
        | names -> (
            let probes =
              List.map
                (fun name ->
                  if List.mem name string_names then
                    Printf.sprintf "static const char %s%s[] = %s;" prefix name
                      name
                  else if List.mem name floating_names then
                    Printf.sprintf "static const __auto_type %s%s = (%s);"
                      prefix name name
                  else
                    (* Clang 18 can silently fold invalid shifts in an enum.
                       A typed initializer also checks the expression without
                       coercing valid full-width constants to C int. *)
                    Printf.sprintf
                      "static const __auto_type __haven_cimport_check_%s = (%s);\n\
                       enum { %s%s = (%s) };"
                      name name prefix name name)
                names
              |> String.concat "\n"
            in
            write_file wrapper (include_source ^ probes ^ "\n");
            let result =
              run_command_capture ~prog:"clang"
                ~args:
                  ([
                     "-Xclang";
                     "-ast-dump=json";
                     "-fsyntax-only";
                     "-Werror=gnu-folding-constant";
                     "-Werror=shift-count-overflow";
                     "-Werror=unknown-escape-sequence";
                     "-x";
                     "c";
                   ]
                  @ include_flags @ [ wrapper ])
                ()
            in
            match result.status with
            | Unix.WEXITED 0 -> decode names (Yojson.from_string result.stdout)
            | Unix.WEXITED _ ->
                (* Optional invalid macros must not discard valid bindings. Only
                   consume complete successful ASTs, never error-recovery nodes. *)
                let half = List.length names / 2 in
                if half = 0 then []
                else
                  let left = List.filteri (fun i _ -> i < half) names in
                  let right = List.filteri (fun i _ -> i >= half) names in
                  evaluate left @ evaluate right
            | Unix.WSIGNALED _ | Unix.WSTOPPED _ ->
                failwith "clang interrupted while evaluating C macros")
      in
      evaluate names
  | Unix.WEXITED _ | Unix.WSIGNALED _ | Unix.WSTOPPED _ ->
      failwith ("clang failed while querying C macros\n" ^ result.stderr)

let top_level_nodes ast =
  let nodes = yojson_list "inner" ast in
  let rec drop_prelude = function
    | [] -> []
    | node :: rest ->
        if Option.is_some (loc_file node) then node :: rest
        else drop_prelude rest
  in
  drop_prelude nodes

let expand_header ~search_dirs ~sysroot ~current_file ~header ~loc =
  let diagnostics_rev = ref [] in
  match load_target_info () with
  | Error message ->
      add_diagnostic diagnostics_rev loc message;
      { decls = []; diagnostics = List.rev !diagnostics_rev }
  | Ok target_info ->
      let wrapper = Filename.temp_file "haven-cimport" ".c" in
      write_file wrapper
        (Printf.sprintf "#include \"%s\"\n" (escape_string header));
      let command =
        [
          "-Xclang";
          "-ast-dump=json";
          "-fsyntax-only";
          "-Werror=enum-too-large";
          "-Wsystem-headers";
          "-x";
          "c";
        ]
        @ include_args ?sysroot search_dirs current_file
        @ [ wrapper ]
      in
      let result = run_command_capture ~prog:"clang" ~args:command () in
      Fun.protect
        ~finally:(fun () -> Sys.remove wrapper)
        (fun () ->
          match result.status with
          | Unix.WEXITED 0 -> (
              try
                let ast = Yojson.from_string result.stdout in
                let nodes = top_level_nodes ast in
                let node_by_id : (string, Yojson.t) Hashtbl.t =
                  Hashtbl.create 128
                in
                List.iter
                  (fun node ->
                    let id = node_id node in
                    if not (String.equal id "") then
                      Hashtbl.replace node_by_id id node)
                  nodes;
                let enum_infos, blocked_enums =
                  enum_infos target_info ~nodes ~node_by_id
                    ~include_flags:
                      (include_args ?sysroot search_dirs current_file)
                    ~include_source:
                      (Printf.sprintf "#include \"%s\"\n" (escape_string header))
                    ~wrapper
                in
                let table : (string, int * c_decl) Hashtbl.t =
                  Hashtbl.create 64
                in
                let remember key order decl =
                  Hashtbl.replace table key (order, decl)
                in
                nodes
                |> List.iteri (fun index node ->
                    List.iter
                      (fun decl ->
                        let key =
                          match decl with
                          | CTypeForward name -> "type-forward:" ^ name
                          | CTypeStruct (name, _) -> "type-struct:" ^ name
                          | CTypeAlias (name, _) -> "type-alias:" ^ name
                          | CFunctionDecl { name; _ } -> "fn:" ^ name
                          | CVarDecl { name; _ } -> "var:" ^ name
                          | CConstDecl { name; _ } -> "const:" ^ name
                          | CStaticConstDecl { name; _ } ->
                              "static-const:" ^ name
                        in
                        remember key index decl)
                      (decls_of_node target_info node_by_id enum_infos
                         blocked_enums node));
                let decls =
                  Hashtbl.to_seq_values table
                  |> List.of_seq
                  |> List.sort (fun (left, _) (right, _) ->
                      Int.compare left right)
                  |> List.map snd
                  |> prune_unsupported_function_abis
                       ~scalar_aliases:
                         (plain_scalar_aliases target_info nodes node_by_id)
                       ~modified_record_aliases:(modified_record_aliases nodes)
                       ~allow_aggregates:
                         (target_info.apple_arm64
                         && C_abi.supports_aggregates
                              (Llvm_target.Target.default_triple ()))
                  |> prune_unlowerable_decls
                in
                let decls =
                  decls
                  @ constant_macro_decls target_info
                      ~enum_names:
                        (nodes
                        |> List.filter (fun node -> node_kind node = "EnumDecl")
                        |> List.concat_map (yojson_list "inner")
                        |> List.filter (fun node ->
                            node_kind node = "EnumConstantDecl")
                        |> List.map node_name)
                      ~type_names:
                        (nodes
                        |> List.filter (fun node ->
                            List.mem (node_kind node)
                              [ "TypedefDecl"; "RecordDecl" ])
                        |> List.map node_name)
                      ~include_flags:
                        (include_args ?sysroot search_dirs current_file)
                      ~include_source:
                        (Printf.sprintf "#include \"%s\"\n"
                           (escape_string header))
                      ~wrapper ~decls
                in
                let source = render_source decls in
                if Sys.getenv_opt "HAVEN_CIMPORT_DEBUG" = Some "1" then
                  prerr_endline
                    (Printf.sprintf "[haven-cimport] %s\n%s" header source);
                if String.equal source "" then
                  { decls = []; diagnostics = List.rev !diagnostics_rev }
                else
                  let parsed =
                    Parser.parse_string
                      ~filename:(Printf.sprintf "<cimport:%s>" header)
                      source
                  in
                  {
                    decls = parsed.program.value.decls;
                    diagnostics = List.rev !diagnostics_rev;
                  }
              with
              | Failure message ->
                  add_diagnostic diagnostics_rev loc
                    (Printf.sprintf
                       "failed to parse generated Haven for cimport %S: %s"
                       header message);
                  { decls = []; diagnostics = List.rev !diagnostics_rev }
              | exn ->
                  let message = Printexc.to_string exn in
                  add_diagnostic diagnostics_rev loc
                    (Printf.sprintf
                       "failed to decode clang JSON for cimport %S: %s" header
                       message);
                  { decls = []; diagnostics = List.rev !diagnostics_rev })
          | Unix.WEXITED code ->
              add_diagnostic diagnostics_rev loc
                (Printf.sprintf
                   "clang failed while expanding cimport %S with exit code %d\n\
                    %s"
                   header code result.stderr);
              { decls = []; diagnostics = List.rev !diagnostics_rev }
          | Unix.WSIGNALED signal ->
              add_diagnostic diagnostics_rev loc
                (Printf.sprintf
                   "clang terminated with signal %d while expanding cimport %S"
                   signal header);
              { decls = []; diagnostics = List.rev !diagnostics_rev }
          | Unix.WSTOPPED signal ->
              add_diagnostic diagnostics_rev loc
                (Printf.sprintf
                   "clang stopped with signal %d while expanding cimport %S"
                   signal header);
              { decls = []; diagnostics = List.rev !diagnostics_rev })
