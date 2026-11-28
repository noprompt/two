(* Kinds available everywhere. *)
let source =
  {|
@mut {
  new { nop "the state is the value" }
  set { set [?/in ?/cur]  get ?/in }
  get { set ?/v  get [?/v ?/v] }
}
|}
