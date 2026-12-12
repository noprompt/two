(* two --lsp: a language server (LSP over standard input and output) for
   editors. It reports syntax errors, load errors and the analyzer's
   warnings as you type, formats a file, shows a word's inferred effect on
   hover, lists a file's words, and finds a word's definition. *)

(* ---- JSON ---- *)

type json = Null | Bool of bool | Num of float | Str of string | Arr of json list | Obj of (string * json) list

let parse_json (s : string) : json =
  let n = String.length s and i = ref 0 in
  let peek () = if !i < n then s.[!i] else '\000' in
  let rec ws () = if !i < n && (s.[!i] = ' ' || s.[!i] = '\n' || s.[!i] = '\t' || s.[!i] = '\r') then (incr i; ws ()) in
  let utf8 b c =
    if c < 0x80 then Buffer.add_char b (Char.chr c)
    else if c < 0x800 then (Buffer.add_char b (Char.chr (0xC0 lor (c lsr 6))); Buffer.add_char b (Char.chr (0x80 lor (c land 0x3F))))
    else if c < 0x10000 then (
      Buffer.add_char b (Char.chr (0xE0 lor (c lsr 12)));
      Buffer.add_char b (Char.chr (0x80 lor ((c lsr 6) land 0x3F)));
      Buffer.add_char b (Char.chr (0x80 lor (c land 0x3F))))
    else (
      Buffer.add_char b (Char.chr (0xF0 lor (c lsr 18)));
      Buffer.add_char b (Char.chr (0x80 lor ((c lsr 12) land 0x3F)));
      Buffer.add_char b (Char.chr (0x80 lor ((c lsr 6) land 0x3F)));
      Buffer.add_char b (Char.chr (0x80 lor (c land 0x3F))))
  in
  let hex4 () = let v = int_of_string ("0x" ^ String.sub s !i 4) in i := !i + 4; v in
  let string () =
    incr i;
    let b = Buffer.create 32 in
    let rec go () =
      match peek () with
      | '"' -> incr i
      | '\\' ->
          incr i;
          let c = peek () in
          incr i;
          (match c with
           | 'n' -> Buffer.add_char b '\n' | 't' -> Buffer.add_char b '\t' | 'r' -> Buffer.add_char b '\r'
           | 'b' -> Buffer.add_char b '\b' | 'f' -> Buffer.add_char b '\012'
           | 'u' ->
               let c = hex4 () in
               if c >= 0xD800 && c < 0xDC00 && !i + 1 < n && s.[!i] = '\\' && s.[!i + 1] = 'u' then begin
                 i := !i + 2;
                 let d = hex4 () in
                 utf8 b (0x10000 + ((c - 0xD800) lsl 10) + (d - 0xDC00))
               end
               else utf8 b c
           | c -> Buffer.add_char b c);
          go ()
      | c -> Buffer.add_char b c; incr i; go ()
    in
    go ();
    Buffer.contents b
  in
  let rec value () =
    ws ();
    match peek () with
    | '{' ->
        incr i;
        let rec members acc =
          ws ();
          if peek () = '}' then (incr i; List.rev acc)
          else begin
            if peek () = ',' then incr i;
            ws ();
            let k = string () in
            ws ();
            incr i;
            let v = value () in
            members ((k, v) :: acc)
          end
        in
        Obj (members [])
    | '[' ->
        incr i;
        let rec items acc =
          ws ();
          if peek () = ']' then (incr i; List.rev acc)
          else begin
            if peek () = ',' then incr i;
            let v = value () in
            items (v :: acc)
          end
        in
        Arr (items [])
    | '"' -> Str (string ())
    | 't' -> i := !i + 4; Bool true
    | 'f' -> i := !i + 5; Bool false
    | 'n' -> i := !i + 4; Null
    | _ ->
        let j = !i in
        while !i < n && (match s.[!i] with '0' .. '9' | '-' | '+' | '.' | 'e' | 'E' -> true | _ -> false) do incr i done;
        Num (float_of_string (String.sub s j (!i - j)))
  in
  value ()

