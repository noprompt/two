((comment) @comment
 (#set! priority 110))

["get" "set" "die" "exe" "new" "all" "any" "one" "job" "end"] @keyword
"req" @keyword.import

(word_declaration name: (local_word) @function)
(call word: [(local_word) (qualified_word)] @function.call)
(module_path) @module

[(kind_name) (qualified_kind) (set_name) (local_set) (qualified_set)] @type
(builtin_type) @type.builtin
[(function_name) (unary_function)] @function.builtin

[(variable) (custom_variable_name)] @variable
(symbol) @constant
(integer) @number
(float) @number.float
[(string) (bytes)] @string

["." "\\." "*" "+" "|" ";"] @operator
["(" ")" "{" "}" "[" "]" "<" ">" "^("] @punctuation.bracket
