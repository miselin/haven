%{
    open Haven_core.Visibility
    open Haven_cst.Cst

    let mk_loc start_pos end_pos value = with_location ~start_pos ~end_pos value
    let mk_id text start_pos end_pos = mk_loc start_pos end_pos text
    let mk_expr start_pos end_pos desc = mk_loc start_pos end_pos desc
    let mk_binary start_pos end_pos op left right =
      let bin = mk_expr start_pos end_pos { left; right; op } in
      mk_expr start_pos end_pos (Binary bin)
    let mk_unary start_pos end_pos op inner =
      mk_expr start_pos end_pos (Unary (mk_expr start_pos end_pos { inner; op }))
%}

%token <string> IDENT
%token <Haven_token.Token.numeric_type> NUMERIC_TYPE
%token <Haven_token.Token.vec_type> VEC_TYPE
%token <Haven_token.Token.mat_type> MAT_TYPE
%token VEC_HOLE_TYPE MAT_HOLE_TYPE
%token FLOAT_TYPE F64_TYPE VOID_TYPE STR_TYPE
%token ASSERT_DIRECTIVE
%token <int> INT_LIT
%token <float> FLOAT_LIT
%token <int> HEX_LIT OCT_LIT BIN_LIT
%token <string> STRING_LIT
%token <char> CHAR_LIT
%token ARROW FATARROW SCOPE WALRUS
%token LOGIC_AND LOGIC_OR EQEQ BANGEQ LE GE
%token LSHIFT RSHIFT LPAREN RPAREN LBRACE RBRACE LBRACKET RBRACKET
%token LT GT COMMA DOT SEMICOLON COLON STAR CARET
%token PLUS MINUS SLASH PERCENT EQUAL AMP PIPE BANG TILDE UNDERSCORE
%token EOF

(* Main keywords *)
%token PUB MODULE FN MUT IF ELSE LET WHILE UNTIL BREAK CONTINUE MATCH AS ITER
%token LIST FILL MAP
%token LOAD RET STRUCT TYPE NIL ZERO DEFER IMPURE ENUM IMPORT CIMPORT SIZE
%token NEW GC RC WEAK FREE MOVE UNSAFE DOWNGRADE UPGRADE GC_COLLECT
%token INTRINSIC FOREIGN DATA STATE VEC MAT FUNCTION
%token VAFUNCTION CELL REF EXTEND WITH CONSTRUCT DESTRUCT FOLD EACH OF

(* Operator precedence table *)
%nonassoc ALLOCATION
%left LOGIC_OR
%left LOGIC_AND
%left BITWISE_OR
%left BITWISE_XOR CARET
%left BITWISE_AND
%left EQEQ BANGEQ
%left LT GT LE GE
%left LSHIFT RSHIFT
%left PLUS MINUS
%left STAR SLASH PERCENT
%nonassoc UMINUS BANG TILDE

%start <program> program
%type <block> block
%type <block_item list> block_items
%type <struct_field> struct_field
%%

program: decls=top_decl+ EOF { mk_loc $startpos $endpos { decls } } ;

(** TOP-LEVEL CONSTRUCTS **)

top_decl:
  | b=visibility_block { mk_loc $startpos $endpos (VisibilityBlock b) }
  | d=fn_definition { mk_loc $startpos $endpos (FDecl d) }
  | d=fn_forward_decl { mk_loc $startpos $endpos (FDecl d) }
  | i=import_decl { mk_loc $startpos $endpos (Import i) }
  | i=cimport_decl { mk_loc $startpos $endpos (CImport i) }
  | f=foreign_decl { mk_loc $startpos $endpos (Foreign f) }
  | t=type_decl { mk_loc $startpos $endpos (TDecl t) }
  | e=extend_decl { mk_loc $startpos $endpos (Extend e) }
  | v=global_decl { mk_loc $startpos $endpos (VDecl v) }
  ;

visibility_block:
  v=visibility LBRACE ds=top_decl* RBRACE
    { mk_loc $startpos $endpos { visibility = v; decls = ds } }
  ;