let rec print_json b = function
  | Null -> Buffer.add_string b "null"
  | Bool x -> Buffer.add_string b (if x then "true" else "false")
  | Num x -> Buffer.add_string b (if Float.is_integer x then string_of_int (int_of_float x) else string_of_float x)
  | Str s ->
      Buffer.add_char b '"';
      String.iter
        (fun c ->
          match c with
          | '"' -> Buffer.add_string b "\\\""
          | '\\' -> Buffer.add_string b "\\\\"
          | '\n' -> Buffer.add_string b "\\n"
          | '\r' -> Buffer.add_string b "\\r"
          | '\t' -> Buffer.add_string b "\\t"
          | c when Char.code c < 0x20 -> Buffer.add_string b (Printf.sprintf "\\u%04x" (Char.code c))
          | c -> Buffer.add_char b c)
        s;
      Buffer.add_char b '"'
  | Arr l ->
      Buffer.add_char b '[';
      List.iteri (fun i v -> if i > 0 then Buffer.add_char b ','; print_json b v) l;
      Buffer.add_char b ']'
  | Obj l ->
      Buffer.add_char b '{';
      List.iteri (fun i (k, v) -> if i > 0 then Buffer.add_char b ','; print_json b (Str k); Buffer.add_char b ':'; print_json b v) l;
      Buffer.add_char b '}'

let field k = function Obj l -> ( match List.assoc_opt k l with Some v -> v | None -> Null) | _ -> Null
let path ks j = List.fold_left (fun j k -> field k j) j ks
let str = function Str s -> s | _ -> ""
let int = function Num x -> int_of_float x | _ -> 0
let num i = Num (float_of_int i)

(* ---- messages ---- *)

let send j =
  let b = Buffer.create 256 in
  print_json b j;
  Printf.printf "Content-Length: %d\r\n\r\n%s" (Buffer.length b) (Buffer.contents b);
  flush stdout

let read_message () =
  let rec headers len =
    match input_line stdin with
    | exception End_of_file -> None
    | line ->
        let line = String.trim line in
        if line = "" then Some len
        else
          let l = String.lowercase_ascii line in
          let p = "content-length:" in
          if String.length l > String.length p && String.sub l 0 (String.length p) = p then
            headers (int_of_string (String.trim (String.sub line (String.length p) (String.length line - String.length p))))
          else headers len
  in
  match headers 0 with
  | None -> None
  | Some len -> Some (parse_json (really_input_string stdin len))

(* ---- documents ---- *)

let docs : (string, string) Hashtbl.t = Hashtbl.create 8   (* uri -> text *)
let root = ref None

let file_of_uri uri =
  let p = "file://" in
  let s = if String.length uri >= String.length p && String.sub uri 0 (String.length p) = p then String.sub uri (String.length p) (String.length uri - String.length p) else uri in
  (* %XX *)
  let b = Buffer.create (String.length s) in
  let i = ref 0 in
  while !i < String.length s do
    if s.[!i] = '%' && !i + 2 < String.length s then begin
      (try Buffer.add_char b (Char.chr (int_of_string ("0x" ^ String.sub s (!i + 1) 2))) with _ -> Buffer.add_char b '%');
      i := !i + 3
    end
    else (Buffer.add_char b s.[!i]; incr i)
  done;
  Buffer.contents b

let uri_of_file f = "file://" ^ f
(* The nearest two.ton upward from the file marks its root; otherwise the
   client's root, otherwise the file's directory. *)
let root_of file =
  match Config.find (Filename.dirname file) with
  | Some d -> d
  | None -> ( match !root with Some r -> r | None -> Filename.dirname file)
let lines text = Array.of_list (String.split_on_char '\n' text)

let range l0 c0 l1 c1 =
  Obj [ ("start", Obj [ ("line", num l0); ("character", num c0) ]); ("end", Obj [ ("line", num l1); ("character", num c1) ]) ]

let line_range ls l =
  let l = max 0 (min l (Array.length ls - 1)) in
  let text = if Array.length ls = 0 then "" else ls.(l) in
  let indent = String.length text - String.length (String.trim text) in
  range l (min indent (String.length text)) l (String.length text)

