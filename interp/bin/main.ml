(* two: run a word of a Two program and print its answers.

   two FILE... --main MODULE.WORD [--input PATTERN | --input-file FILE] [--seed N] [--first N] [--quiet] [--no-index] [--stats]
   two --fmt FILE...      print the files in the standard layout
   two --check FILE...    report likely mistakes (doc/two.md §5.7) *)
open Twolib

let usage =
  "usage: two FILE... --main MODULE.WORD [--input PATTERN | --input-file FILE] [--seed N] [--first N] [--quiet] [--no-index] [--stats]\n       two --fmt FILE...\n       two --check FILE..."

let read_file f =
  let ic = open_in_bin f in
  let s = really_input_string ic (in_channel_length ic) in
  close_in ic;
  s

let () =
  let files = ref [] and main = ref None and input = ref "[]" in
  let seed = ref 0 and first = ref None and quiet = ref false and stats = ref false and fmt = ref false and check = ref false in
  let rec args = function
    | "--main" :: w :: rest -> main := Some w; args rest
    | "--input" :: p :: rest -> input := p; args rest
    | "--input-file" :: f :: rest -> input := read_file f; args rest
    | "--seed" :: n :: rest -> seed := int_of_string n; args rest
    | "--first" :: n :: rest -> first := Some (int_of_string n); args rest
    | "--quiet" :: rest -> quiet := true; args rest
    | "--no-index" :: rest -> Matcher.use_index := false; args rest
    | "--stats" :: rest -> stats := true; args rest
    | "--fmt" :: rest -> fmt := true; args rest
    | "--check" :: rest -> check := true; args rest
    | f :: rest when String.length f > 0 && f.[0] <> '-' -> files := f :: !files; args rest
    | [] -> ()
    | a :: _ -> prerr_endline ("unknown argument " ^ a); prerr_endline usage; exit 2
  in
  args (List.tl (Array.to_list Sys.argv));
  if !fmt then begin
    (try
       List.iter (fun f -> print_string (Format.program (Parser.parse_program (read_file f)))) (List.rev !files)
     with Lexer.Error (l, m) | Parser.Error (l, m) -> Printf.eprintf "line %d: %s\n" l m; exit 1);
    exit 0
  end;
  if !check then begin
    (try
       let prelude = Parser.parse_program Prelude.source in
       let decls = List.concat_map (fun f -> Parser.parse_program (read_file f)) (List.rev !files) in
       let prog, _ = Resolve.program ~prelude decls in
       let ws = Analyze.program prog in
       List.iter (fun (w : Analyze.warning) -> Printf.printf "%s: %s\n    %s\n" w.where w.msg w.at) ws;
       Printf.printf "%d warning%s\n" (List.length ws) (if List.length ws = 1 then "" else "s");
       exit (if ws = [] then 0 else 1)
     with
     | Lexer.Error (l, m) | Parser.Error (l, m) -> Printf.eprintf "line %d: %s\n" l m; exit 2
     | Resolve.Error m -> Printf.eprintf "error: %s\n" m; exit 2)
  end;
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
      match Build.build input_pat Build.SMap.empty with
      | Some o -> o
      | None -> failwith "the input must be a ground object (no variables, no two entries with one key)"
    in
    where := "--main";
    let word = Resolve.word tables (Parser.parse_word main) in
    where := "";
    let key = Hashtbl.hash ("two", !seed) in
    if Resolve.is_effect word.name then begin
      (* An effect word as the entry point: its effects are the output. *)
      match Eval.run prog (Syntax.Exe word) input_obj Build.SMap.empty key with
      | 0 ->
          flush stdout;
          Printf.eprintf "error: %s failed; the last step that failed was:\n    %s\n"
            (Syntax.word_key word) (Eval.last_failure ());
          exit 1
      | _ -> flush stdout
    end
    else
    Stream.iter ?limit:!first
      (fun (o, _) -> if not !quiet then print_endline (Obj.to_string o))
      (Eval.eval prog (Syntax.Exe word) input_obj Build.SMap.empty key);
    if !stats then Printf.eprintf "examined %d\n" !Matcher.examined
  with
  | Lexer.Error (l, m) | Parser.Error (l, m) ->
      Printf.eprintf "%s:%d: %s\n" !where l m; exit 1
  | Resolve.Error m -> Printf.eprintf "error: %s\n" m; exit 1
  | Eval.Runtime m -> Printf.eprintf "runtime error: %s\n" m; exit 1
  | Matcher.Flounder m -> Printf.eprintf "error: %s\n" m; exit 1
  | Obj.Unsupported m -> Printf.eprintf "unsupported: %s\n" m; exit 1
  | Failure m -> Printf.eprintf "error: %s\n" m; exit 1