import_decl: IMPORT i=STRING_LIT SEMICOLON { mk_id i $startpos(i) $endpos(i) } ;
cimport_decl: CIMPORT i=STRING_LIT SEMICOLON { mk_id i $startpos(i) $endpos(i) } ;

foreign_decl:
  FOREIGN l=STRING_LIT LBRACE d=fn_forward_decl* RBRACE
    { mk_loc $startpos $endpos { lib = mk_id l $startpos(l) $endpos(l); decls = d } }
  ;

fn_definition:
  f=fn_header b=block
    { let header = f.value in mk_loc $startpos $endpos { header with definition = Some b } }
  | f=fn_header EQUAL e=expr SEMICOLON
    { let item = mk_loc $startpos(e) $endpos(e) (BlockExpression e) in
      let body = mk_loc $startpos(e) $endpos(e) { items = [item] } in
      let header = f.value in
      mk_loc $startpos $endpos { header with definition = Some body; expression_body = true } }
  ;

fn_forward_decl:
  f=fn_header i=option(fn_intrinsic) SEMICOLON
    { let header = f.value in mk_loc $startpos $endpos { header with intrinsic = i } }
  ;

fn_header:
  visibility=visibility_opt impure=boption(IMPURE) FN name=function_identifier LPAREN p=params RPAREN rt=return_type?
    { mk_loc $startpos $endpos { visibility; impure; name; definition = None; expression_body = false; intrinsic = None; params = p; return_type = rt; vararg = p.value.vararg } }
  ;
return_type: ARROW t=haven_type { t } ;

fn_intrinsic:
  INTRINSIC n=STRING_LIT t=separated_list(COMMA, haven_type)
    { mk_loc $startpos $endpos { name = mk_id n $startpos(n) $endpos(n); types = t } }
  ;

params:
  | p=fixed_params { mk_loc $startpos $endpos { params = p; vararg = false } }
  | p=vararg_params { mk_loc $startpos $endpos { params = p; vararg = true } }
  | STAR { mk_loc $startpos $endpos { params = []; vararg = true } }
  | { mk_loc $startpos $endpos { params = []; vararg = false } }
  ;
fixed_params:
  | p=param { [p] }
  | p=param COMMA ps=fixed_params { p :: ps }
  ;
vararg_params:
  | p=param COMMA STAR { [p] }
  | p=param COMMA ps=vararg_params { p :: ps }
  ;

param: t=haven_type n=identifier { mk_loc $startpos $endpos { name = n; ty = t } } ;

type_decl:
  | visibility=visibility_opt TYPE i=identifier EQUAL t=type_defn SEMICOLON { mk_loc $startpos $endpos { name = i; visibility; data = t } }
  | visibility=visibility_opt TYPE i=identifier SEMICOLON { mk_loc $startpos $endpos { name = i; visibility; data = TypeDeclForward } }
  ;
extend_decl:
  EXTEND i=identifier WITH LBRACE items=list(extend_item) RBRACE
    { mk_loc $startpos $endpos { target = i; items } }
  ;
extend_item:
  | CONSTRUCT b=block {
      let construct : lifecycle_construct_desc = { params = []; body = b } in
      mk_loc $startpos $endpos (ExtendConstruct (mk_loc $startpos $endpos construct))
    }
  | CONSTRUCT LPAREN ps=separated_list(COMMA, param) RPAREN b=block {
      let construct : lifecycle_construct_desc = { params = ps; body = b } in
      mk_loc $startpos $endpos (ExtendConstruct (mk_loc $startpos $endpos construct))
    }
  | DESTRUCT b=block { mk_loc $startpos $endpos (ExtendDestruct b) }
  ;
type_defn:
  | t=haven_type { TypeDeclAlias t }
  | s=struct_decl { TypeDeclStruct s }
  | e=enum_decl { TypeDeclEnum e }
  ;

struct_decl: STRUCT LBRACE f=list(struct_field) RBRACE { mk_loc $startpos $endpos { fields = f } } ;
struct_field: t=haven_type n=field_identifier SEMICOLON {
    let field : struct_field_desc = { name = n; ty = t } in
    mk_loc $startpos $endpos field
} ;