(* The line a word, set or kind is defined on: its name at the start. *)
let def_line ls name =
  let n = String.length name in
  let is_name c = match c with 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' | '-' -> true | _ -> false in
  let found = ref None in
  Array.iteri
    (fun i l ->
      if !found = None && String.length l >= n && String.sub l 0 n = name && (String.length l = n || not (is_name l.[n])) then found := Some i)
    ls;
  !found

(* Load the project the file is in, with every open document's text in
   place of what is on disk. *)
let load file =
  let root = root_of file in
  Hashtbl.reset Load.embedded;
  Hashtbl.iter
    (fun uri text ->
      try Hashtbl.replace Load.embedded (Syntax.path_key (Load.module_of ~root (file_of_uri uri))) text with _ -> ())
    docs;
  let where = ref "" in
  let prelude = Parser.parse_program Prelude.source in
  let sources = Load.project ~root ~files:[ file ] ~modules:[] ~where in
  (Resolve.program ~prelude sources, Syntax.path_key (Load.module_of ~root file), sources)

let diagnostics uri =
  let file = file_of_uri uri in
  let text = match Hashtbl.find_opt docs uri with Some t -> t | None -> "" in
  let ls = lines text in
  let diag sev l msg = Obj [ ("range", line_range ls l); ("severity", num sev); ("source", Str "two"); ("message", Str msg) ] in
  let out =
    match Parser.parse_program text with
    | exception (Lexer.Error (l, m) | Parser.Error (l, m)) -> [ diag 1 (l - 1) m ]
    | _ -> (
        match load file with
        | exception (Load.Error m | Resolve.Error m) -> [ diag 1 0 m ]
        | exception (Lexer.Error (_, m) | Parser.Error (_, m)) -> [ diag 1 0 ("in a module this file needs: " ^ m) ]
        | exception _ -> []
        | (prog, _), modkey, _ ->
            let ws = try Analyze.program prog with _ -> [] in
            List.filter_map
              (fun (w : Analyze.warning) ->
                (* where is module.word or module!word *)
                let p = modkey in
                let n = String.length p in
                if String.length w.where > n && String.sub w.where 0 n = p && (w.where.[n] = '.' || w.where.[n] = '!') then begin
                  let name = String.sub w.where n (String.length w.where - n) in
                  let name = if String.length name > 1 && name.[0] = '.' && name.[1] = '!' then String.sub name 1 (String.length name - 1) else name in
                  let start = match def_line ls name with Some l -> l | None -> 0 in
                  (* the step itself, if a line of the word holds it *)
                  let first = String.trim (List.hd (String.split_on_char '\n' w.at)) in
                  let l = ref start and hit = ref None in
                  while !hit = None && !l < Array.length ls && (!l = start || (ls.(!l) = "" || not (ls.(!l).[0] = '.' || ls.(!l).[0] = '!'))) do
                    let t = ls.(!l) in
                    let m = String.length first and k = String.length t in
                    let rec find i = i + m <= k && (String.sub t i m = first || find (i + 1)) in
                    if first <> "" && find 0 then hit := Some !l;
                    incr l
                  done;
                  Some (diag 2 (match !hit with Some l -> l | None -> start) w.msg)
                end
                else None)
              ws)
  in
  send (Obj [ ("jsonrpc", Str "2.0"); ("method", Str "textDocument/publishDiagnostics"); ("params", Obj [ ("uri", Str uri); ("diagnostics", Arr out) ]) ])

(* The word written at a position: .name, !name, mod/a.name, mod/a!name. *)
let word_at text l c =
  let ls = lines text in
  if l >= Array.length ls then None
  else
    let t = ls.(l) in
    let ok ch = match ch with 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' | '-' | '/' | '.' | '!' -> true | _ -> false in
    let c = min c (String.length t) in
    let a = ref c and b = ref c in
    while !a > 0 && ok t.[!a - 1] do decr a done;
    while !b < String.length t && ok t.[!b] do incr b done;
    let tok = String.sub t !a (!b - !a) in
    if tok = "" then None else try Some (Parser.parse_word tok) with _ -> None

