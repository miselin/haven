(* The supported C aggregate classes are deliberately exact. Do not extend
   this to similarly sized records without checking the target ABI. *)
let supports_aggregates triple =
  match String.split_on_char '-' triple with
  | ("arm64" | "aarch64") :: components -> List.mem "apple" components
  | _ -> false

type field = Integer of int | Double | Record of field list | Other
type coercion = Identity | I64 | I64_pair | Double_array of int | Indirect

type plan = {
  argument : coercion;
  result : coercion;
  size : int64;
  align : int;
}

(* Each logical parameter occupies one LLVM argument. Indirect results instead
   use a hidden sret parameter; HFA results retain their logical type. *)
let aggregate_plan triple fields =
  if not (supports_aggregates triple) then None
  else
    match fields with
    | [ Integer 32; Integer 32 ] ->
        Some { argument = I64; result = I64; size = 8L; align = 4 }
    | [ Integer 64; Integer 64 ] ->
        Some { argument = I64_pair; result = I64_pair; size = 16L; align = 8 }
    | [ Double; Double ] ->
        Some
          {
            argument = Double_array 2;
            result = Identity;
            size = 16L;
            align = 8;
          }
    | [ Double; Double; Double; Double ] ->
        Some
          {
            argument = Double_array 4;
            result = Identity;
            size = 32L;
            align = 8;
          }
    | [ Double; Double; Double; Double; Double; Double ] ->
        Some { argument = Indirect; result = Indirect; size = 48L; align = 8 }
    | [ Record [ Double; Double ]; Record [ Double; Double ] ] ->
        Some
          {
            argument = Double_array 4;
            result = Identity;
            size = 32L;
            align = 8;
          }
    | _ -> None