enum_decl: ENUM g=enum_generics? LBRACE v=separated_nonempty_list(COMMA, enum_variant) RBRACE { mk_loc $startpos $endpos { generics = Option.value ~default:[] g; variants = v } } ;
enum_generics: g=delimited(LT, separated_list(COMMA, identifier), GT) { g } ;
enum_variant: i=identifier t=option(enum_wrapped_type) { mk_loc $startpos $endpos { name = i; inner_tys = Option.value ~default:[] t }} ;
enum_wrapped_type: LPAREN ts=separated_nonempty_list(COMMA, haven_type) RPAREN { ts } ;

global_decl: visibility=visibility_opt d=global_decl_inner SEMICOLON { mk_loc $startpos $endpos { d.value with visibility } } ;
global_decl_inner:
  | DATA b=global_decl_binding { b }
  | STATE b=global_decl_binding { mk_loc $startpos $endpos { b.value with is_mutable = true } }
  ;
global_decl_binding: t=haven_type n=identifier e=option(bind_expr) {
    mk_loc $startpos $endpos { name = n; visibility = File; is_mutable = false; ty = t; init_expr = e }
} ;

visibility_opt:
  | v=visibility { v }
  | { File }
  ;

visibility:
  | PUB LPAREN MODULE RPAREN { Module }
  | PUB { External }
  ;
bind_expr:
  | EQUAL i=init { mk_expr $startpos(i) $endpos(i) (Initializer i) }
  | EQUAL e=expr { e }
  ;

block: LBRACE b=block_items { mk_loc $startpos $endpos { items = b } } ;
block_items:
  | RBRACE { [] }
  | s=stmt b=block_items { mk_loc $startpos(s) $endpos(s) (BlockStatement s) :: b }
  | e=expr RBRACE { [mk_loc $startpos(e) $endpos(e) (BlockExpression e)] }
  ;

(** STATEMENTS **)

stmt: s=stmt_inner SEMICOLON { mk_loc $startpos $endpos s } ;
stmt_inner:
  | LET m=boption(MUT) n=identifier EQUAL e=expr { Let (mk_loc $startpos $endpos { mut = m; name = n; ty = None; init_expr = e; }) }
  | LET m=boption(MUT) t=haven_type n=identifier EQUAL i=init {
      Let (mk_loc $startpos $endpos { mut = m; name = n; ty = Some t; init_expr = mk_expr $startpos(i) $endpos(i) (Initializer i); })
    }
  | LET m=boption(MUT) t=haven_type n=identifier EQUAL e=expr { Let (mk_loc $startpos $endpos { mut = m; name = n; ty = Some t; init_expr = e; }) }
  | ASSERT_DIRECTIVE c=expr COMMA m=STRING_LIT {
      CompileAssert (mk_loc $startpos $endpos { cond = c; message = mk_id m $startpos(m) $endpos(m) })
    }
  | RET e=option(expr) { Return e }
  | DEFER e=expr { Defer e }
  | ITER EACH v=identifier OF r=iter_range b=block { Iter (mk_loc $startpos $endpos { range = r; var = v; body = b }) }
  | ITER EACH var=identifier OF source=expr index=option(iter_index) body=block
      { Foreach (mk_loc $startpos $endpos ({ source; var; index; body } : foreach_stmt_desc)) }
  | ITER r=iter_range v=identifier b=block { Iter (mk_loc $startpos $endpos { range = r; var = v; body = b }) }
  | ITER source=expr var=identifier index=option(preceded(COMMA, identifier)) body=block
      { Foreach (mk_loc $startpos $endpos ({ source; var; index; body } : foreach_stmt_desc)) }
  | WHILE c=expr b=block { While (mk_loc $startpos $endpos { cond = c; body = b }) }
  | UNTIL c=expr b=block { While (mk_loc $startpos $endpos { cond = mk_unary $startpos(c) $endpos(c) Not c; body = b }) }
  | BREAK { Break }
  | CONTINUE { Continue }
  | e=expr { Expression e }
  | { Empty }
  ;

