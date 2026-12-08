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

(* The encodings a handle can read and write (doc/two.md §5.6). *)
type encoding = Utf8 | Latin1 | Ascii | Utf16le | Utf16be | Raw (* bytes, not characters *)

let encodings =
  [ ("std/io:bytes", Raw); ("std/io:utf8", Utf8); ("std/io:latin1", Latin1); ("std/io:ascii", Ascii); ("std/io:utf16le", Utf16le); ("std/io:utf16be", Utf16be) ]

let enc_name e = fst (List.find (fun (_, e') -> e = e') encodings)

(* Input is buffered here, not by an OCaml channel, so that a job can ask
   whether a read would wait (ready) before it reads. *)
type reader = { rfd : Unix.file_descr; rbuf : Bytes.t; mutable rpos : int; mutable rlen : int }

let reader fd = { rfd = fd; rbuf = Bytes.create 65536; rpos = 0; rlen = 0 }

(* The next byte, as a character; End_of_file at the end. *)
let rchar r =
  if r.rpos >= r.rlen then begin
    let rec read () =
      try Unix.read r.rfd r.rbuf 0 (Bytes.length r.rbuf) with
      | Unix.Unix_error (Unix.EINTR, _, _) -> read ()
      | Unix.Unix_error (c, _, _) -> raise (Sys_error (Unix.error_message c))
    in
    let n = read () in
    if n = 0 then raise End_of_file;
    r.rpos <- 0;
    r.rlen <- n
  end;
  let c = Bytes.get r.rbuf r.rpos in
  r.rpos <- r.rpos + 1;
  c

(* Can a byte (or the end) be read without waiting? *)
let ready r = r.rpos < r.rlen || (match Unix.select [ r.rfd ] [] [] 0.0 with [], _, _ -> false | _ -> true)

let open_reader path =
  try reader (Unix.openfile path [ Unix.O_RDONLY ] 0)
  with Unix.Unix_error (c, _, _) -> raise (Sys_error (path ^ ": " ^ Unix.error_message c))

(* A stream behind one or more handles. Push back belongs to the stream, so
   every handle to it sees the same characters. *)
type stream = {
  input : reader option;
  output : out_channel option;
  process : bool;          (* a process stream: closing a handle never closes it *)
  back : int list ref;     (* pushed-back code points *)
  enc : encoding;
}

let stdin_stream = { input = Some (reader Unix.stdin); output = None; process = true; back = ref []; enc = Utf8 }
let stdout_stream = { input = None; output = Some stdout; process = true; back = ref []; enc = Utf8 }
let stderr_stream = { input = None; output = Some stderr; process = true; back = ref []; enc = Utf8 }

exception Bad_input of string

let handles : (int, stream) Hashtbl.t = Hashtbl.create 8
let next = ref 0

let make s =
  incr next;
  Hashtbl.replace handles !next s;
  Obj.Handle !next

(* Listening sockets (std/net!listen) are handles too, kept apart from
   streams: they are accepted from, not read. *)
let listeners : (int, Unix.file_descr) Hashtbl.t = Hashtbl.create 4

let stream_of = function
  | Obj.Handle n -> Hashtbl.find_opt handles n
  | _ -> None

let read_char ic =
  let b0 = Char.code (rchar ic) in
  let cont () =
    let b = Char.code (rchar ic) in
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

(* One character, decoded from the stream's encoding. *)
let decode enc ic =
  match enc with
  | Utf8 -> ( try read_char ic with Obj.Bad_utf8 -> raise (Bad_input "the input is not valid UTF-8"))
  | Latin1 | Raw -> Char.code (rchar ic)
  | Ascii ->
      let b = Char.code (rchar ic) in
      if b > 127 then raise (Bad_input "the input is not ASCII") else b
  | Utf16le | Utf16be ->
      let bad () = raise (Bad_input "the input is not valid UTF-16") in
      let unit first =
        let a = try Char.code (rchar ic) with End_of_file when not first -> bad () in
        let b = try Char.code (rchar ic) with End_of_file -> bad () in
        if enc = Utf16le then a lor (b lsl 8) else (a lsl 8) lor b
      in
      let u = unit true in
      if u >= 0xD800 && u <= 0xDBFF then
        let l = unit false in
        if l >= 0xDC00 && l <= 0xDFFF then 0x10000 + ((u - 0xD800) lsl 10) + (l - 0xDC00) else bad ()
      else if u >= 0xDC00 && u <= 0xDFFF then bad ()
      else u

(* A string in the stream's encoding, or the first character it cannot hold. *)
let encode enc (v : Obj.str) =
  let cs = Obj.str_to_array v in
  let fits c = match enc with Utf8 | Utf16le | Utf16be -> true | Latin1 | Raw -> c <= 255 | Ascii -> c <= 127 in
  match Array.find_opt (fun c -> not (fits c)) cs with
  | Some c -> Error c
  | None -> (
      match enc with
      | Utf8 -> Ok (Obj.utf8_encode v)
      | Latin1 | Ascii | Raw -> Ok (String.init (Array.length cs) (fun i -> Char.chr cs.(i)))
      | Utf16le | Utf16be ->
          let b = Buffer.create (2 * Array.length cs) in
          let unit u =
            if enc = Utf16le then (Buffer.add_char b (Char.chr (u land 0xFF)); Buffer.add_char b (Char.chr (u lsr 8)))
            else (Buffer.add_char b (Char.chr (u lsr 8)); Buffer.add_char b (Char.chr (u land 0xFF)))
          in
          Array.iter
            (fun c ->
              if c < 0x10000 then unit c
              else (
                let c' = c - 0x10000 in
                unit (0xD800 lor (c' lsr 10));
                unit (0xDC00 lor (c' land 0x3FF))))
            cs;
          Ok (Buffer.contents b))

let char_obj c = Obj.Str (Obj.str_of_array [| c |])

(* what !read gives: a character, or on a std/io:bytes handle a byte *)
let unit_obj enc c = if enc = Raw then Obj.bytes_of_string (String.make 1 (Char.chr c)) else char_obj c

let guard f = try f () with Sys_error m -> [ error m ]

let open_ ?(enc = Utf8) mode name =
  guard (fun () ->
      match (mode, name) with
      | Obj.Sym "std/io:read", Obj.Sym "std/io:stdin" -> [ ok (make { stdin_stream with enc }) ]
      | Obj.Sym "std/io:write", Obj.Sym "std/io:stdout" -> [ ok (make { stdout_stream with enc }) ]
      | Obj.Sym "std/io:write", Obj.Sym "std/io:stderr" -> [ ok (make { stderr_stream with enc }) ]
      | Obj.Sym "std/io:read", Obj.Str path ->
          [ ok (make { input = Some (open_reader (Obj.utf8_encode path)); output = None; process = false; back = ref []; enc }) ]
      | Obj.Sym "std/io:write", Obj.Str path ->
          [ ok (make { input = None; output = Some (open_out_bin (Obj.utf8_encode path)); process = false; back = ref []; enc }) ]
      | Obj.Sym "std/io:append", Obj.Str path ->
          let oc = open_out_gen [ Open_wronly; Open_creat; Open_append; Open_binary ] 0o644 (Obj.utf8_encode path) in
          [ ok (make { input = None; output = Some oc; process = false; back = ref []; enc }) ]
      | _ -> [ error "!open expects [mode name] or [mode name encoding], with mode std/io:read, std/io:write or std/io:append" ])

(* ---- jobs (doc/two.md §5.6) ----

   A word that would wait raises Wait, having done nothing; the scheduler
   in Eval runs other jobs and calls the word again when it can go on. With
   one job there is nobody to run meanwhile, so words simply wait. *)
type wait = Until_readable of Unix.file_descr | Until_time of float | Until_message | Until_job of int

exception Wait of wait

let current_job = ref 0
let many_jobs = ref false
let mailboxes : (int, Obj.t list ref) Hashtbl.t = Hashtbl.create 8   (* oldest message first *)
let mail_version = ref 0
let finished : (int, Obj.t) Hashtbl.t = Hashtbl.create 8             (* what std/job!wait answers *)
let sleeping : (int, float) Hashtbl.t = Hashtbl.create 8

let wait_readable (r : reader) = if !many_jobs && not (ready r) then raise (Wait (Until_readable r.rfd))

let native name run = { path = [ "std"; "io" ]; name; run }

let all =
  [
    native "!open" (function
      | Obj.List [ mode; name ] -> open_ mode name
      | Obj.List [ mode; name; Obj.Sym e ] when List.mem_assoc e encodings -> open_ ~enc:(List.assoc e encodings) mode name
      | Obj.List [ _; _; e ] ->
          [ error ("unknown encoding " ^ Obj.to_string e ^ "; the encodings are " ^ String.concat " " (List.map fst encodings)) ]
      | _ -> [ error "!open expects [mode name] or [mode name encoding]" ]);
    native "!stdin" (fun _ -> open_ (sym "std/io:read") (sym "std/io:stdin"));
    native "!stdout" (fun _ -> open_ (sym "std/io:write") (sym "std/io:stdout"));
    native "!stderr" (fun _ -> open_ (sym "std/io:write") (sym "std/io:stderr"));
    native "!read" (fun h ->
        match stream_of h with
        | Some ({ back = { contents = c :: rest }; enc; _ } as s) -> s.back := rest; [ ok (unit_obj enc c) ]
        | Some { input = Some ic; enc; _ } -> (
            wait_readable ic;
            try [ ok (unit_obj enc (decode enc ic)) ] with
            | End_of_file -> [ at_end ]
            | Bad_input why -> [ error why ]
            | Sys_error m -> [ error m ])
        | Some _ -> [ error "this handle is not open for reading" ]
        | None -> [ error "!read expects a handle" ]);
    native "!unread" (function
      | Obj.List [ h; Obj.Str v ] when v.len = 1 -> (
          match stream_of h with
          | Some ({ input = Some _; enc; _ } as s) when enc <> Raw -> s.back := Obj.str_get v 0 :: !(s.back); [ ok0 ]
          | _ -> [ error "!unread expects a handle open for reading text, and a character" ])
      | Obj.List [ h; Obj.Bytes v ] when v.blen = 1 -> (
          match stream_of h with
          | Some ({ input = Some _; enc = Raw; _ } as s) -> s.back := Char.code v.buf.[v.boff] :: !(s.back); [ ok0 ]
          | _ -> [ error "!unread expects a handle open for reading bytes, and a byte" ])
      | _ -> [ error "!unread expects [handle character]" ]);
    native "!write" (function
      | Obj.List [ h; Obj.Bytes v ] -> (
          match stream_of h with
          | Some { output = Some oc; enc = Raw; _ } -> guard (fun () -> output_string oc (Obj.bytes_to_string v); [ ok0 ])
          | Some { output = Some _; _ } -> [ error "bytes are written to a handle opened with std/io:bytes" ]
          | _ -> [ error "!write expects a handle open for writing" ])
      | Obj.List [ h; Obj.Str v ] -> (
          match stream_of h with
          | Some { output = Some _; enc = Raw; _ } -> ignore v; [ error "text is written to a handle with a text encoding; this one was opened with std/io:bytes" ]
          | Some { output = Some oc; enc; _ } -> (
              match encode enc v with
              | Ok bytes -> guard (fun () -> output_string oc bytes; [ ok0 ])
              | Error c ->
                  [ error (Printf.sprintf "%s cannot be written in %s" (Obj.quote (Obj.str_of_array [| c |])) (enc_name enc)) ])
          | _ -> [ error "!write expects a handle open for writing" ])
      | _ -> [ error "!write expects [handle string]" ]);
    native "!read-bytes" (function
      | Obj.List [ h; Obj.Num k ] when Z.sign k > 0 && Z.fits_int k && Z.to_int k <= 0x3FFFFFFF -> (
          match stream_of h with
          | Some ({ input = Some ic; enc = Raw; _ } as s) -> (
              let want = Z.to_int k in
              if !(s.back) = [] then wait_readable ic;
              let b = Buffer.create (min want 65536) in
              (* pushed-back bytes come first *)
              while Buffer.length b < want && !(s.back) <> [] do
                Buffer.add_char b (Char.chr (List.hd !(s.back)));
                s.back := List.tl !(s.back)
              done;
              try
                (try
                   while Buffer.length b < want do
                     Buffer.add_char b (rchar ic)
                   done
                 with End_of_file -> ());
                if Buffer.length b = 0 then [ at_end ] else [ ok (Obj.bytes_of_string (Buffer.contents b)) ]
              with Sys_error m -> [ error m ])
          | Some _ -> [ error "!read-bytes expects a handle opened for reading with std/io:bytes" ]
          | None -> [ error "!read-bytes expects [handle count]" ])
      | _ -> [ error "!read-bytes expects [handle count], with a count of at least 1" ]);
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
                  (* a socket's two channels share a descriptor: the second close is harmless *)
                  (match s.output with Some oc -> close_out oc | None -> ());
                  match s.input with Some ic -> (try Unix.close ic.rfd with Unix.Unix_error _ -> ()) | None -> ());
                Hashtbl.remove handles n;
                [ ok0 ])
        | Obj.Handle n, None when Hashtbl.mem listeners n ->
            let fd = Hashtbl.find listeners n in
            Hashtbl.remove listeners n;
            (try Unix.close fd with Unix.Unix_error _ -> ());
            [ ok0 ]
        | Obj.Handle _, None -> [ ok0 ] (* closing twice is harmless *)
        | _ -> [ error "!close expects a handle" ]);
    native "!print" (fun o -> print_endline (Obj.to_string o); [ o ]);
  ]

(* The std/vec module (doc/two.md §2): vector and matrix operations that
   are words, not operators, because their inverses are not finite in any
   useful sense. They are pure: a wrong shape or size, an index out of
   range, or a result outside the 64-bit default range gives no answer. *)
let vec_words =
  let fits z = Z.leq Build.default_lo z && Z.leq z Build.default_hi in
  let num z = if fits z then Some (Obj.Num z) else None in
  let nums a = if Array.for_all (function Obj.Num _ -> true | _ -> false) a then Some (Array.map (function Obj.Num z -> z | _ -> Z.zero) a) else None in
  let ( let* ) = Option.bind in
  let all xs = if List.mem None xs then None else Some (List.map Option.get xs) in
  (* scalars: integers (checked against the default range) or floats (f64) *)
  let sop zi fl x y =
    match (x, y) with
    | Obj.Num a, Obj.Num b -> num (zi a b)
    | Obj.Float a, Obj.Float b -> Some (Obj.Float (Fl.canon (fl a b)))
    | _ -> None
  in
  let sadd = sop Z.add ( +. ) and ssub = sop Z.sub ( -. ) and smul = sop Z.mul ( *. ) in
  let dot a b =
    if Array.length a <> Array.length b then None
    else if Array.length a = 0 then Some (Obj.Num Z.zero)
    else
      let prods = Array.to_list (Array.map2 smul a b) in
      if List.mem None prods then None
      else
        match List.map Option.get prods with
        | p :: rest -> List.fold_left (fun acc q -> let* acc = acc in sadd acc q) (Some p) rest
        | [] -> None
  in
  ignore nums;
  (* a matrix: a vector of row vectors of one size *)
  let rows m =
    match m with
    | Obj.Vec rs when Array.length rs > 0 && Array.for_all (function Obj.Vec _ -> true | _ -> false) rs ->
        let rs = Array.map (function Obj.Vec r -> r | _ -> [||]) rs in
        let w = Array.length rs.(0) in
        if Array.for_all (fun r -> Array.length r = w) rs then Some rs else None
    | _ -> None
  in
  let transpose rs =
    let w = Array.length rs.(0) in
    Array.init w (fun j -> Array.map (fun r -> r.(j)) rs)
  in
  let vec a = Obj.Vec a in
  let one f o = match f o with Some v -> [ v ] | None -> [] in
  let small z = Z.fits_int z && Z.geq z Z.zero && Z.leq z (Z.of_int 1_000_000) in
  let word name f = { path = [ "std"; "vec" ]; name; run = one f } in
  [
    word "size" (function Obj.Vec a -> Some (Obj.Num (Z.of_int (Array.length a))) | _ -> None);
    word "at" (function
      | Obj.List [ Obj.Vec a; Obj.Num i ] when Z.fits_int i && Z.to_int i >= 0 && Z.to_int i < Array.length a -> Some a.(Z.to_int i)
      | _ -> None);
    word "with" (function
      | Obj.List [ Obj.Vec a; Obj.Num i; x ] when Z.fits_int i && Z.to_int i >= 0 && Z.to_int i < Array.length a ->
          let b = Array.copy a in
          b.(Z.to_int i) <- x;
          Some (vec b)
      | _ -> None);
    word "dot" (function Obj.List [ Obj.Vec a; Obj.Vec b ] -> dot a b | _ -> None);
    word "cross" (function
      | Obj.List [ Obj.Vec a; Obj.Vec b ] when Array.length a = 3 && Array.length b = 3 -> (
          let c i j k l =
            let* x = smul a.(i) b.(j) in
            let* y = smul a.(k) b.(l) in
            ssub x y
          in
          match all [ c 1 2 2 1; c 2 0 0 2; c 0 1 1 0 ] with Some cs -> Some (vec (Array.of_list cs)) | None -> None)
      | _ -> None);
    word "matmul" (function
      | Obj.List [ a; b ] -> (
          let* ra = rows a in
          match rows b with
          | Some rb when Array.length ra.(0) = Array.length rb ->
              let cols = transpose rb in
              let out = Array.map (fun r -> all (Array.to_list (Array.map (fun c -> dot r c) cols))) ra in
              if Array.exists Option.is_none out then None
              else Some (vec (Array.map (fun r -> vec (Array.of_list (Option.get r))) out))
          | Some _ -> None
          | None -> (
              (* a matrix times a vector *)
              match b with
              | Obj.Vec v when Array.length ra.(0) = Array.length v ->
                  let* out = all (Array.to_list (Array.map (fun r -> dot r v) ra)) in
                  Some (vec (Array.of_list out))
              | _ -> None))
      | _ -> None);
    word "transpose" (fun m -> let* rs = rows m in Some (vec (Array.map vec (transpose rs))));
    word "zeros" (function Obj.Num n when small n -> Some (vec (Array.make (Z.to_int n) (Obj.Num Z.zero))) | _ -> None);
    word "identity" (function
      | Obj.Num n when small n && Z.gt n Z.zero ->
          let n = Z.to_int n in
          Some (vec (Array.init n (fun i -> vec (Array.init n (fun j -> Obj.Num (if i = j then Z.one else Z.zero))))))
      | _ -> None);
    word "from" (function Obj.List xs -> Some (vec (Array.of_list xs)) | _ -> None);
    word "list" (function Obj.Vec a -> Some (Obj.List (Array.to_list a)) | _ -> None);
  ]

(* The std/float module (doc/two.md §2): what floats need beyond + and *,
   as pure words on f64 values. A word gives no answer when its input is
   not what it takes, or when the result is not a number of the kind it
   gives (floor of nan, say). Comparisons are numerical, as IEEE defines
   them: -0.0 equals 0.0 and nan compares with nothing. *)
let float_words =
  let word name f = { path = [ "std"; "float" ]; name; run = (fun o -> match f o with Some v -> [ v ] | None -> []) } in
  let fl x = Some (Obj.Float (Fl.canon x)) in
  let un name f = word name (function Obj.Float x -> fl (f x) | _ -> None) in
  let bin name f = word name (function Obj.List [ Obj.Float a; Obj.Float b ] -> fl (f a b) | _ -> None) in
  let cmp name f = word name (function Obj.List [ Obj.Float a; Obj.Float b ] as o -> if f a b then Some o else None | _ -> None) in
  let to_int name f =
    word name (function
      | Obj.Float x when Fl.finite x ->
          let z = Z.of_float (f x) in
          if Z.leq Build.default_lo z && Z.leq z Build.default_hi then Some (Obj.Num z) else None
      | _ -> None)
  in
  let const name x = word name (fun _ -> fl x) in
  [
    bin "sub" ( -. ); bin "div" ( /. ); bin "pow" ( ** ); bin "atan2" Float.atan2; bin "rem" Float.rem;
    un "neg" (fun x -> -.x); un "abs" Float.abs; un "sqrt" sqrt; un "exp" exp; un "log" log;
    un "sin" sin; un "cos" cos; un "tan" tan; un "asin" asin; un "acos" acos; un "atan" atan;
    cmp "lt" ( < ); cmp "le" ( <= ); cmp "eq" ( = ); cmp "ne" ( <> );
    to_int "floor" floor; to_int "ceil" ceil; to_int "trunc" Float.trunc; to_int "round" Float.round;
    const "pi" (4.0 *. atan 1.0); const "e" (exp 1.0);
    word "from-int" (function Obj.Num z -> fl (Fl.round Fl.f64 (Q.of_bigint z)) | _ -> None);
    word "is-nan" (function Obj.Float x as o -> if Fl.is_nan x then Some o else None | _ -> None);
    word "is-finite" (function Obj.Float x as o -> if Fl.finite x then Some o else None | _ -> None);
    word "parse" (function
      | Obj.Str v -> (
          let t = Obj.utf8_encode v in
          let ok = t <> "" && String.for_all (fun c -> (c >= '0' && c <= '9') || c = '.' || c = '-' || c = '+' || c = 'e' || c = 'E') t in
          if t = "inf" || t = "-inf" || t = "nan" then Option.bind (Fl.of_literal Fl.f64 t) fl
          else if ok then (try Option.bind (Fl.of_literal Fl.f64 t) fl with _ -> None)
          else None)
      | _ -> None);
    word "show" (function Obj.Float x -> Some (text (Fl.to_string x)) | _ -> None);
    word "bits" (function
      | Obj.Float x -> Some (Obj.Num (Z.logand (Z.of_int64 (Int64.bits_of_float x)) (Z.pred (Z.shift_left Z.one 64))))
      | _ -> None);
    word "from-bits" (function
      | Obj.Num z when Z.sign z >= 0 && Z.numbits z <= 64 -> fl (Int64.float_of_bits (Z.to_int64_unsigned z))
      | _ -> None);
  ]

(* The std/os module (doc/two.md §5.6): the program's surroundings. *)

(* The arguments after -- on the command line, set by the runner. *)
let program_args : string list ref = ref []

(* std/os!exit: the program ends here with this status. *)
exception Exit_program of int

let flush_all () =
  Hashtbl.iter (fun _ s -> match s.output with Some oc -> (try flush oc with Sys_error _ -> ()) | None -> ()) handles;
  (try flush stdout with Sys_error _ -> ());
  try flush stderr with Sys_error _ -> ()

let os_words =
  let word name run = { path = [ "std"; "os" ]; name; run } in
  [
    word "!args" (fun _ -> [ Obj.List (List.map text !program_args) ]);
    word "!env" (function
      | Obj.Str v -> (
          match Sys.getenv_opt (Obj.utf8_encode v) with
          | Some x -> [ Obj.List [ sym "std/os:ok"; text x ] ]
          | None -> [ Obj.List [ sym "std/os:none" ] ])
      | _ -> [ Obj.List [ sym "std/os:none" ] ]);
    word "!cwd" (fun _ -> [ text (Sys.getcwd ()) ]);
    word "!exit" (function
      | Obj.Num n when Z.sign n >= 0 && Z.leq n (Z.of_int 255) -> raise (Exit_program (Z.to_int n))
      | o -> failwith ("std/os!exit takes a status from 0 to 255, not " ^ Obj.to_string o));
  ]

(* The std/proc module: running another program to completion. Its input
   and output go through temporary files, so a large output never blocks
   the program writing it. *)
let proc_words =
  let err why = [ Obj.List [ sym "std/proc:error"; text why ] ] in
  let read_all f =
    let ic = open_in_bin f in
    let s = really_input_string ic (in_channel_length ic) in
    close_in ic;
    s
  in
  let run prog args input =
    let tmp tag = Filename.temp_file "two" tag in
    let fin = tmp ".in" and fout = tmp ".out" and ferr = tmp ".err" in
    let cleanup () = List.iter (fun f -> try Sys.remove f with Sys_error _ -> ()) [ fin; fout; ferr ] in
    Fun.protect ~finally:cleanup (fun () ->
        let oc = open_out_bin fin in
        output_string oc input;
        close_out oc;
        flush_all ();
        let i = Unix.openfile fin [ Unix.O_RDONLY ] 0 in
        let o = Unix.openfile fout [ Unix.O_WRONLY; Unix.O_TRUNC ] 0o600 in
        let e = Unix.openfile ferr [ Unix.O_WRONLY; Unix.O_TRUNC ] 0o600 in
        let close () = List.iter Unix.close [ i; o; e ] in
        match Unix.create_process prog (Array.of_list (prog :: args)) i o e with
        | exception Unix.Unix_error (c, _, _) -> close (); err (Unix.error_message c)
        | pid -> (
            close ();
            match snd (Unix.waitpid [] pid) with
            | Unix.WEXITED 127 when read_all fout = "" && read_all ferr = "" -> err (prog ^ ": command not found")
            | Unix.WEXITED n -> [ Obj.List [ sym "std/proc:ok"; Obj.Num (Z.of_int n); text (read_all fout); text (read_all ferr) ] ]
            | Unix.WSIGNALED n | Unix.WSTOPPED n -> err (Printf.sprintf "%s: stopped by signal %d" prog n)))
  in
  [
    {
      path = [ "std"; "proc" ];
      name = "!run";
      run =
        (function
        | Obj.List [ Obj.Str prog; Obj.List args; Obj.Str input ] when List.for_all (function Obj.Str _ -> true | _ -> false) args -> (
            try run (Obj.utf8_encode prog) (List.map (function Obj.Str a -> Obj.utf8_encode a | _ -> "") args) (Obj.utf8_encode input)
            with Unix.Unix_error (c, _, _) -> err (Unix.error_message c) | Sys_error m -> err m)
        | _ -> err "!run expects [program [arguments] input], all strings");
    };
  ]

(* The std/text module: everyday text words. They are pure, count in
   characters (code points), and give no answer for input of the wrong
   shape. All of them can be written with patterns; these give the usual
   single answer, quickly. *)
let text_words =
  let word name f = { path = [ "std"; "text" ]; name; run = (fun o -> match f o with Some v -> [ v ] | None -> []) } in
  let arr = Obj.str_to_array in
  let str a = Obj.Str (Obj.str_of_array a) in
  let small z = Z.fits_int z && Z.sign z >= 0 && Z.leq z (Z.of_int 100_000_000) in
  let space =
    let ivs = List.assoc "space" Unicode_tables.sets in
    fun c -> Obj.chars_mem c ivs
  in
  (* the first index at or after i where needle occurs in a *)
  let find_from a needle i =
    let n = Array.length a and m = Array.length needle in
    let rec at j k = k = m || (a.(j + k) = needle.(k) && at j (k + 1)) in
    let rec go j = if j + m > n then None else if at j 0 then Some j else go (j + 1) in
    go i
  in
  let split a sep =
    let m = Array.length sep in
    let rec go i acc =
      match find_from a sep i with
      | Some j -> go (j + m) (Array.sub a i (j - i) :: acc)
      | None -> List.rev (Array.sub a i (Array.length a - i) :: acc)
    in
    go 0 []
  in
  let trim_start a = let n = Array.length a in let i = ref 0 in while !i < n && space a.(!i) do incr i done; Array.sub a !i (n - !i) in
  let trim_end a = let j = ref (Array.length a) in while !j > 0 && space a.(!j - 1) do decr j done; Array.sub a 0 !j in
  let mapping table =
    fun c ->
      let lo = ref 0 and hi = ref (Array.length table - 1) and out = ref c in
      while !lo <= !hi do
        let mid = (!lo + !hi) / 2 in
        let k, v = table.(mid) in
        if c < k then hi := mid - 1 else if c > k then lo := mid + 1 else (out := v; lo := !hi + 1)
      done;
      !out
  in
  let upper = mapping Unicode_tables.to_upper and lower = mapping Unicode_tables.to_lower in
  let strs l = if List.for_all (function Obj.Str _ -> true | _ -> false) l then Some (List.map (function Obj.Str v -> arr v | _ -> [||]) l) else None in
  let test name f = word name (function Obj.List [ Obj.Str a; Obj.Str b ] as o -> if f (arr a) (arr b) then Some o else None | _ -> None) in
  let pad name left =
    word name (function
      | Obj.List [ Obj.Str v; Obj.Num w; Obj.Str fill ] when small w && fill.len = 1 ->
          let a = arr v in
          let extra = Array.make (max 0 (Z.to_int w - Array.length a)) (Obj.str_get fill 0) in
          Some (str (if left then Array.append extra a else Array.append a extra))
      | _ -> None)
  in
  [
    word "length" (function Obj.Str v -> Some (Obj.Num (Z.of_int v.len)) | _ -> None);
    word "chars" (function Obj.Str v -> Some (Obj.List (Array.to_list (Array.map (fun c -> str [| c |]) (arr v)))) | _ -> None);
    word "split" (function
      | Obj.List [ Obj.Str v; Obj.Str sep ] when sep.len > 0 -> Some (Obj.List (List.map str (split (arr v) (arr sep))))
      | _ -> None);
    word "join" (function
      | Obj.List [ Obj.List parts; Obj.Str sep ] ->
          Option.map
            (fun parts ->
              let sep = arr sep in
              str (Array.concat (List.concat (List.mapi (fun i p -> if i = 0 then [ p ] else [ sep; p ]) parts))))
            (strs parts)
      | _ -> None);
    word "lines" (function
      | Obj.Str v ->
          let ls = split (arr v) [| 10 |] in
          let ls = match List.rev ls with [||] :: rest -> List.rev rest | _ -> ls in
          let chop l = let n = Array.length l in if n > 0 && l.(n - 1) = 13 then Array.sub l 0 (n - 1) else l in
          Some (Obj.List (List.map (fun l -> str (chop l)) ls))
      | _ -> None);
    word "words" (function
      | Obj.Str v ->
          let a = arr v in
          let n = Array.length a in
          let rec go i acc =
            if i >= n then List.rev acc
            else if space a.(i) then go (i + 1) acc
            else
              let j = ref i in
              while !j < n && not (space a.(!j)) do incr j done;
              go !j (Array.sub a i (!j - i) :: acc)
          in
          Some (Obj.List (List.map str (go 0 [])))
      | _ -> None);
    word "trim" (function Obj.Str v -> Some (str (trim_end (trim_start (arr v)))) | _ -> None);
    word "trim-start" (function Obj.Str v -> Some (str (trim_start (arr v))) | _ -> None);
    word "trim-end" (function Obj.Str v -> Some (str (trim_end (arr v))) | _ -> None);
    word "find" (function
      | Obj.List [ Obj.Str v; Obj.Str needle ] -> Option.map (fun i -> Obj.Num (Z.of_int i)) (find_from (arr v) (arr needle) 0)
      | _ -> None);
    test "contains" (fun a b -> find_from a b 0 <> None);
    test "starts" (fun a b -> Array.length b <= Array.length a && Array.sub a 0 (Array.length b) = b);
    test "ends" (fun a b ->
        let n = Array.length a and m = Array.length b in
        m <= n && Array.sub a (n - m) m = b);
    word "replace" (function
      | Obj.List [ Obj.Str v; Obj.Str from; Obj.Str into ] when from.len > 0 ->
          let into = arr into in
          Some (str (Array.concat (List.concat (List.mapi (fun i p -> if i = 0 then [ p ] else [ into; p ]) (split (arr v) (arr from))))))
      | _ -> None);
    word "upper" (function Obj.Str v -> Some (str (Array.map upper (arr v))) | _ -> None);
    word "lower" (function Obj.Str v -> Some (str (Array.map lower (arr v))) | _ -> None);
    word "repeat" (function
      | Obj.List [ Obj.Str v; Obj.Num n ] when small n && small (Z.mul n (Z.of_int (max 1 v.len))) ->
          Some (str (Array.concat (List.init (Z.to_int n) (fun _ -> arr v))))
      | _ -> None);
    word "reverse" (function
      | Obj.Str v -> let a = arr v in let n = Array.length a in Some (str (Array.init n (fun i -> a.(n - 1 - i))))
      | _ -> None);
    word "at" (function
      | Obj.List [ Obj.Str v; Obj.Num i ] when small i && Z.to_int i < v.len -> Some (str [| Obj.str_get v (Z.to_int i) |])
      | _ -> None);
    word "slice" (function
      | Obj.List [ Obj.Str v; Obj.Num i; Obj.Num j ] when small i && small j && Z.leq i j && Z.to_int j <= v.len ->
          Some (Obj.Str (Obj.str_sub v (Z.to_int i) (Z.to_int j - Z.to_int i)))
      | _ -> None);
    pad "pad-start" true;
    pad "pad-end" false;
  ]

(* The std/int module: integers to and from text, in base 10 or any base
   from 2 to 36. *)
let int_words =
  let word name f = { path = [ "std"; "int" ]; name; run = (fun o -> match f o with Some v -> [ v ] | None -> []) } in
  let digit c = if c >= 48 && c <= 57 then c - 48 else if c >= 97 && c <= 122 then c - 87 else if c >= 65 && c <= 90 then c - 55 else 99 in
  let parse base (v : Obj.str) =
    let a = Obj.str_to_array v in
    let neg = Array.length a > 0 && a.(0) = 45 in
    let ds = if neg then Array.sub a 1 (Array.length a - 1) else a in
    if Array.length ds = 0 || Array.exists (fun c -> digit c >= base) ds then None
    else
      let z = Array.fold_left (fun z c -> Z.add (Z.mul z (Z.of_int base)) (Z.of_int (digit c))) Z.zero ds in
      let z = if neg then Z.neg z else z in
      if Z.leq Build.default_lo z && Z.leq z Build.default_hi then Some (Obj.Num z) else None
  in
  let base_ok b = Z.geq b (Z.of_int 2) && Z.leq b (Z.of_int 36) in
  [
    word "parse" (function Obj.Str v -> parse 10 v | _ -> None);
    word "show" (function Obj.Num z -> Some (text (Z.to_string z)) | _ -> None);
    word "parse-base" (function Obj.List [ Obj.Str v; Obj.Num b ] when base_ok b -> parse (Z.to_int b) v | _ -> None);
    word "show-base" (function
      | Obj.List [ Obj.Num z; Obj.Num b ] when base_ok b ->
          let digits = "0123456789abcdefghijklmnopqrstuvwxyz" in
          let rec go z acc = if Z.sign z = 0 then acc else go (Z.div z b) (String.make 1 digits.[Z.to_int (Z.rem z b)] ^ acc) in
          let body = if Z.sign z = 0 then "0" else go (Z.abs z) "" in
          Some (text (if Z.sign z < 0 then "-" ^ body else body))
      | _ -> None);
  ]

(* The std/fs module: the file system. Effect words; problems are data:
   [std/fs:ok …] or [std/fs:error why]. *)
let fs_words =
  let word name run = { path = [ "std"; "fs" ]; name; run } in
  let ok vs = [ Obj.List (sym "std/fs:ok" :: vs) ] in
  let err why = [ Obj.List [ sym "std/fs:error"; text why ] ] in
  let guard f = try f () with Sys_error m -> err m | Unix.Unix_error (c, _, arg) -> err (arg ^ ": " ^ Unix.error_message c) in
  let path v = Obj.utf8_encode v in
  let read_all f =
    let ic = open_in_bin f in
    Fun.protect ~finally:(fun () -> close_in ic) (fun () -> really_input_string ic (in_channel_length ic))
  in
  let write flags f data =
    let oc = open_out_gen flags 0o644 f in
    Fun.protect ~finally:(fun () -> close_out oc) (fun () -> output_string oc data)
  in
  let rec mkdirs d =
    if d <> "" && d <> "/" && d <> "." && not (Sys.file_exists d) then (
      mkdirs (Filename.dirname d);
      try Unix.mkdir d 0o755 with Unix.Unix_error (Unix.EEXIST, _, _) -> ())
  in
  [
    word "!list" (function
      | Obj.Str d -> guard (fun () -> ok [ Obj.List (List.map text (List.sort compare (Array.to_list (Sys.readdir (path d))))) ])
      | _ -> err "!list expects a directory name");
    word "!info" (function
      | Obj.Str f -> (
          match Unix.lstat (path f) with
          | exception Unix.Unix_error (Unix.ENOENT, _, _) -> [ Obj.List [ sym "std/fs:none" ] ]
          | exception Unix.Unix_error (c, _, arg) -> err (arg ^ ": " ^ Unix.error_message c)
          | st ->
              let kind =
                match st.Unix.st_kind with Unix.S_REG -> "file" | Unix.S_DIR -> "dir" | Unix.S_LNK -> "link" | _ -> "other"
              in
              ok [ Obj.List [ sym ("std/fs:" ^ kind); Obj.Num (Z.of_int st.Unix.st_size); Obj.Num (Z.of_float (Float.round (st.Unix.st_mtime *. 1000.))) ] ])
      | _ -> err "!info expects a name");
    word "!read-file" (function
      | Obj.Str f ->
          guard (fun () ->
              match Obj.utf8_decode (read_all (path f)) with
              | a -> ok [ Obj.Str (Obj.str_of_array a) ]
              | exception Obj.Bad_utf8 -> err (path f ^ ": not valid UTF-8"))
      | _ -> err "!read-file expects a name");
    word "!write-file" (function
      | Obj.List [ Obj.Str f; Obj.Str v ] ->
          guard (fun () -> write [ Open_wronly; Open_creat; Open_trunc; Open_binary ] (path f) (Obj.utf8_encode v); ok [])
      | _ -> err "!write-file expects [name text]");
    word "!append-file" (function
      | Obj.List [ Obj.Str f; Obj.Str v ] ->
          guard (fun () -> write [ Open_wronly; Open_creat; Open_append; Open_binary ] (path f) (Obj.utf8_encode v); ok [])
      | _ -> err "!append-file expects [name text]");
    word "!read-bytes" (function
      | Obj.Str f -> guard (fun () -> ok [ Obj.bytes_of_string (read_all (path f)) ])
      | _ -> err "!read-bytes expects a name");
    word "!write-bytes" (function
      | Obj.List [ Obj.Str f; Obj.Bytes v ] ->
          guard (fun () -> write [ Open_wronly; Open_creat; Open_trunc; Open_binary ] (path f) (Obj.bytes_to_string v); ok [])
      | _ -> err "!write-bytes expects [name bytes]");
    word "!mkdir" (function Obj.Str d -> guard (fun () -> mkdirs (path d); ok []) | _ -> err "!mkdir expects a directory name");
    word "!remove" (function
      | Obj.Str f ->
          guard (fun () ->
              let f = path f in
              (match (Unix.lstat f).Unix.st_kind with Unix.S_DIR -> Unix.rmdir f | _ -> Unix.unlink f);
              ok [])
      | _ -> err "!remove expects a name");
    word "!rename" (function
      | Obj.List [ Obj.Str a; Obj.Str b ] -> guard (fun () -> Unix.rename (path a) (path b); ok [])
      | _ -> err "!rename expects [from to]");
    word "!temp-dir" (fun _ ->
        guard (fun () ->
            let rec fresh n =
              let d = Filename.concat (Filename.get_temp_dir_name ()) (Printf.sprintf "two-%d-%d" (Unix.getpid ()) n) in
              match Unix.mkdir d 0o700 with () -> d | exception Unix.Unix_error (Unix.EEXIST, _, _) -> fresh (n + 1)
            in
            ok [ text (fresh 0) ]));
  ]

(* The std/path module: names of files, as pure words on text. *)
let path_words =
  let word name f = { path = [ "std"; "path" ]; name; run = (fun o -> match f o with Some v -> [ v ] | None -> []) } in
  let s v = Obj.utf8_encode v in
  [
    word "join" (function
      | Obj.List (Obj.Str first :: rest) when List.for_all (function Obj.Str _ -> true | _ -> false) rest ->
          Some (text (List.fold_left (fun acc p -> match p with Obj.Str p -> Filename.concat acc (s p) | _ -> acc) (s first) rest))
      | _ -> None);
    word "dir" (function Obj.Str p -> Some (text (Filename.dirname (s p))) | _ -> None);
    word "base" (function Obj.Str p -> Some (text (Filename.basename (s p))) | _ -> None);
    word "ext" (function Obj.Str p -> Some (text (Filename.extension (s p))) | _ -> None);
    word "stem" (function Obj.Str p -> Some (text (Filename.remove_extension (Filename.basename (s p)))) | _ -> None);
  ]

(* The std/time module. A time is an integer: milliseconds since the start
   of 1970, UTC. !now and !sleep are effects; the conversions are pure. *)
let time_words =
  let pure name f = { path = [ "std"; "time" ]; name; run = (fun o -> match f o with Some v -> [ v ] | None -> []) } in
  (* days since 1970-01-01 ↔ year, month, day (proleptic Gregorian) *)
  let days_from_civil y m d =
    let y = if m <= 2 then y - 1 else y in
    let era = (if y >= 0 then y else y - 399) / 400 in
    let yoe = y - (era * 400) in
    let doy = (((153 * (if m > 2 then m - 3 else m + 9)) + 2) / 5) + d - 1 in
    let doe = (yoe * 365) + (yoe / 4) - (yoe / 100) + doy in
    (era * 146097) + doe - 719468
  in
  let civil_from_days z =
    let z = z + 719468 in
    let era = (if z >= 0 then z else z - 146096) / 146097 in
    let doe = z - (era * 146097) in
    let yoe = (doe - (doe / 1460) + (doe / 36524) - (doe / 146096)) / 365 in
    let y = yoe + (era * 400) in
    let doy = doe - ((365 * yoe) + (yoe / 4) - (yoe / 100)) in
    let mp = ((5 * doy) + 2) / 153 in
    let d = doy - (((153 * mp) + 2) / 5) + 1 in
    let m = if mp < 10 then mp + 3 else mp - 9 in
    ((if m <= 2 then y + 1 else y), m, d)
  in
  let fields ms =
    let fdiv a b = if a >= 0 then a / b else -((-a + b - 1) / b) in
    let days = fdiv ms 86_400_000 in
    let rest = ms - (days * 86_400_000) in
    let y, mo, d = civil_from_days days in
    (y, mo, d, rest / 3_600_000, rest / 60_000 mod 60, rest / 1000 mod 60, rest mod 1000)
  in
  let of_fields y mo d h mi sec ms =
    if mo < 1 || mo > 12 || d < 1 || d > 31 || h < 0 || h > 23 || mi < 0 || mi > 59 || sec < 0 || sec > 59 || ms < 0 || ms > 999 then None
    else
      let t = (days_from_civil y mo d * 86_400_000) + (h * 3_600_000) + (mi * 60_000) + (sec * 1000) + ms in
      (* reject days that do not exist, such as 30 February *)
      let y', mo', d', _, _, _, _ = fields t in
      if (y', mo', d') = (y, mo, d) then Some t else None
  in
  let int z = if Z.fits_int z && Z.geq z (Z.of_string "-100000000000000000") && Z.leq z (Z.of_string "100000000000000000") then Some (Z.to_int z) else None in
  let n i = Obj.Num (Z.of_int i) in
  [
    { path = [ "std"; "time" ]; name = "!now"; run = (fun _ -> [ Obj.Num (Z.of_float (Float.round (Unix.gettimeofday () *. 1000.))) ]) };
    {
      path = [ "std"; "time" ];
      name = "!sleep";
      run =
        (function
        | Obj.Num z as o when Z.sign z >= 0 && Z.fits_int z -> (
            let secs = float_of_int (Z.to_int z) /. 1000. in
            if not !many_jobs then (Unix.sleepf secs; [ o ])
            else
              (* other jobs run meanwhile: wait until the time has come *)
              match Hashtbl.find_opt sleeping !current_job with
              | Some t when Unix.gettimeofday () >= t -> Hashtbl.remove sleeping !current_job; [ o ]
              | Some t -> raise (Wait (Until_time t))
              | None ->
                  let t = Unix.gettimeofday () +. secs in
                  Hashtbl.replace sleeping !current_job t;
                  raise (Wait (Until_time t)))
        | _ -> []);
    };
    pure "date" (function
      | Obj.Num z -> Option.map (fun ms -> let y, mo, d, h, mi, s, f = fields ms in Obj.List [ n y; n mo; n d; n h; n mi; n s; n f ]) (int z)
      | _ -> None);
    pure "from-date" (function
      | Obj.List [ Obj.Num y; Obj.Num mo; Obj.Num d; Obj.Num h; Obj.Num mi; Obj.Num s; Obj.Num f ] -> (
          match List.map int [ y; mo; d; h; mi; s; f ] with
          | [ Some y; Some mo; Some d; Some h; Some mi; Some s; Some f ] when abs y < 1_000_000 -> Option.map n (of_fields y mo d h mi s f)
          | _ -> None)
      | _ -> None);
    pure "iso" (function
      | Obj.Num z ->
          Option.bind (int z) (fun ms ->
              let y, mo, d, h, mi, s, f = fields ms in
              if y < 0 || y > 9999 then None else Some (text (Printf.sprintf "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ" y mo d h mi s f)))
      | _ -> None);
    pure "parse-iso" (function
      | Obj.Str v -> (
          let t = Obj.utf8_encode v in
          let num a b = int_of_string_opt (String.sub t a (b - a)) in
          let len = String.length t in
          let ok_shape = len >= 20 && t.[4] = '-' && t.[7] = '-' && (t.[10] = 'T' || t.[10] = ' ') && t.[13] = ':' && t.[16] = ':' && t.[len - 1] = 'Z' in
          if not ok_shape then None
          else
            let frac =
              if len = 20 then Some 0
              else if t.[19] = '.' && len >= 22 && len <= 24 then
                Option.map (fun x -> x * (match len - 21 with 1 -> 100 | 2 -> 10 | _ -> 1)) (num 20 (len - 1))
              else None
            in
            match (num 0 4, num 5 7, num 8 10, num 11 13, num 14 16, num 17 19, frac) with
            | Some y, Some mo, Some d, Some h, Some mi, Some s, Some f -> Option.map n (of_fields y mo d h mi s f)
            | _ -> None)
      | _ -> None);
  ]

(* The std/bytes module: pure words on bytes. Splitting, joining and
   decoding are patterns (x"…" . ?'rest, u32le(?'n), utf8(?'text)); these
   are the rest. Its set ^byte, every one-byte value, is built into Obj. *)
let bytes_words =
  let word name f = { path = [ "std"; "bytes" ]; name; run = (fun o -> match f o with Some v -> [ v ] | None -> []) } in
  let idx z len = if Z.sign z >= 0 && Z.fits_int z && Z.to_int z <= len then Some (Z.to_int z) else None in
  let hexval c = match c with '0' .. '9' -> Char.code c - 48 | 'a' .. 'f' -> Char.code c - 87 | 'A' .. 'F' -> Char.code c - 55 | _ -> -1 in
  [
    word "length" (function Obj.Bytes b -> Some (Obj.Num (Z.of_int b.blen)) | _ -> None);
    word "at" (function
      | Obj.List [ Obj.Bytes b; Obj.Num i ] -> (
          match idx i (b.blen - 1) with Some i -> Some (Obj.Num (Z.of_int (Char.code b.buf.[b.boff + i]))) | None -> None)
      | _ -> None);
    word "slice" (function
      | Obj.List [ Obj.Bytes b; Obj.Num i; Obj.Num j ] -> (
          match (idx i b.blen, idx j b.blen) with Some i, Some j when i <= j -> Some (Obj.bytes_sub b i (j - i)) | _ -> None)
      | _ -> None);
    word "list" (function
      | Obj.Bytes b -> Some (Obj.List (List.init b.blen (fun i -> Obj.Num (Z.of_int (Char.code b.buf.[b.boff + i])))))
      | _ -> None);
    word "from-list" (function
      | Obj.List xs when List.for_all (function Obj.Num z -> Z.sign z >= 0 && Z.leq z (Z.of_int 255) | _ -> false) xs ->
          Some (Obj.bytes_of_string (String.concat "" (List.map (function Obj.Num z -> String.make 1 (Char.chr (Z.to_int z)) | _ -> "") xs)))
      | _ -> None);
    word "hex" (function
      | Obj.Bytes b -> Some (text (String.concat "" (List.init b.blen (fun i -> Printf.sprintf "%02x" (Char.code b.buf.[b.boff + i])))))
      | _ -> None);
    word "from-hex" (function
      | Obj.Str v ->
          let t = Obj.utf8_encode v in
          let n = String.length t in
          if n mod 2 <> 0 || not (String.for_all (fun c -> hexval c >= 0) t) then None
          else Some (Obj.bytes_of_string (String.init (n / 2) (fun i -> Char.chr ((hexval t.[2 * i] * 16) + hexval t.[(2 * i) + 1]))))
      | _ -> None);
  ]

(* The std/bits module: bit operations on integers, as pure words. A
   result outside the default 64-bit range is no answer. *)
let bits_words =
  let word name f = { path = [ "std"; "bits" ]; name; run = (fun o -> match f o with Some v -> [ v ] | None -> []) } in
  let num z = if Z.leq Build.default_lo z && Z.leq z Build.default_hi then Some (Obj.Num z) else None in
  let bin name f = word name (function Obj.List [ Obj.Num a; Obj.Num b ] -> num (f a b) | _ -> None) in
  let shift name f =
    word name (function
      | Obj.List [ Obj.Num a; Obj.Num k ] when Z.sign k >= 0 && Z.leq k (Z.of_int 128) -> num (f a (Z.to_int k))
      | _ -> None)
  in
  [
    bin "and" Z.logand; bin "or" Z.logor; bin "xor" Z.logxor;
    shift "shl" Z.shift_left; shift "shr" Z.shift_right;
    (* not, within a width: [a bits] *)
    word "not" (function
      | Obj.List [ Obj.Num a; Obj.Num w ] when Z.sign a >= 0 && Z.sign w > 0 && Z.leq w (Z.of_int 64) && Z.numbits a <= Z.to_int w ->
          num (Z.logxor a (Z.pred (Z.shift_left Z.one (Z.to_int w))))
      | _ -> None);
    word "count" (function Obj.Num a when Z.sign a >= 0 -> Some (Obj.Num (Z.of_int (Z.popcount a))) | _ -> None);
  ]

(* The std/net module: TCP. A connection is a handle like any other, read
   and written with std/io; problems are [std/net:error why]. *)
let net_words =
  let word name run = { path = [ "std"; "net" ]; name; run } in
  let ok vs = [ Obj.List (sym "std/net:ok" :: vs) ] in
  let err why = [ Obj.List [ sym "std/net:error"; text why ] ] in
  let guard f = try f () with Unix.Unix_error (c, _, _) -> err (Unix.error_message c) | Sys_error m -> err m | Not_found -> err "unknown host" in
  (* once a program uses a socket, writing to a closed one is an error
     answer, not the end of the program *)
  let no_sigpipe () = try Sys.set_signal Sys.sigpipe Sys.Signal_ignore with Invalid_argument _ -> () in
  let enc_of = function
    | [] -> Some Utf8
    | [ Obj.Sym e ] -> List.assoc_opt e encodings
    | _ -> None
  in
  let port z = if Z.sign z >= 0 && Z.leq z (Z.of_int 65535) then Some (Z.to_int z) else None in
  let addresses host p =
    List.map (fun (a : Unix.addr_info) -> a.ai_addr)
      (Unix.getaddrinfo host (string_of_int p) [ Unix.AI_SOCKTYPE Unix.SOCK_STREAM; Unix.AI_FAMILY Unix.PF_INET ])
  in
  let stream fd enc =
    no_sigpipe ();
    make { input = Some (reader fd); output = Some (Unix.out_channel_of_descr fd); process = false; back = ref []; enc }
  in
  let show_addr = function
    | Unix.ADDR_INET (a, p) -> Unix.string_of_inet_addr a ^ ":" ^ string_of_int p
    | Unix.ADDR_UNIX f -> f
  in
  [
    word "!connect" (function
      | Obj.List (Obj.Str host :: Obj.Num p :: rest) -> (
          match (port p, enc_of rest) with
          | Some p, Some enc ->
              guard (fun () ->
                  match addresses (Obj.utf8_encode host) p with
                  | [] -> err "unknown host"
                  | addrs ->
                      let rec try_each last = function
                        | [] -> err last
                        | a :: more -> (
                            let fd = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
                            match Unix.connect fd a with
                            | () -> ok [ stream fd enc ]
                            | exception Unix.Unix_error (c, _, _) -> Unix.close fd; try_each (Unix.error_message c) more)
                      in
                      try_each "could not connect" addrs)
          | _ -> err "!connect expects [host port] or [host port encoding], with a port from 0 to 65535")
      | _ -> err "!connect expects [host port] or [host port encoding]");
    word "!listen" (function
      | Obj.List [ Obj.Str host; Obj.Num p ] -> (
          match port p with
          | Some p ->
              guard (fun () ->
                  match addresses (Obj.utf8_encode host) p with
                  | [] -> err "unknown host"
                  | a :: _ ->
                      let fd = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
                      (try
                         Unix.setsockopt fd Unix.SO_REUSEADDR true;
                         Unix.bind fd a;
                         Unix.listen fd 64
                       with e -> Unix.close fd; raise e);
                      incr next;
                      Hashtbl.replace listeners !next fd;
                      let actual = match Unix.getsockname fd with Unix.ADDR_INET (_, p) -> p | _ -> p in
                      ok [ Obj.Handle !next; Obj.Num (Z.of_int actual) ])
          | None -> err "!listen expects a port from 0 to 65535")
      | _ -> err "!listen expects [host port]");
    word "!accept" (fun o ->
        let h, rest = match o with Obj.List (h :: rest) -> (h, rest) | h -> (h, []) in
        match (h, enc_of rest) with
        | Obj.Handle n, Some enc when Hashtbl.mem listeners n ->
            let lfd = Hashtbl.find listeners n in
            if !many_jobs && (match Unix.select [ lfd ] [] [] 0.0 with [], _, _ -> true | _ -> false) then raise (Wait (Until_readable lfd));
            guard (fun () ->
                flush_all ();
                let fd, peer = Unix.accept lfd in
                ok [ stream fd enc; text (show_addr peer) ])
        | _ -> err "!accept expects a listener, or [listener encoding]");
  ]

(* The std/job module: a job's mailbox, and waiting for a job to finish. *)
let job_words =
  let word name run = { path = [ "std"; "job" ]; name; run } in
  [
    word "!self" (fun _ -> [ Obj.Job !current_job ]);
    word "!send" (function
      | Obj.List [ Obj.Job j; msg ] as o ->
          (* a message to a job that has finished is dropped *)
          (match Hashtbl.find_opt mailboxes j with
           | Some box when not (Hashtbl.mem finished j) -> box := !box @ [ msg ]; incr mail_version
           | _ -> ());
          [ o ]
      | _ -> []);
    word "!take" (fun set ->
        if not (Obj.is_set set) then []
        else
          let box = match Hashtbl.find_opt mailboxes !current_job with Some b -> b | None -> ref [] in
          let rec first seen = function
            | [] -> None
            | m :: rest -> if Obj.mem m set then Some (m, List.rev_append seen rest) else first (m :: seen) rest
          in
          match first [] !box with
          | Some (m, others) -> box := others; [ m ]
          | None -> raise (Wait Until_message));
    word "!wait" (function
      | Obj.Job j -> (
          match Hashtbl.find_opt finished j with
          | Some r -> [ r ]
          | None -> if j = !current_job then [] else raise (Wait (Until_job j)))
      | _ -> []);
  ]

let all = all @ net_words @ job_words @ vec_words @ float_words @ os_words @ proc_words @ text_words @ int_words @ fs_words @ path_words @ time_words @ bytes_words @ bits_words

let find k = List.find (fun b -> String.concat "/" b.path ^ "." ^ b.name = k) all
