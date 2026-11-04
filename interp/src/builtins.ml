(* Builtin words (doc/two.md §5.5): words in root-level modules, implemented
   natively. Each one takes the current object and returns its answers; an
   empty list is failure. Effects happen when the search reaches the call,
   once per branch that reaches it.

   Errors are answers, not failures: a builtin that can go wrong answers
   [io:ok value] or [io:error reason]. *)

type t = { path : string list; name : string; run : Obj.t -> Obj.t list }

let bytes_of = function
  | Obj.List xs ->
      let b = Buffer.create (List.length xs) in
      if
        List.for_all
          (function
            | Obj.Num v when Z.sign v >= 0 && Z.lt v (Z.of_int 256) ->
                Buffer.add_char b (Char.chr (Z.to_int v));
                true
            | _ -> false)
          xs
      then Some (Buffer.contents b)
      else None
  | _ -> None

let ok v = Obj.List [ Obj.Sym "io:ok"; v ]
let error why = Obj.List [ Obj.Sym "io:error"; why ]
let text s = Obj.List (List.init (String.length s) (fun i -> Obj.Num (Z.of_int (Char.code s.[i]))))

let all =
  [
    {
      path = [ "io" ];
      name = "read";
      run =
        (fun o ->
          match bytes_of o with
          | None -> [ error (text "io.read expects a file name") ]
          | Some path -> (
              try
                let ic = open_in_bin path in
                let s = really_input_string ic (in_channel_length ic) in
                close_in ic;
                [ ok (text s) ]
              with Sys_error m -> [ error (text m) ]));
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
          match bytes_of o with
          | Some s -> print_string s; flush stdout; [ o ]
          | None -> []);
    };
  ]

let find k =
  List.find
    (fun b -> String.concat "/" b.path ^ "." ^ b.name = k)
    all
