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
type encoding = Utf8 | Latin1 | Ascii | Utf16le | Utf16be

let encodings =
  [ ("std/io:utf8", Utf8); ("std/io:latin1", Latin1); ("std/io:ascii", Ascii); ("std/io:utf16le", Utf16le); ("std/io:utf16be", Utf16be) ]

let enc_name e = fst (List.find (fun (_, e') -> e = e') encodings)

(* A stream behind one or more handles. Push back belongs to the stream, so
   every handle to it sees the same characters. *)
type stream = {
  input : in_channel option;
  output : out_channel option;
  process : bool;          (* a process stream: closing a handle never closes it *)
  back : int list ref;     (* pushed-back code points *)
  enc : encoding;
}

let stdin_stream = { input = Some stdin; output = None; process = true; back = ref []; enc = Utf8 }
let stdout_stream = { input = None; output = Some stdout; process = true; back = ref []; enc = Utf8 }
let stderr_stream = { input = None; output = Some stderr; process = true; back = ref []; enc = Utf8 }

exception Bad_input of string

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

(* One character, decoded from the stream's encoding. *)
let decode enc ic =
  match enc with
  | Utf8 -> ( try read_char ic with Obj.Bad_utf8 -> raise (Bad_input "the input is not valid UTF-8"))
  | Latin1 -> Char.code (input_char ic)
  | Ascii ->
      let b = Char.code (input_char ic) in
      if b > 127 then raise (Bad_input "the input is not ASCII") else b
  | Utf16le | Utf16be ->
      let bad () = raise (Bad_input "the input is not valid UTF-16") in
      let unit first =
        let a = try Char.code (input_char ic) with End_of_file when not first -> bad () in
        let b = try Char.code (input_char ic) with End_of_file -> bad () in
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
  let fits c = match enc with Utf8 | Utf16le | Utf16be -> true | Latin1 -> c <= 255 | Ascii -> c <= 127 in
  match Array.find_opt (fun c -> not (fits c)) cs with
  | Some c -> Error c
  | None -> (
      match enc with
      | Utf8 -> Ok (Obj.utf8_encode v)
      | Latin1 | Ascii -> Ok (String.init (Array.length cs) (fun i -> Char.chr cs.(i)))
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

let guard f = try f () with Sys_error m -> [ error m ]

let open_ ?(enc = Utf8) mode name =
  guard (fun () ->
      match (mode, name) with
      | Obj.Sym "std/io:read", Obj.Sym "std/io:stdin" -> [ ok (make { stdin_stream with enc }) ]
      | Obj.Sym "std/io:write", Obj.Sym "std/io:stdout" -> [ ok (make { stdout_stream with enc }) ]
      | Obj.Sym "std/io:write", Obj.Sym "std/io:stderr" -> [ ok (make { stderr_stream with enc }) ]
      | Obj.Sym "std/io:read", Obj.Str path ->
          [ ok (make { input = Some (open_in_bin (Obj.utf8_encode path)); output = None; process = false; back = ref []; enc }) ]
      | Obj.Sym "std/io:write", Obj.Str path ->
          [ ok (make { input = None; output = Some (open_out_bin (Obj.utf8_encode path)); process = false; back = ref []; enc }) ]
      | Obj.Sym "std/io:append", Obj.Str path ->
          let oc = open_out_gen [ Open_wronly; Open_creat; Open_append; Open_binary ] 0o644 (Obj.utf8_encode path) in
          [ ok (make { input = None; output = Some oc; process = false; back = ref []; enc }) ]
      | _ -> [ error "!open expects [mode name] or [mode name encoding], with mode std/io:read, std/io:write or std/io:append" ])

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
        | Some ({ back = { contents = c :: rest }; _ } as s) -> s.back := rest; [ ok (char_obj c) ]
        | Some { input = Some ic; enc; _ } -> (
            try [ ok (char_obj (decode enc ic)) ] with
            | End_of_file -> [ at_end ]
            | Bad_input why -> [ error why ]
            | Sys_error m -> [ error m ])
        | Some _ -> [ error "this handle is not open for reading" ]
        | None -> [ error "!read expects a handle" ]);
    native "!unread" (function
      | Obj.List [ h; Obj.Str v ] when v.len = 1 -> (
          match stream_of h with
          | Some ({ input = Some _; _ } as s) -> s.back := Obj.str_get v 0 :: !(s.back); [ ok0 ]
          | _ -> [ error "!unread expects a handle open for reading" ])
      | _ -> [ error "!unread expects [handle character]" ]);
    native "!write" (function
      | Obj.List [ h; Obj.Str v ] -> (
          match stream_of h with
          | Some { output = Some oc; enc; _ } -> (
              match encode enc v with
              | Ok bytes -> guard (fun () -> output_string oc bytes; [ ok0 ])
              | Error c ->
                  [ error (Printf.sprintf "%s cannot be written in %s" (Obj.quote (Obj.str_of_array [| c |])) (enc_name enc)) ])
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

let all = all @ vec_words @ float_words @ os_words @ proc_words

let find k = List.find (fun b -> String.concat "/" b.path ^ "." ^ b.name = k) all
