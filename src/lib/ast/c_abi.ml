(* The first supported C aggregate class is deliberately exact. Do not extend
   this to similarly sized records without checking the target ABI. *)
let supports_pair32 triple =
  match String.split_on_char '-' triple with
  | ("arm64" | "aarch64") :: components -> List.mem "apple" components
  | _ -> false

let is_pair32 = function [ Some 32; Some 32 ] -> true | _ -> false
