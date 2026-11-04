(* two: run a word of a Two program and print its answers.

   two FILE... --main MODULE.WORD [--input PATTERN] [--seed N] [--first N] [--raw] [--quiet] *)
open Twolib

let usage =
  "usage: two FILE... --main MODULE.WORD [--input PATTERN] [--seed N] [--first N] [--raw] [--quiet]"

let read_file f =
  let ic = open_in_bin f in
  let s = really_input_string ic (in_channel_length ic) in
  close_in ic;
  s

let () =
  let files = ref [] and main = ref None and input = ref "[]" in
  let seed = ref 0 and first = ref None and quiet = ref false in
  let rec args = function
    | "--main" :: w :: rest -> main := Some w; args rest
    | "--input" :: p :: rest -> input := p; args rest
    | "--seed" :: n :: rest -> seed := int_of_string n; args rest
    | "--first" :: n :: rest -> first := Some (int_of_string n); args rest
    | "--raw" :: rest -> Obj.raw := true; args rest
    | "--quiet" :: rest -> quiet := true; args rest
    | f :: rest when String.length f > 0 && f.[0] <> '-' -> files := f :: !files; args rest
    | [] -> ()
    | a :: _ -> prerr_endline ("unknown argument " ^ a); prerr_endline usage; exit 2
  in
  args (List.tl (Array.to_list Sys.argv));
  let main = match !main with Some m -> m | None -> prerr_endline usage; exit 2 in
  let where = ref "" in
  try
    let prelude = (where := "prelude"; Parser.parse_program Prelude.source) in
    let decls =
      List.concat_map (fun f -> where := f; Parser.parse_program (read_file f)) (List.rev !files)
    in
    where := "";
    let prog, tables = Resolve.program ~prelude decls in
    where := "--input";
    let input_pat = Resolve.pattern tables (Parser.parse_pattern !input) in
    let input_obj =
      match Eval.build input_pat Matcher.SMap.empty with
      | Some o -> o
      | None -> failwith "the input must be a ground object"
    in
    where := "--main";
    let word = Resolve.word tables (Parser.parse_word main) in
    where := "";
    let key = Hashtbl.hash ("two", !seed) in
    Stream.iter ?limit:!first
      (fun (o, _) -> if not !quiet then print_endline (Obj.to_string o))
      (Eval.eval prog (Syntax.Exe word) input_obj Matcher.SMap.empty key)
  with
  | Lexer.Error (l, m) | Parser.Error (l, m) ->
      Printf.eprintf "%s:%d: %s\n" !where l m; exit 1
  | Resolve.Error m -> Printf.eprintf "error: %s\n" m; exit 1
  | Eval.Runtime m -> Printf.eprintf "runtime error: %s\n" m; exit 1
  | Obj.Unsupported m -> Printf.eprintf "unsupported: %s\n" m; exit 1
  | Failure m -> Printf.eprintf "error: %s\n" m; exit 1
