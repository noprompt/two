; Module-level names are statically scoped. Pattern variable bindings
; depend on which controls run.
(source_file) @local.scope
(word_declaration name: (local_word) @local.definition.function)
(set_declaration name: (set_name) @local.definition.type)
(kind_declaration name: (kind_name) @local.definition.type)
(call word: (local_word) @local.reference)
(local_set) @local.reference
; Qualified kinds resolve in their named modules.
(custom_variable kind: (kind_name) @local.reference)
