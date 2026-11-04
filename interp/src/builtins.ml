(* Builtin words (doc/two.md §5.5): words in root-level modules, implemented
   natively. Each one takes the current object and returns its answers; an
   empty list is failure. Effects happen when the search reaches the call,
   once per branch that reaches it.

   Errors are answers, not failures: a builtin that can go wrong answers
   [io:ok value] or [io:error reason]. *)

type t = { path : string list; name : string; run : Obj.t -> Obj.t list }

let ok v = Obj.List [ Obj.Sym "io:ok"; v ]
let error why = Obj.List [ Obj.Sym "io:error"; why ]
let text s =
  match Obj.utf8_decode s with
  | a -> Obj.Str (Obj.str_of_array a)
  | exception Obj.Bad_utf8 -> Obj.Str (Obj.str_of_array (Array.init (String.length s) (fun i -> Char.code s.[i])))

let all =
  [
    {
      path = [ "io" ];
      name = "read";
      run =
        (fun o ->
          match o with
          | Obj.Str path -> (
              try
                let ic = open_in_bin (Obj.utf8_encode path) in
                let s = really_input_string ic (in_channel_length ic) in
                close_in ic;
                match Obj.utf8_decode s with
                | a -> [ ok (Obj.Str (Obj.str_of_array a)) ]
                | exception Obj.Bad_utf8 -> [ error (text "the file is not valid UTF-8") ]
              with Sys_error m -> [ error (text m) ])
          | _ -> [ error (text "io.read expects a file name") ]);
    };
    {
      path = [ "io" ];
      name = "print";
      run =
        (fun o ->
          print_endline (Obj.to_string o);
          [ o ]);
    };
    {
      path = [ "io" ];
      name = "write";
      run =
        (fun o ->
          match o with
          | Obj.Str v -> print_string (Obj.utf8_encode v); flush stdout; [ o ]
          | _ -> []);
    };
  ]

let find k =
  List.find
    (fun b -> String.concat "/" b.path ^ "." ^ b.name = k)
    all