(* Contextual words: indexed and by remain ordinary identifiers elsewhere. *)
iter_index:
  | indexed=IDENT by=IDENT name=identifier {
      if indexed <> "indexed" || by <> "by" then (
        let pos = $startpos(indexed) in
        failwith (Printf.sprintf "parse error: expected indexed by at %s:%d:%d"
          pos.Lexing.pos_fname pos.Lexing.pos_lnum
          (pos.Lexing.pos_cnum - pos.Lexing.pos_bol + 1)));
      name
    }
  ;

iter_range: s=expr COLON e=expr i=option(iter_incr) { mk_loc $startpos $endpos { range_start = s; range_end = e; range_incr = i } } ;
iter_incr: COLON e=expr { e }

(** EXPRESSIONS **)

(*
 * Splitting the expr grammar is a bit ugly but it enables expressions in contexts where a Boolean operator
 * doesn't make as much sense. For example, Vec<1.0, 2.0, 3.0>. The trailing > is never going to be relational,
 * and it's rare to need something like Vec<1 > 2> - which can be simply written Vec<(1 < > 2)>.
 *)
expr:
  | l=expr EQUAL r=expr { mk_binary $startpos $endpos Assign l r }
  | l=expr WALRUS r=expr { mk_binary $startpos $endpos Mutate l r }
  | l=expr PLUS r=expr { mk_binary $startpos $endpos Add l r }
  | l=expr MINUS r=expr { mk_binary $startpos $endpos Subtract l r }
  | l=expr STAR r=expr { mk_binary $startpos $endpos Multiply l r }
  | l=expr SLASH r=expr { mk_binary $startpos $endpos Divide l r }
  | l=expr PERCENT r=expr { mk_binary $startpos $endpos Modulo l r }
  | l=expr AMP r=expr %prec BITWISE_AND { mk_binary $startpos $endpos BitwiseAnd l r }
  | l=expr CARET r=expr %prec BITWISE_XOR { mk_binary $startpos $endpos BitwiseXor l r }
  | l=expr PIPE r=expr %prec BITWISE_OR { mk_binary $startpos $endpos BitwiseOr l r }
  | l=expr LSHIFT r=expr { mk_binary $startpos $endpos LeftShift l r }
  | l=expr RSHIFT r=expr { mk_binary $startpos $endpos RightShift l r }
  | l=expr EQEQ r=expr { mk_binary $startpos $endpos IsEqual l r }
  | l=expr BANGEQ r=expr { mk_binary $startpos $endpos NotEqual l r }
  | l=expr LOGIC_AND r=expr { mk_binary $startpos $endpos LogicAnd l r }
  | l=expr LOGIC_OR r=expr { mk_binary $startpos $endpos LogicOr l r }
  | l=expr LT r=expr { mk_binary $startpos $endpos LessThan l r }
  | l=expr LE r=expr { mk_binary $startpos $endpos LessThanOrEqual l r }
  | l=expr GT r=expr { mk_binary $startpos $endpos GreaterThan l r }
  | l=expr GE r=expr { mk_binary $startpos $endpos GreaterThanOrEqual l r }
  | u=unary { u }

allocation_kind:
  | { Manual }
  | GC { Gc }
  | RC { Rc }
  ;

allocation_failure:
  | { ReturnNil }
  | BANG { Abort }
  ;

memory_operand:
  | e=expr AS id=identifier { (e, None, id) }

unsafe_memory_operand:
  | operand=memory_operand { operand }
  | e=expr AS t=haven_type id=identifier { (e, Some t, id) }
  ;