let key_of modkey (r : Syntax.name_ref) =
  if r.path = [] then modkey ^ "." ^ r.name else Syntax.word_key r

let effects_cache : (string * (string * string list) list) option ref = ref None

let word_doc sources path name =
  let rec find pending = function
    | Syntax.DComment p :: rest -> find (Format.doc_text p :: pending) rest
    | Syntax.DWord (n, _) :: _ when n = name -> List.rev pending
    | _ :: rest -> find [] rest
    | [] -> []
  in
  match List.find_opt (fun (s : Resolve.source) -> Syntax.path_key s.spath = path) sources with
  | Some s -> find [] s.decls
  | None ->
      if List.exists (fun m -> path = "std/" ^ m) Prelude.result_modules then
        find [] (Parser.parse_program Prelude.result_source)
      else []

let sites text =
  let out = ref [] in
  match Parser.parse_program ~on_site:(fun s -> out := s :: !out) text with
  | exception (Lexer.Error _ | Parser.Error _) -> None
  | _ -> Some (List.rev !out)

let site_column text (s : Parser.site) =
  let offset = s.token.offset in
  let start = if offset = 0 then 0 else
    match String.rindex_from_opt text (offset - 1) '\n' with Some p -> p + 1 | None -> 0 in
  offset - start

let hover_contents value = Obj [ ("contents", Obj [ ("kind", Str "markdown"); ("value", Str value) ]) ]

let declaration_hover text l c =
  let at_site (s : Parser.site) =
    s.token.line = l + 1 && s.docs <> [] &&
    let start = site_column text s in
    start <= c && c <= start + String.length s.label
  in
  match sites text with
  | Some ss -> (
      match List.find_opt at_site ss with
      | Some s -> hover_contents (String.concat "\n" (List.map Format.doc_text s.docs))
      | None -> Null)
  | None -> Null

let hover uri l c =
  let file = file_of_uri uri in
  let text = match Hashtbl.find_opt docs uri with Some t -> t | None -> "" in
  match word_at text l c with
  | None -> declaration_hover text l c
  | Some r -> (
      try
        let (prog, _), modkey, sources = load file in
        let stamp = Digest.string (String.concat "\000" (Hashtbl.fold (fun u t acc -> u :: t :: acc) docs [])) in
        let effects =
          match !effects_cache with
          | Some (s, e) when s = stamp -> e
          | _ ->
              let words, _ = Effects.analyze prog in
              let e = List.map (fun (k, es) -> (k, Effects.show_effect es)) words in
              effects_cache := Some (stamp, e);
              e
        in
        let key = key_of modkey r in
        match List.assoc_opt key effects with
        | Some es ->
            let body = match es with [] -> "{}" | es -> "{" ^ String.concat "\n " es ^ "}" in
            let path = if r.path = [] then modkey else Syntax.path_key r.path in
            let docs = match word_doc sources path r.name with [] -> "" | ps -> "\n\n" ^ String.concat "\n" ps in
            hover_contents (Printf.sprintf "`%s`: every `(in out)` it can have\n```two\n%s\n```%s" key body docs)
        | None -> declaration_hover text l c
      with _ -> declaration_hover text l c)

let definition uri l c =
  let file = file_of_uri uri in
  let text = match Hashtbl.find_opt docs uri with Some t -> t | None -> "" in
  match word_at text l c with
  | None -> Null
  | Some r -> (
      try
        let root = root_of file in
        let target = if r.path = [] then file else Load.file_of ~root r.path in
        let target_uri = if r.path = [] then uri else uri_of_file (String.concat "/" ("" :: Load.normalize target)) in
        let ttext =
          match Hashtbl.find_opt docs target_uri with
          | Some t -> t
          | None -> Load.read_file target
        in
        let name = if Resolve.is_effect r.name then r.name else "." ^ r.name in
        match def_line (lines ttext) name with
        | Some dl -> Obj [ ("uri", Str target_uri); ("range", range dl 0 dl (String.length name)) ]
        | None -> Null
      with _ -> Null)

