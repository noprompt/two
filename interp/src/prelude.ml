(* Kinds available everywhere. *)
let source =
  {|
@mut {
  new { /// "the state is the value" }
  set { set [?'in ?'cur]  get ?'in }
  get { set ?'v  get [?'v ?'v] }
}
|}

(* These words run as ordinary Two so that die uses the evaluator's usual
   exception path, including when the word is called from a job. *)
let result_source =
  {|
/// "Unwrap a success answer, or stop with the exception's reason."
.ok
{  set [:ok]
   get []
|  set [:ok ?'value]
   get ?'value
|  set [:ok ?'first ?'second] . ?'rest
   get [?'first ?'second] . ?'rest
|  set [:error ?'why]
   die ?'why }
|}

let result_modules = [ "io"; "fs"; "net"; "proc" ]
