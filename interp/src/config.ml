(* The project file two.ton (doc/two.md §5.4): it marks the project root
   and holds settings, as one constant map such as
     {  (:ext ["ext/window/window.so"])
        (:main "!main")  } *)

open Syntax

exception Error of string

type t = { ext : string list; main : string option }

let empty = { ext = []; main = None }
let name = "two.ton"
let path dir = if dir <> "" && dir.[String.length dir - 1] = '/' then dir ^ name else dir ^ "/" ^ name

(* [dir] with . and .. taken out, as an absolute path. *)
let absolute dir =
  let dir = if Filename.is_relative dir then Sys.getcwd () ^ "/" ^ dir else dir in
  let parts =
    List.fold_left
      (fun acc p -> match p with "" | "." -> acc | ".." -> (match acc with _ :: r -> r | [] -> []) | p -> p :: acc)
      [] (String.split_on_char '/' dir)
  in
  "/" ^ String.concat "/" (List.rev parts)

(* The directory above [dir], written the way [dir] is. *)
let up dir =
  if dir = "." || dir = "" then ".."
  else if Filename.basename dir = ".." then dir ^ "/.."
  else Filename.dirname dir

(* The nearest directory from [dir] upward that holds two.ton. *)
let find dir =
  let rec go text abs =
    if Sys.file_exists (path abs) then Some text
    else if abs = "/" then None
    else go (up text) (Filename.dirname abs)
  in
  go dir (absolute dir)

let map_example = "such as {(:main \"!main\")}"

let rec elements = function
  | PEmpty -> Some []
  | PSet1 e -> Some [ e ]
  | POp (Cat, ps) ->
      List.fold_right
        (fun p acc -> match (elements p, acc) with Some a, Some b -> Some (a @ b) | _ -> None)
        ps (Some [])
  | _ -> None

let rec strings = function
  | PNil -> Some []
  | PList1 (PStr s) -> Some [ s ]
  | POp (Cat, ps) ->
      List.fold_right
        (fun p acc -> match (strings p, acc) with Some a, Some b -> Some (a @ b) | _ -> None)
        ps (Some [])
  | _ -> None

let text cps =
  let b = Buffer.create 16 in
  Array.iter (fun c -> Buffer.add_utf_8_uchar b (Uchar.of_int c)) cps;
  Buffer.contents b

(* Read the settings in [dir]/two.ton. *)
let read dir =
  let file = path dir in
  let fail m = raise (Error (file ^ ": " ^ m)) in
  let src =
    try
      let ic = open_in_bin file in
      let s = really_input_string ic (in_channel_length ic) in
      close_in ic;
      s
    with Sys_error _ -> fail "cannot read the project file"
  in
  let p =
    try Parser.parse_pattern src
    with Lexer.Error (l, m) | Parser.Error (l, m) -> raise (Error (Printf.sprintf "%s:%d: %s" file l m))
  in
  let es = match elements p with Some es -> es | None -> fail ("expected a map of settings, " ^ map_example) in
  let seen = Hashtbl.create 2 in
  List.fold_left
    (fun c e ->
      match e with
      | PEntry (PSym { absolute = false; path = []; name = k }, v) -> (
          if Hashtbl.mem seen k && (k = "ext" || k = "main") then fail (":" ^ k ^ " is set twice");
          Hashtbl.replace seen k ();
          match k with
          | "ext" -> (
              match strings v with
              | Some ss -> { c with ext = List.map text ss }
              | None -> fail ":ext takes a list of library paths, such as [\"ext/window/window.so\"]")
          | "main" -> (
              match v with
              | PStr s -> { c with main = Some (text s) }
              | _ -> fail ":main takes a word written as a string, such as \"!main\" or \"app.main\"")
          | k -> fail ("unknown setting :" ^ k ^ " (the settings are :ext and :main)"))
      | _ -> fail ("expected a map of settings, " ^ map_example))
    empty es

(* The project root and its settings: --root if given, else the nearest
   directory from [start] upward that holds two.ton, else [start]. *)
let locate ~root ~start =
  match root with
  | Some r -> (r, if Sys.file_exists (path r) then read r else empty)
  | None -> ( match find start with Some d -> (d, read d) | None -> (start, empty))
