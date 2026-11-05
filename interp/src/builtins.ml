(* The std/io module (doc/two.md §5.6): native effect words. They are the only
   code that touches the operating system, and they report errors as data:
   [std/io:ok …], [std/io:end] or [std/io:error why], never failure.

   Names and handles are different things. The process streams (std/io:stdin,
   std/io:stdout, std/io:stderr) and paths are names; only !open makes handles,
   which are objects no pattern can construct. *)

type t = { path : string list; name : string; run : Obj.t -> Obj.t list }

let sym s = Obj.Sym s
let ok v = Obj.List [ sym "std/io:ok"; v ]
let ok0 = Obj.List [ sym "std/io:ok" ]
let at_end = Obj.List [ sym "std/io:end" ]

let text s =
  match Obj.utf8_decode s with
  | a -> Obj.Str (Obj.str_of_array a)
  | exception Obj.Bad_utf8 ->
      Obj.Str (Obj.str_of_array (Array.init (String.length s) (fun i -> Char.code s.[i])))

let error why = Obj.List [ sym "std/io:error"; text why ]

(* A stream behind one or more handles. Push back belongs to the stream, so
   every handle to it sees the same characters. *)
type stream = {
  input : in_channel option;
  output : out_channel option;
  process : bool;          (* a process stream: closing a handle never closes it *)
  mutable back : int list; (* pushed-back code points *)
}

let stdin_stream = { input = Some stdin; output = None; process = true; back = [] }
let stdout_stream = { input = None; output = Some stdout; process = true; back = [] }
let stderr_stream = { input = None; output = Some stderr; process = true; back = [] }

let handles : (int, stream) Hashtbl.t = Hashtbl.create 8
let next = ref 0

let make s =
  incr next;
  Hashtbl.replace handles !next s;
  Obj.Handle !next

let stream_of = function
  | Obj.Handle n -> Hashtbl.find_opt handles n
  | _ -> None

let read_char ic =
  let b0 = Char.code (input_char ic) in
  let cont () =
    let b = Char.code (input_char ic) in
    if b land 0xC0 <> 0x80 then raise Obj.Bad_utf8 else b land 0x3F
  in
  if b0 < 0x80 then b0
  else if b0 land 0xE0 = 0xC0 then ((b0 land 0x1F) lsl 6) lor cont ()
  else if b0 land 0xF0 = 0xE0 then
    let c1 = cont () in
    let c2 = cont () in
    ((b0 land 0x0F) lsl 12) lor (c1 lsl 6) lor c2
  else if b0 land 0xF8 = 0xF0 then
    let c1 = cont () in
    let c2 = cont () in
    let c3 = cont () in
    ((b0 land 0x07) lsl 18) lor (c1 lsl 12) lor (c2 lsl 6) lor c3
  else raise Obj.Bad_utf8

let char_obj c = Obj.Str (Obj.str_of_array [| c |])

let guard f = try f () with Sys_error m -> [ error m ]

let open_ mode name =
  guard (fun () ->
      match (mode, name) with
      | Obj.Sym "std/io:read", Obj.Sym "std/io:stdin" -> [ ok (make stdin_stream) ]
      | Obj.Sym "std/io:write", Obj.Sym "std/io:stdout" -> [ ok (make stdout_stream) ]
      | Obj.Sym "std/io:write", Obj.Sym "std/io:stderr" -> [ ok (make stderr_stream) ]
      | Obj.Sym "std/io:read", Obj.Str path ->
          [ ok (make { input = Some (open_in_bin (Obj.utf8_encode path)); output = None; process = false; back = [] }) ]
      | Obj.Sym "std/io:write", Obj.Str path ->
          [ ok (make { input = None; output = Some (open_out_bin (Obj.utf8_encode path)); process = false; back = [] }) ]
      | Obj.Sym "std/io:append", Obj.Str path ->
          let oc = open_out_gen [ Open_wronly; Open_creat; Open_append; Open_binary ] 0o644 (Obj.utf8_encode path) in
          [ ok (make { input = None; output = Some oc; process = false; back = [] }) ]
      | _ -> [ error "!open expects [std/io:read name], [std/io:write name] or [std/io:append name]" ])

let native name run = { path = [ "std"; "io" ]; name; run }

let all =
  [
    native "!open" (function
      | Obj.List [ mode; name ] -> open_ mode name
      | _ -> [ error "!open expects [mode name]" ]);
    native "!stdin" (fun _ -> open_ (sym "std/io:read") (sym "std/io:stdin"));
    native "!stdout" (fun _ -> open_ (sym "std/io:write") (sym "std/io:stdout"));
    native "!stderr" (fun _ -> open_ (sym "std/io:write") (sym "std/io:stderr"));
    native "!read" (fun h ->
        match stream_of h with
        | Some ({ back = c :: rest; _ } as s) -> s.back <- rest; [ ok (char_obj c) ]
        | Some { input = Some ic; _ } -> (
            try [ ok (char_obj (read_char ic)) ] with
            | End_of_file -> [ at_end ]
            | Obj.Bad_utf8 -> [ error "the input is not valid UTF-8" ]
            | Sys_error m -> [ error m ])
        | Some _ -> [ error "this handle is not open for reading" ]
        | None -> [ error "!read expects a handle" ]);
    native "!unread" (function
      | Obj.List [ h; Obj.Str v ] when v.len = 1 -> (
          match stream_of h with
          | Some ({ input = Some _; _ } as s) -> s.back <- Obj.str_get v 0 :: s.back; [ ok0 ]
          | _ -> [ error "!unread expects a handle open for reading" ])
      | _ -> [ error "!unread expects [handle character]" ]);
    native "!write" (function
      | Obj.List [ h; Obj.Str v ] -> (
          match stream_of h with
          | Some { output = Some oc; _ } -> guard (fun () -> output_string oc (Obj.utf8_encode v); [ ok0 ])
          | _ -> [ error "!write expects a handle open for writing" ])
      | _ -> [ error "!write expects [handle string]" ]);
    native "!flush" (fun h ->
        match stream_of h with
        | Some { output = Some oc; _ } -> guard (fun () -> flush oc; [ ok0 ])
        | Some _ -> [ ok0 ]
        | None -> [ error "!flush expects a handle" ]);
    native "!close" (fun h ->
        match (h, stream_of h) with
        | Obj.Handle n, Some s ->
            guard (fun () ->
                (match s.output with Some oc -> flush oc | None -> ());
                if not s.process then (
                  (match s.input with Some ic -> close_in ic | None -> ());
                  match s.output with Some oc -> close_out oc | None -> ());
                Hashtbl.remove handles n;
                [ ok0 ])
        | Obj.Handle _, None -> [ ok0 ] (* closing twice is harmless *)
        | _ -> [ error "!close expects a handle" ]);
    native "!print" (fun o -> print_endline (Obj.to_string o); [ o ]);
  ]

let find k = List.find (fun b -> String.concat "/" b.path ^ "." ^ b.name = k) all