let symbol uri name kind l start =
  Obj [ ("name", Str name); ("kind", num kind);
        ("location", Obj [ ("uri", Str uri); ("range", range l start l (start + String.length name)) ]) ]

let symbol_kind = function '^' -> 13 | '@' -> 5 | _ -> 12

let symbols uri =
  let text = match Hashtbl.find_opt docs uri with Some t -> t | None -> "" in
  match sites text with
  | Some ss ->
      Arr (List.filter_map (fun (s : Parser.site) ->
        match s.token.tok with
        | Lexer.DOTNAME _ | Lexer.BANGNAME _ | Lexer.SETREF _ | Lexer.KIND _ ->
            Some (symbol uri s.label (symbol_kind s.label.[0]) (s.token.line - 1) (site_column text s))
        | _ -> None) ss)
  | None ->
  let out = ref [] in
  Array.iteri
    (fun i l ->
      if String.length l > 1 && (l.[0] = '.' || l.[0] = '!' || l.[0] = '^' || l.[0] = '@') && l.[1] <> ' ' then begin
        let j = ref 1 in
        while !j < String.length l && (match l.[!j] with 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' | '-' -> true | _ -> false) do incr j done;
        if !j > 1 then
          out :=
            symbol uri (String.sub l 0 !j) (symbol_kind l.[0]) i 0
            :: !out
      end)
    (lines text);
  Arr (List.rev !out)

let formatting uri =
  let text = match Hashtbl.find_opt docs uri with Some t -> t | None -> "" in
  match Format.program (Parser.parse_program text) with
  | exception _ -> Null
  | formatted ->
      if formatted = text then Arr []
      else Arr [ Obj [ ("range", range 0 0 (Array.length (lines text)) 0); ("newText", Str formatted) ] ]

let serve () =
  set_binary_mode_in stdin true;
  set_binary_mode_out stdout true;
  let reply id result = send (Obj [ ("jsonrpc", Str "2.0"); ("id", id); ("result", result) ]) in
  let rec loop () =
    match read_message () with
    | None -> ()
    | Some msg ->
        let id = field "id" msg and params = field "params" msg in
        let uri = str (path [ "textDocument"; "uri" ] params) in
        let pos () = (int (path [ "position"; "line" ] params), int (path [ "position"; "character" ] params)) in
        (match str (field "method" msg) with
         | "initialize" ->
             (match path [ "rootUri" ] params with
              | Str u -> root := Some (file_of_uri u)
              | _ -> ( match path [ "rootPath" ] params with Str p -> root := Some p | _ -> ()));
             reply id
               (Obj
                  [ ("capabilities",
                     Obj
                       [ ("textDocumentSync", num 1);
                         ("hoverProvider", Bool true);
                         ("definitionProvider", Bool true);
                         ("documentSymbolProvider", Bool true);
                         ("documentFormattingProvider", Bool true) ]);
                    ("serverInfo", Obj [ ("name", Str "two") ]) ])
         | "textDocument/didOpen" ->
             Hashtbl.replace docs uri (str (path [ "textDocument"; "text" ] params));
             diagnostics uri
         | "textDocument/didChange" ->
             (match field "contentChanges" params with
              | Arr l when l <> [] -> Hashtbl.replace docs uri (str (field "text" (List.nth l (List.length l - 1))))
              | _ -> ());
             diagnostics uri
         | "textDocument/didSave" -> diagnostics uri
         | "textDocument/didClose" -> Hashtbl.remove docs uri
         | "textDocument/hover" -> let l, c = pos () in reply id (hover uri l c)
         | "textDocument/definition" -> let l, c = pos () in reply id (definition uri l c)
         | "textDocument/documentSymbol" -> reply id (symbols uri)
         | "textDocument/formatting" -> reply id (formatting uri)
         | "shutdown" -> reply id Null
         | "exit" -> exit 0
         | _ ->
             if id <> Null then
               send (Obj [ ("jsonrpc", Str "2.0"); ("id", id); ("error", Obj [ ("code", num (-32601)); ("message", Str "not supported") ]) ]));
        loop ()
  in
  loop ()