unary:
  | kind=allocation_kind NEW failure=allocation_failure t=haven_type LPAREN args=expr_seq RPAREN { let target = mk_expr $startpos $endpos(t) (Memory (mk_loc $startpos $endpos(t) { op = Allocate (kind, failure); operand = None; ty = Some t })) in mk_expr $startpos $endpos (Call (mk_loc $startpos $endpos { target; params = args })) }
  | kind=allocation_kind NEW failure=allocation_failure LPAREN e=expr RPAREN { mk_expr $startpos $endpos (Memory (mk_loc $startpos $endpos { op = Allocate (kind, failure); operand = Some e; ty = None })) }
  | kind=allocation_kind NEW failure=allocation_failure t=haven_type %prec ALLOCATION { mk_expr $startpos $endpos (Memory (mk_loc $startpos $endpos { op = Allocate (kind, failure); operand = None; ty = Some t })) }
  | MOVE e=unary { mk_expr $startpos $endpos (Memory (mk_loc $startpos $endpos { op = Move; operand = Some e; ty = None })) }
  | FREE e=unary { mk_expr $startpos $endpos (Memory (mk_loc $startpos $endpos { op = Free; operand = Some e; ty = None })) }
  | DOWNGRADE e=unary { mk_expr $startpos $endpos (Memory (mk_loc $startpos $endpos { op = Downgrade; operand = Some e; ty = None })) }
  | UPGRADE e=unary { mk_expr $startpos $endpos (Memory (mk_loc $startpos $endpos { op = Upgrade; operand = Some e; ty = None })) }
  | FILL e=unary { mk_expr $startpos $endpos (Fill e) }
  | BANG i=unary { mk_unary $startpos $endpos Not i }
  | MINUS i=unary %prec UMINUS { mk_unary $startpos $endpos Negate i }
  | TILDE i=unary { mk_unary $startpos $endpos Complement i }
  | REF e=unary { mk_expr $startpos $endpos (Ref e) }
  | LOAD e=unary { mk_expr $startpos $endpos (Load e) }
  | p=postfix { p }
  ;

postfix:
  | p=postfix LPAREN e=expr_seq RPAREN { mk_expr $startpos $endpos (Call (mk_loc $startpos $endpos { target = p; params = e })) }
  | p=postfix LBRACKET e=expr RBRACKET { mk_expr $startpos $endpos (Index (mk_loc $startpos $endpos { target = p; index = e })) }
  | p=postfix DOT i=field_identifier { mk_expr $startpos $endpos (Field (mk_loc $startpos $endpos { target = p; arrow = false; field = i })) }
  | p=postfix ARROW i=field_identifier { mk_expr $startpos $endpos (Field (mk_loc $startpos $endpos { target = p; arrow = true; field = i })) }
  | p=primary { p }

expr_seq: exprs=separated_list(COMMA, expr) { exprs } ;

primary:
  | l=literal { mk_expr $startpos $endpos (Literal l) }
  | i=init { mk_expr $startpos $endpos (Initializer i) }
  | b=block { mk_expr $startpos $endpos (Block b) }
  | m=map_expr { mk_expr $startpos $endpos (Map m) }
  | f=fold_expr { mk_expr $startpos $endpos (Fold f) }
  | LPAREN e=expr RPAREN { mk_expr $startpos $endpos (ParenthesizedExpression e) }
  | i=identifier { mk_expr $startpos $endpos (Identifier i) }
  | i=if_expr { mk_expr $startpos $endpos (If i) }
  | m=match_expr { mk_expr $startpos $endpos (Match m) }
  | GC_COLLECT LPAREN RPAREN { mk_expr $startpos $endpos (Memory (mk_loc $startpos $endpos { op = Collect; operand = None; ty = None })) }
  | WITH leases=separated_nonempty_list(COMMA, memory_operand) body=block { mk_expr $startpos $endpos (With (mk_loc $startpos $endpos { unsafe = false; leases; body })) }
  | UNSAFE WITH leases=separated_nonempty_list(COMMA, unsafe_memory_operand) body=block { mk_expr $startpos $endpos (With (mk_loc $startpos $endpos { unsafe = true; leases; body })) }
  | AS LT t=haven_type GT LPAREN e=expr RPAREN { mk_expr $startpos $endpos (As (mk_loc $startpos $endpos { target_type = t; inner = e })) }
  | SIZE LT t=haven_type GT { mk_expr $startpos $endpos (SizeType t) }
  | SIZE LPAREN e=expr RPAREN { mk_expr $startpos $endpos (SizeExpr e) }
  | NIL { mk_expr $startpos $endpos Nil }
  | ZERO { mk_expr $startpos $endpos Zero }
  ;

