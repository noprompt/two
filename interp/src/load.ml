(* Loading a project (doc/two.md §5.4). A file is a module, named by its
   path from the project root without .two: <root>/mod/a.two is mod/a.
   Starting from the files named on the command line (and the module of
   the entry word), every req is followed until all are loaded. Modules
   under std/ are built in and have no file. *)
open Syntax

exception Error of string

(* A compiled program carries its modules' text: module key -> source. *)
let embedded : (string, string) Hashtbl.t = Hashtbl.create 8

let read_file f =
  (* to the end, so that a pipe (/dev/stdin) works too *)
  let ic = open_in_bin f in
  let b = Buffer.create 65536 in
  (try while true do Buffer.add_channel b ic 1 done with End_of_file -> ());
  close_in ic;
  Buffer.contents b

(* An absolute path with . and .. removed. *)
let normalize p =
  let p = if Filename.is_relative p then Filename.concat (Sys.getcwd ()) p else p in
  let parts = String.split_on_char '/' p in
  let rec go acc = function
    | [] -> List.rev acc
    | ("" | ".") :: rest -> go acc rest
    | ".." :: rest -> go (match acc with [] -> [] | _ :: a -> a) rest
    | x :: rest -> go (x :: acc) rest
  in
  go [] parts

let builtin path = List.exists (fun (b : Builtins.t) -> b.path = path) Builtins.all || List.mem path Obj.builtin_set_modules

let valid_segment s =
  s <> "" && String.for_all (fun c -> match c with 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' | '-' -> true | _ -> false) s

(* The module a file defines, from its path relative to the root. *)
let module_of ~root file =
  let r = normalize root and f = normalize file in
  let rec strip r f = match (r, f) with [], f -> Some f | x :: r', y :: f' when x = y -> strip r' f' | _ -> None in
  match strip r f with
  | None | Some [] -> raise (Error (file ^ " is not inside the project root " ^ root))
  | Some segs ->
      let last = List.nth segs (List.length segs - 1) in
      if not (Filename.check_suffix last ".two") then raise (Error (file ^ ": a module's file ends in .two"));
      let segs = List.rev (Filename.chop_suffix last ".two" :: List.tl (List.rev segs)) in
      if not (List.for_all valid_segment segs) then
        raise (Error (file ^ ": a module path is made of letters, digits, _ and -"));
      segs

let file_of ~root path = Filename.concat root (String.concat "/" path ^ ".two")

(* Parse every module reachable from [files] and [modules]. [where] is set
   to the file being read, for error messages. *)
let project ~root ~files ~modules ~where : Resolve.source list =
  let loaded = Hashtbl.create 16 and order = ref [] in
  let rec load path file =
    let key = path_key path in
    if not (Hashtbl.mem loaded key) && not (builtin path) then begin
      let text =
        match Hashtbl.find_opt embedded key with
        | Some t -> t
        | None ->
            if not (Sys.file_exists file) then raise (Error ("no module " ^ key ^ ": " ^ file ^ " does not exist"));
            read_file file
      in
      where := file;
      let decls = Parser.parse_program text in
      let reqs = List.filter_map (function DReq r -> Some r | _ -> None) decls in
      Hashtbl.add loaded key ();
      order := { Resolve.spath = path; reqs; decls } :: !order;
      List.iter (fun r -> load r (file_of ~root r)) reqs
    end
  in
  List.iter (fun f -> load (module_of ~root f) f) files;
  List.iter (fun m -> load m (file_of ~root m)) modules;
  where := "";
  List.rev !order
