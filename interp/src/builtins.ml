(* Builtin words (doc/two.md §5.5): words in root-level modules, implemented
   natively. Each one takes the current object and returns its answers; an
   empty list is failure. Effects happen when the search reaches the call,
   once per branch that reaches it. *)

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

let all =
  [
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
