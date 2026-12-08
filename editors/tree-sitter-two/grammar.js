// The reference productions are in interp/src/parser.ml.
const name = /[A-Za-z0-9_-]+/;
const path = /[A-Za-z_-][A-Za-z0-9_-]*(\/[A-Za-z0-9_-]+)*/;
const floatTypes = ['^f8', '^f8e4m3', '^f8e5m2', '^f16', '^f32', '^f64'];
const integerType = /\^[ui][0-9]+/;

function joined(rule, operator) {
  return seq(rule, repeat1(seq(operator, rule)));
}

module.exports = grammar({
  name: 'two',

  // Comments themselves are declarations or controls in the reference parser.
  extras: _ => [/[ \t\r\n]/],

  rules: {
    source_file: $ => repeat(choice(
      $.comment, $.require_declaration, $.word_declaration,
      $.kind_declaration, $.set_declaration,
    )),

    comment: _ => token(/\/\/\/[^\n]*/),
    require_declaration: $ => seq('req', field('module', $.module_path)),
    module_path: _ => path,

    word_declaration: $ => seq(
      field('name', $.local_word),
      field('body', choice($.block, $.control_group)),
    ),
    local_word: _ => token(seq(/[.!]/, name)),
    qualified_word: _ => token(seq(path, /[.!]/, name)),

    kind_declaration: $ => seq(
      field('name', $.kind_name), '{', repeat($.kind_rule), '}',
    ),
    kind_name: _ => token(seq(/@!?/, name)),
    kind_rule: $ => seq(choice('new', 'set', 'get', 'end'), $.block),
    set_declaration: $ => seq(field('name', alias($.local_set, $.set_name)), field('value', $._pattern)),
    builtin_type: _ => token(choice(integerType, ...floatTypes)),
    local_set: _ => /\^([a-hj-tv-z][A-Za-z0-9_-]*|[iu]([A-Za-z_-][A-Za-z0-9_-]*)?)/,
    qualified_set: _ => token(seq(path, '^', name)),

    block: $ => seq('{', $._control, '}'),
    control_group: $ => seq('(', $._control, ')'),
    _control: $ => choice($.sequence, $.alternatives, $.soft_cut),
    sequence: $ => repeat1($._control_atom),
    alternatives: $ => joined($.sequence, '|'),
    soft_cut: $ => joined($.sequence, ';'),

    _control_atom: $ => choice(
      $.pattern_control, $.call, $.quantifier, $.block, $.control_group, $.comment,
    ),
    pattern_control: $ => seq(choice('get', 'set', 'nop', 'die', 'new'), $._pattern),
    call: $ => seq('exe', field('word', choice($.local_word, $.qualified_word))),
    quantifier: $ => seq(choice('all', 'any', 'one', 'job'), $._control_atom),

    _pattern: $ => choice($._term, $.concatenation, $.disjoint_union, $.addition),
    concatenation: $ => joined($._term, '.'),
    disjoint_union: $ => joined($._term, '\\.'),
    addition: $ => joined($._term, '+'),
    _term: $ => choice($._primary, $.product),
    product: $ => joined($._primary, '*'),
    _primary: $ => choice($._base, $.width_pattern),
    width_pattern: $ => seq(
      field('value', $._base),
      field('width', alias(token.immediate(choice(integerType, ...floatTypes)), $.builtin_type)),
    ),

    _base: $ => choice(
      $.integer, $.float, $.string, $.bytes, $.variable, $.custom_variable,
      $.symbol, $.builtin_type, $.local_set, $.qualified_set,
      $.list, $.set, $.vector, $.pattern_group, $.entry, $.pattern_function,
      $.language_pattern,
    ),
    integer: _ => /-?[0-9]+/,
    float: _ => token(choice(
      /-?[0-9]+(\.[0-9]+([eE][+-]?[0-9]+)?|[eE][+-]?[0-9]+)/,
      'inf', '-inf', 'nan',
    )),
    string: _ => token(/"([^"\\]|\\[\s\S])*"/),
    bytes: _ => token(choice(/x"([ ]*[0-9a-fA-F][ ]*[0-9a-fA-F])*[ ]*"/, /b"([\x00-\x21\x23-\x5b\x5d-\x7f]|\\[\s\S])*"/)),
    variable: _ => token(seq('?/', name)),
    custom_variable: $ => seq(
      field('kind', choice($.kind_name, $.qualified_kind)),
      field('name', $.custom_variable_name),
    ),
    qualified_kind: _ => token(seq(path, /@!?/, name)),
    custom_variable_name: _ => token.immediate(seq('/', name)),
    symbol: _ => token(seq(optional(path), ':', name)),

    list: $ => seq('[', repeat($._pattern), ']'),
    set: $ => seq('{', repeat($._pattern), '}'),
    vector: $ => seq('<', repeat($._pattern), '>'),
    pattern_group: $ => seq('(', $._pattern, ')'),
    entry: $ => seq('(', field('key', $._pattern), field('value', $._pattern), ')'),
    language_pattern: $ => seq('^(', repeat1($._pattern), ')'),

    pattern_function: $ => choice(
      seq(alias(choice('max', 'min'), $.function_name), token.immediate('('), repeat1($._pattern), ')'),
      seq(alias('many', $.function_name), token.immediate('('), $._pattern, optional(seq($._pattern, optional($._pattern))), ')'),
      seq(alias('sized', $.function_name), token.immediate('('), $._pattern, $._pattern, ')'),
      seq($.unary_function, token.immediate('('), $._pattern, ')'),
    ),
    unary_function: _ => token(choice(
      'in', 'char', 'byte', 'utf8', 'latin1', 'utf16le', 'utf16be',
      /[ui](8|(16|32|64)(le|be))/,
      /f(32|64)(le|be)/,
    )),
  },
});
