open Haven_token.Token
open Haven_core

type 'a node = {
  value : 'a;
  loc : Loc.t;
  (* Analysis identity is separate from the original diagnostic source span. *)
  analysis_scope : string option;
}

type identifier = string node
type unary_operator = Not | Negate | Complement

type binary_operator =
  | Add
  | Subtract
  | Multiply
  | Divide
  | Modulo
  | LeftShift
  | RightShift
  | IsEqual
  | NotEqual
  | LessThan
  | LessThanOrEqual
  | GreaterThan
  | GreaterThanOrEqual
  | BitwiseAnd
  | BitwiseXor
  | BitwiseOr
  | LogicAnd
  | LogicOr

type custom_type = { name : identifier }

type function_type_desc = {
  param_types : haven_type list;
  return_type : haven_type;
  vararg : bool;
}

and function_type = function_type_desc node
and array_type_desc = { element : haven_type; count : literal }
and array_type = array_type_desc node
and templated_type_desc = { outer : identifier; inner : haven_type list }
and templated_type = templated_type_desc node

and haven_type_desc =
  | NumericType of numeric_type
  | VecType of vec_type
  | MatrixType of mat_type
  | VecHoleType
  | MatrixHoleType
  | FloatType
  | F64Type
  | VoidType
  | StringType
  | CustomType of custom_type
  | CellType of haven_type
  | FunctionType of function_type
  | PointerType of haven_type
  | ManagedType of memory_kind * haven_type
  | ArrayType of array_type
  | TemplatedType of templated_type

and haven_type = haven_type_desc node
and program_desc = { decls : top_decl list }
and program = program_desc node

and top_decl_desc =
  | FDecl of function_decl
  | TDecl of type_decl
  | VDecl of var_decl
  | Import of string node
  | CImport of string node
  | Foreign of foreign

and top_decl = top_decl_desc node

and function_decl_desc = {
  visibility : Visibility.t;
  impure : bool;
  name : identifier;
  definition : block option;
  intrinsic : intrinsic option;
  params : param_list;
  return_type : haven_type option;
  vararg : bool;
}

and function_decl = function_decl_desc node

and var_decl_desc = {
  name : identifier;
  visibility : Visibility.t;
  is_mutable : bool;
  ty : haven_type;
  init_expr : expression option;
}

and var_decl = var_decl_desc node

and type_decl_desc = {
  name : identifier;
  visibility : Visibility.t;
  data : type_decl_data;
  construct : function_decl option;
  destruct : function_decl option;
}

and type_decl = type_decl_desc node

and type_decl_data =
  | TypeDeclAlias of haven_type
  | TypeDeclStruct of struct_decl
  | TypeDeclEnum of enum_decl
  | TypeDeclForward

and struct_lifecycle_desc = {
  constructor : identifier option;
  destructor : identifier option;
}

and struct_lifecycle = struct_lifecycle_desc node

and struct_decl_desc = {
  fields : struct_field list;
  lifecycle : struct_lifecycle option;
}

and enum_decl_desc = {
  generics : identifier list;
  variants : enum_variant list;
}

and struct_field_desc = { name : identifier; ty : haven_type }
and enum_variant_desc = { name : identifier; inner_tys : haven_type list }
and struct_decl = struct_decl_desc node
and enum_decl = enum_decl_desc node
and struct_field = struct_field_desc node
and enum_variant = enum_variant_desc node
and param_list_desc = { params : param list; vararg : bool }
and param_list = param_list_desc node
and param_desc = { name : identifier; ty : haven_type }
and param = param_desc node
and intrinsic_desc = { name : string node; types : haven_type list }
and intrinsic = intrinsic_desc node
and foreign_desc = { lib : string node; decls : function_decl list }
and foreign = foreign_desc node

and block_desc = {
  statements : statement list;
  result : expression option;
  (* Preserve result-producing bodies' control restrictions through specialization. *)
  fold_body : bool;
  map_body : bool;
}

and block = block_desc node
and compile_assert_desc = { cond : expression; message : string node }
and compile_assert = compile_assert_desc node

and statement_desc =
  | Expression of expression
  | Let of let_stmt
  | CompileAssert of compile_assert
  | Return of expression option
  | Defer of expression
  | Loop of loop_stmt
  | Break
  | Continue

and statement = statement_desc node

and let_stmt_desc = {
  mut : bool;
  ty : haven_type option;
  name : identifier;
  init_expr : expression;
}

and let_stmt = let_stmt_desc node
and iteration_hint_desc = KnownTripCount of int
and iteration_hint = iteration_hint_desc node

and loop_stmt_desc = {
  init : statement list;
  cond : expression;
  body : block;
  step : statement list;
  iteration_hint : iteration_hint option;
}

and loop_stmt = loop_stmt_desc node

and expression_desc =
  | Binary of binary
  | Unary of unary
  | Literal of literal
  | Block of block
  | Identifier of identifier
  | ToBool of expression
  | Initializer of init_list
  | As of as_expr
  | SizeExpr of expression
  | SizeType of haven_type
  | Nil
  | Zero
  | Fill of expression
  | Match of match_expr
  | Memory of memory_expr
  | ConstructAllocation of allocation_construct
  | Ref of expression
  | Load of expression
  | Call of call
  | Index of index
  | Field of field
  | Assign of write
  | Mutate of write

and memory_expr_desc = {
  op : memory_operation;
  operand : expression option;
  ty : haven_type option;
}

and memory_expr = memory_expr_desc node
and expression = expression_desc node

and allocation_construct_desc = {
  kind : memory_kind;
  failure : allocation_failure;
  ty : haven_type;
  args : expression list;
}

and allocation_construct = allocation_construct_desc node
and call_desc = { target : expression; params : expression list }
and call = call_desc node
and index_desc = { target : expression; index : expression }
and index = index_desc node
and field_desc = { target : expression; arrow : bool; field : identifier }
and field = field_desc node

and binary_desc = {
  left : expression;
  right : expression;
  op : binary_operator;
}

and binary = binary_desc node
and unary_desc = { inner : expression; op : unary_operator }
and unary = unary_desc node
and as_expr_desc = { target_type : haven_type; inner : expression }
and as_expr = as_expr_desc node
and write_desc = { target : expression; value : expression }
and write = write_desc node
and match_expr_desc = { expr : expression; arms : match_arm list }
and match_expr = match_expr_desc node

and match_pattern_desc =
  | PatternDefault
  | PatternLiteral of literal
  | PatternEnum of pattern_enum

and match_pattern = match_pattern_desc node
and pattern_binding_desc = BindingIgnored | BindingNamed of identifier
and pattern_binding = pattern_binding_desc node

and pattern_enum_desc = {
  enum_name : identifier option;
  enum_variant : identifier;
  binding : pattern_binding list;
}

and pattern_enum = pattern_enum_desc node
and match_arm_desc = { pattern : match_pattern; expr : expression }
and match_arm = match_arm_desc node
and init_list_desc = { exprs : expression list }
and init_list = init_list_desc node

and literal_desc =
  | Integer of int
  | Bool of bool
  | Float of float
  | String of string
  | Char of char
  | Matrix of mat_literal
  | Vector of vec_literal
  | Enum of enum_literal

and literal = literal_desc node
and mat_literal_desc = { rows : expression list }
and vec_literal_desc = { elements : expression list }
and mat_literal = mat_literal_desc node
and vec_literal = vec_literal_desc node

and enum_literal_desc = {
  enum_name : identifier;
  enum_variant : identifier;
  types : haven_type list;
  wrapped : expression list;
}

and enum_literal = enum_literal_desc node
and parsed_program = { program : program }
