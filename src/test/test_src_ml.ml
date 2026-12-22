let suites =
  [
    ("parser", Test_parser.run);
    ("pipeline", Test_pipeline.run);
    ("typing", Test_typing_semantics.run);
    ("ownership", Test_ownership.run);
    ("purity", Test_purity.run);
    ("imports", Test_imports.run);
    ("llvm", Test_llvm_ir.run);
    ("memory", Test_memory.run);
    ("collections", Test_collections.run);
    ("ffi", Test_ffi.run);
    ("pair-abi", Test_pair_abi.run);
    ("native", Test_rc.run);
  ]

let () =
  let requested = Array.to_list Sys.argv |> List.tl in
  List.iter
    (fun name ->
      if not (List.mem_assoc name suites) then
        failwith ("unknown test suite: " ^ name))
    requested;
  List.iter
    (fun (name, run) ->
      if requested = [] || List.mem name requested then run ())
    suites
