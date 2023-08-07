# two

The notation `&<name>` is used to denote a unique name within a given scope.

    json {
        null 
        {   (   set [:set] . ?x 
            ;   set [:get] . ?x
            )
            get [:set, :null]
        }
        encode { 
            set @null get "null"
        ;   set [?x] . ?xs
            get ?x 
            exe encode set ?x-encoded
            get ?xs 
            exe encode set ?xs-encoded
            ( set ""
              get ?x-encoded
            ; get ?x-enocded . ", " . ?xs-encoded
            )
            
        }
        decode { set "null" get @null }
        
        get [@null, @null]
        exe encode nop "[null, null]"
    }
    mod json

The notation `@<name>/<id>` is a variable with the id <id> whose state is
managed by the control defined by <name>. For example `@box/1` is a variable
with id `1` whose state is managed by the control defined by `box`.

    get 1      nop "Object is 1"
    set @box/1 nop "Value of @box/1 is [1]"
    get 2      nop "Object is 2"
    set @box/1 nop "Value of @box/1 is [1, 2]"
    get @box/1 nop "Object is 2, Value of @box/1 is [1]"
    get @box/1 nop "Object is 1, Value of @box/1 is []"
    get @box/1 nop "Fail"

When `set @box/1` is executed, the runtime will set the current object to
`(&set, value)` if `@box/1` is not bound, or to (&set, old, value) if it is
bound. The runtime will then execute the control defined by `box` and set
the value of `@box/1` to the object set by the control if successful.

When `get @box/1` is executed, the runtime will set the current object to
`(&get, value)` if `@box/1` is bound to `value`. The runtime will then
execute the control defined by `box` and set the value of `@box/1` to the
object set by the control if it successfully returns a tuple.