init: LBRACE exprs=separated_nonempty_list(COMMA, expr) RBRACE { mk_loc $startpos $endpos { exprs } } ;

(** COMPLEX EXPRESSIONS **)

map_expr:
  | MAP EACH var=identifier OF source=expr index=option(iter_index) body=block {
      mk_loc $startpos $endpos ({ source; var; index; body } : foreach_stmt_desc)
    }
  ;

fold_expr:
  | FOLD EACH var=identifier OF source=expr WITH binding=fold_binding body=block {
      let accumulator_type, accumulator, seed = binding in
      mk_loc $startpos $endpos { source; var; accumulator; accumulator_type; seed; body }
    }
  ;

fold_binding:
  | accumulator=identifier EQUAL seed=expr { None, accumulator, seed }
  | ty=haven_type accumulator=identifier EQUAL seed=expr { Some ty, accumulator, seed }
  ;

if_expr: IF c=expr t=block e=option(else_expr) { mk_loc $startpos $endpos { cond = c; then_block = t; else_block = e } } ;
else_expr:
  | ELSE e=if_expr { ElseIf e }
  | ELSE b=block { Else b }
  ;

match_expr: MATCH e=expr LBRACE a=separated_nonempty_list(COMMA, match_arm) RBRACE { mk_loc $startpos $endpos { expr = e; arms = a } } ;
match_arm: p=pattern FATARROW e=expr { mk_loc $startpos $endpos { pattern = p; expr = e } } ;

pattern:
  | UNDERSCORE { mk_loc $startpos $endpos PatternDefault }
  | l=literal { mk_loc $startpos $endpos (PatternLiteral l) }
  | v=identifier p=pattern_unwrap { mk_loc $startpos $endpos (PatternEnum (mk_loc $startpos $endpos { enum_name = None; enum_variant = v; binding = p })) }
  | e=identifier SCOPE v=identifier p=pattern_unwrap { mk_loc $startpos $endpos (PatternEnum (mk_loc $startpos $endpos { enum_name = Some e; enum_variant = v; binding = p })) }
  ;
pattern_unwrap:
  | LPAREN b=separated_nonempty_list(COMMA, pattern_binding) RPAREN { b }
  | { [] }
  ;
pattern_binding:
  | UNDERSCORE { mk_loc $startpos $endpos BindingIgnored }
  | i=identifier { mk_loc $startpos $endpos (BindingNamed i) }
  ;

(** LITERALS **)

literal:
  | n=integer_literal { n }
  | i=noninteger_literal { i }

integer_literal:
  | i=HEX_LIT { mk_loc $startpos $endpos (HexInt i) }
  | i=OCT_LIT { mk_loc $startpos $endpos (OctInt i) }
  | i=BIN_LIT { mk_loc $startpos $endpos (BinInt i) }
  | i=INT_LIT { mk_loc $startpos $endpos (DecInt i) }

noninteger_literal:
  | f=FLOAT_LIT { mk_loc $startpos $endpos (Float f) }
  | s=STRING_LIT { mk_loc $startpos $endpos (String s) }
  | c=CHAR_LIT { mk_loc $startpos $endpos (Char c) }
  | m=mat_literal { mk_loc $startpos $endpos (Matrix m) }
  | v=vec_literal { mk_loc $startpos $endpos (Vector v) }
  | e=enum_literal { mk_loc $startpos $endpos (Enum e) }
  ;

mat_literal: MAT LT rows=separated_nonempty_list(COMMA, unary) GT { mk_loc $startpos $endpos { rows } } ;
vec_literal: VEC u=delimited(LT, separated_nonempty_list(COMMA, unary), GT) { mk_loc $startpos $endpos { elements = u } } ;

