(* two: run a word of a Two program and print its answers.

   two FILE... --main MODULE.WORD [--input PATTERN | --input-file FILE] [--root DIR] [--seed TEXT] [--first N] [--quiet] [--no-index] [--stats] [-- ARG...]
   two --fmt FILE...      print the files in the standard layout
   two --check FILE...    report likely mistakes (doc/two.md §5.7)
   two --effects FILE...  print each word's inferred effect *)

let usage =
  "usage: two FILE... --main MODULE.WORD [--input PATTERN | --input-file FILE] [--root DIR] [--seed TEXT] [--first N] [--quiet] [--no-index] [--stats] [-- ARG...]\n       two --fmt FILE...\n       two --check FILE...\n       two --effects FILE..."

let read_file f =
  (* to the end, so that a pipe (/dev/stdin) works too *)
  let ic = open_in_bin f in
  let b = Buffer.create 65536 in
  (try while true do Buffer.add_channel b ic 1 done with End_of_file -> ());
  close_in ic;
  Buffer.contents b

(* [embedded]: a compiled program's modules (path, text) and its entry word;
   it takes no files on the command line. *)
let main ?embedded () =
  (* search makes many short-lived suspensions: a larger young generation
     keeps most of them from being promoted *)
  Gc.set { (Gc.get ()) with Gc.minor_heap_size = 4_000_000; space_overhead = 200 };
  let files = ref [] and main = ref None and input = ref "[]" in
  let compile = ref false and report = ref false in
  let preset = match embedded with
    | Some (mods, entry) ->
        List.iter (fun (path, text) -> Hashtbl.replace Load.embedded (Syntax.path_key path) text) mods;
        main := entry;
        List.map fst mods
    | None -> [] in
  let seed = ref "0" and first = ref None and quiet = ref false and stats = ref false and fmt = ref false and check = ref false and effects = ref false and cover = ref None and root = ref None in
  let rec args = function
    | "--main" :: w :: rest -> main := Some w; args rest
    | "--input" :: p :: rest -> input := p; args rest
    | "--input-file" :: f :: rest -> input := read_file f; args rest
    | "--seed" :: n :: rest -> seed := n; args rest
    | "--first" :: n :: rest -> first := Some (int_of_string n); args rest
    | "--quiet" :: rest -> quiet := true; args rest
    | "--no-index" :: rest -> Matcher.use_index := false; args rest
    | "--stats" :: rest -> stats := true; args rest
    | "--fmt" :: rest -> fmt := true; args rest
    | "--check" :: rest -> check := true; args rest
    | "--effects" :: rest -> effects := true; args rest
    | "--compile" :: rest when embedded = None -> compile := true; args rest
    | "--lsp" :: _ when embedded = None -> Lsp.serve (); exit 0
    | "--compile-report" :: rest when embedded = None -> compile := true; report := true; args rest
    | "--cover" :: f :: rest -> cover := Some f; args rest
    | "--root" :: d :: rest -> root := Some d; args rest
    | "--" :: rest -> Builtins.program_args := rest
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
  (* The project root: --root, or the nearest directory from the first
     file named (or the current one) upward that holds two.ton, or the
     first file's directory. two.ton may also name the entry word. *)
  let root =
    let start = match List.rev !files with f :: _ -> Filename.dirname f | [] -> "." in
    if embedded <> None then (match !root with Some r -> r | None -> start)
    else
      match Config.locate ~root:!root ~start with
      | r, settings -> if !main = None then main := settings.main; r
      | exception Config.Error m ->
          Printf.eprintf "error: %s\n" m;
          exit (if !check || !effects || !compile then 2 else 1)
  in
  let where = ref "" in
  let load modules =
    let prelude = Parser.parse_program Prelude.source in
    let sources = Load.project ~root ~files:(List.rev !files) ~modules:(preset @ modules) ~where in
    let prog, tables = Resolve.program ~prelude sources in
    Rt.prog := prog;
    (prog, tables, sources)
  in
  let at l = if !where = "" then "line " ^ string_of_int l else !where ^ ":" ^ string_of_int l in
  if !effects then begin
    (try
       let prog, tables, _ = load [] in
       let words, settled = Effects.analyze prog in
       (match !cover with
        | Some file ->
            (* check that every answer of each listed run is covered *)
            let bad = ref 0 in
            List.iter
              (fun line ->
                match String.index_opt line ' ' with
                | None -> ()
                | Some i ->
                    let w = String.sub line 0 i and inp = String.sub line (i + 1) (String.length line - i - 1) in
                    let word = Resolve.word tables (Parser.parse_word w) in
                    match Build.build (Resolve.pattern tables (Parser.parse_pattern inp)) Build.SMap.empty with
                    | None -> () (* an input that is not an object: nothing to check *)
                    | Some inp ->
                    let es = try List.assoc (Syntax.word_key word) words with Not_found -> [] in
                    (try
                      Stream.iter ~limit:200
                        (fun (o, _) ->
                          if not (Effects.covered es inp o) then begin
                            incr bad;
                            Printf.printf "not covered: %s %s gave %s\n" w (Obj.to_string inp) (Obj.to_string o)
                          end)
                        (Eval.eval prog (Syntax.Exe word) inp Build.SMap.empty (Key.of_seed "0"))
                    with Eval.Runtime _ | Eval.Died _ | Matcher.Flounder _ | Obj.Unsupported _ | Failure _ -> ()))
              (String.split_on_char '\n' (read_file file));
            exit (if !bad = 0 then 0 else 1)
        | None -> ());
       let words = List.map (fun (k, es) -> (k, Effects.show_effect es)) words in
       List.iter
         (fun (k, es) ->
           print_endline k;
           (match es with
            | [] -> print_endline "    {}"
            | es ->
                let n = List.length es in
                List.iteri (fun i e -> print_endline ((if i = 0 then "    {" else "     ") ^ e ^ (if i = n - 1 then "}" else ""))) es);
           ())
         words;
       if not settled then print_endline "(the analysis did not settle; effects may be incomplete)"
     with
     | Lexer.Error (l, m) | Parser.Error (l, m) -> Printf.eprintf "%s: %s\n" (at l) m; exit 2
     | Load.Error m | Resolve.Error m -> Printf.eprintf "error: %s\n" m; exit 2);
    exit 0
  end;
  if !check then begin
    (try
       let prog, _, _ = load [] in
       let ws = Analyze.program prog in
       List.iter (fun (w : Analyze.warning) -> Printf.printf "%s: %s\n    %s\n" w.where w.msg w.at) ws;
       Printf.printf "%d warning%s\n" (List.length ws) (if List.length ws = 1 then "" else "s");
       exit (if ws = [] then 0 else 1)
     with
     | Lexer.Error (l, m) | Parser.Error (l, m) -> Printf.eprintf "%s: %s\n" (at l) m; exit 2
     | Load.Error m | Resolve.Error m -> Printf.eprintf "error: %s\n" m; exit 2)
  end;
  if !compile then begin
    (try
       let entry = match !main with
         | None -> None
         | Some w ->
             let r = Parser.parse_word w in
             if r.path <> [] then Some w
             else match List.rev !files with
               | f :: _ -> Some (Syntax.path_key (Load.module_of ~root f) ^ (if Resolve.is_effect r.name then "" else ".") ^ r.name)
               | [] -> Some w in
       let prog, _, sources = load (match !main with Some w -> let r = Parser.parse_word w in if r.path <> [] then [ r.path ] else [] | None -> []) in
       let texts = List.map (fun (src : Resolve.source) -> (src.spath, read_file (Load.file_of ~root src.spath))) sources in
       let code, kinds = Compile.program prog texts entry in
       if !report then
         List.iter
           (fun (k, st, why) ->
             Printf.printf "%-28s %s%s\n" k
               (match st with Compile.S -> "function" | M -> "stream" | I -> "interpreted")
               (match why with Some w -> "   " ^ w | None -> ""))
           kinds
       else print_string code
     with
     | Lexer.Error (l, m) | Parser.Error (l, m) -> Printf.eprintf "%s: %s\n" (at l) m; exit 2
     | Load.Error m | Resolve.Error m -> Printf.eprintf "error: %s\n" m; exit 2);
    exit 0
  end;
  let main = match !main with Some m -> m | None -> prerr_endline usage; exit 2 in
  try
    where := "--main";
    let r = Parser.parse_word main in
    (* a word without a module is in the first file's module *)
    let r =
      if r.path <> [] then r
      else
        match List.rev !files with
        | f :: _ -> { r with path = Load.module_of ~root f }
        | [] -> failwith ("--main " ^ main ^ " needs a module: write module.word, or name the file")
    in
    where := "";
    let prog, tables, _ = load [ r.path ] in
    where := "--input";
    let input_pat = Resolve.pattern tables (Parser.parse_pattern !input) in
    let input_obj =
      match Build.build input_pat Build.SMap.empty with
      | Some o -> o
      | None -> failwith "the input must be a ground object (no variables, no two entries with one key)"
    in
    let word = Resolve.word tables r in
    where := "";
    let key = Key.of_seed !seed in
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
  | Lexer.Error (l, m) | Parser.Error (l, m) -> Printf.eprintf "%s: %s\n" (at l) m; exit 1
  | Load.Error m | Resolve.Error m -> Printf.eprintf "error: %s\n" m; exit 1
  | Eval.Died m -> flush stdout; Printf.eprintf "die: %s\n" m; exit 1
  | Builtins.Exit_program n -> Builtins.flush_all (); exit n
  | Eval.Runtime m -> Printf.eprintf "runtime error: %s\n" m; exit 1
  | Matcher.Flounder m -> Printf.eprintf "error: %s\n" m; exit 1
  | Obj.Unsupported m -> Printf.eprintf "unsupported: %s\n" m; exit 1
  | Failure m -> Printf.eprintf "error: %s\n" m; exit 1
  | Stack_overflow -> Printf.eprintf "runtime error: the computation nests too deeply\n"; exit 1