enum_literal:
  | e=identifier SCOPE v=identifier { mk_loc $startpos $endpos { enum_name = e; enum_variant = v; types = [] } }
  | e=identifier SCOPE t=contained_type_list SCOPE v=identifier { mk_loc $startpos $endpos { enum_name = e; enum_variant = v; types = t } }
  ;

contained_type_list: t=delimited(LT, separated_nonempty_list(COMMA, haven_type), GT) { t } ;

function_identifier:
  | id=identifier { id }
  | FREE { mk_id "free" $startpos $endpos }
  ;

identifier:
  | i=IDENT { mk_id i $startpos $endpos }
  | RC { mk_id "rc" $startpos $endpos }
  | GC { mk_id "gc" $startpos $endpos }
  | WEAK { mk_id "weak" $startpos $endpos }
  | LIST { mk_id "list" $startpos $endpos }
  ;

field_identifier:
  | i=identifier { i }
  | SIZE { mk_id "size" $startpos $endpos }
  | STATE { mk_id "state" $startpos $endpos }
  | MAP { mk_id "map" $startpos $endpos }
  | DATA { mk_id "data" $startpos $endpos }
  ;

(** TYPES **)

haven_type:
  | GC t=type_primary STAR { mk_loc $startpos $endpos (ManagedType (Gc, t)) }
  | RC t=type_primary STAR { mk_loc $startpos $endpos (ManagedType (Rc, t)) }
  | WEAK RC t=type_primary STAR { mk_loc $startpos $endpos (ManagedType (WeakRc, t)) }
  | t=type_primary { t }
  | t=haven_type STAR { mk_loc $startpos $endpos (PointerType t) }
  | t=haven_type LBRACKET c=integer_literal RBRACKET { mk_loc $startpos $endpos (ArrayType (mk_loc $startpos $endpos { element = t; count = c })) }
  ;

(* Bare named BOX operands follow the value-expression path; lowering resolves
   registered type names there. Builtin and structural types retain the explicit
   type path. Avoid two identifier reductions at fold's WITH boundary. *)
type_primary:
  | t=non_named_type_primary { t }
  | i=IDENT { mk_loc $startpos $endpos (CustomType { name = mk_id i $startpos(i) $endpos(i); }) }
  ;

non_named_type_primary:
  | LIST t=type_primary {
      mk_loc $startpos $endpos (TemplatedType (mk_loc $startpos $endpos { outer = mk_id "list" $startpos $endpos; inner = [t] }))
    }
  | t=builtin_type { t }
  | CELL LT t=haven_type GT { mk_loc $startpos $endpos (CellType t) }
  | FUNCTION LT LPAREN p=separated_list(COMMA, haven_type) RPAREN ARROW r=haven_type GT {
    mk_loc $startpos $endpos (FunctionType (mk_loc $startpos $endpos { param_types = p; return_type = r; vararg = false; }))
    }
  | VAFUNCTION LT LPAREN p=separated_list(COMMA, haven_type) RPAREN ARROW r=haven_type GT {
    mk_loc $startpos $endpos (FunctionType (mk_loc $startpos $endpos { param_types = p; return_type = r; vararg = true; }))
    }
  | o=identifier SCOPE LT i=separated_nonempty_list(COMMA, haven_type) GT { mk_loc $startpos $endpos (TemplatedType (mk_loc $startpos $endpos { outer = o; inner = i; })) }
  ;

builtin_type:
  | t=NUMERIC_TYPE { mk_loc $startpos $endpos (NumericType t) }
  | t=VEC_TYPE { mk_loc $startpos $endpos (VecType t) }
  | t=MAT_TYPE { mk_loc $startpos $endpos (MatrixType t) }
  | VEC_HOLE_TYPE { mk_loc $startpos $endpos VecHoleType }
  | MAT_HOLE_TYPE { mk_loc $startpos $endpos MatrixHoleType }
  | FLOAT_TYPE { mk_loc $startpos $endpos FloatType }
  | F64_TYPE { mk_loc $startpos $endpos F64Type }
  | VOID_TYPE { mk_loc $startpos $endpos VoidType }
  | STR_TYPE { mk_loc $startpos $endpos StringType }
  ;
