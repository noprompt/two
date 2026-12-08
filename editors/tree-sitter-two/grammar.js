// The reference productions are in interp/src/parser.ml.
const name = /[A-Za-z0-9_-]+/;
const path = /[A-Za-z_-][A-Za-z0-9_-]*(\/[A-Za-z0-9_-]+)*/;
const floatTypes = ['^f8', '^f8e4m3', '^f8e5m2', '^f16', '^f32', '^f64'];
const integerType = /\^[ui][0-9]+/;

function joined(rule, operator) {
  return seq(rule, repeat1(seq(operator, rule)));
}

// The comment operand has the same syntax as a pattern, plus inert word
// references. The aliases keep the visible nodes identical in both contexts.
const patternRules = {
  _pattern: ($, ref) => choice(ref('_term'), ref('concatenation'), ref('disjoint_union'), ref('addition')),
  concatenation: ($, ref) => joined(ref('_term'), '.'),
  disjoint_union: ($, ref) => joined(ref('_term'), '\\.'),
  addition: ($, ref) => joined(ref('_term'), '+'),
  _term: ($, ref) => choice(ref('_primary'), ref('product')),
  product: ($, ref) => joined(ref('_primary'), '*'),
  _primary: ($, ref) => choice(ref('_base'), ref('width_pattern')),
  width_pattern: ($, ref) => seq(
    field('value', ref('_base')),
    field('width', alias(token.immediate(choice(integerType, ...floatTypes)), $.builtin_type)),
  ),

  _base: ($, ref, wordRefs) => choice(
    $.integer, $.float, $.string, $.bytes, $.variable, $.custom_variable,
    $.symbol, $.builtin_type, $.local_set, $.qualified_set,
    ref('list'), ref('set'), ref('vector'), ref('pattern_group'), ref('entry'), ref('pattern_function'),
    ref('language_pattern'), ...wordRefs,
  ),
  list: ($, ref) => seq('[', repeat(ref('_pattern')), ']'),
  set: ($, ref) => seq('{', repeat(ref('_pattern')), '}'),
  vector: ($, ref) => seq('<', repeat(ref('_pattern')), '>'),
  pattern_group: ($, ref) => seq('(', ref('_pattern'), ')'),
  entry: ($, ref) => seq('(', field('key', ref('_pattern')), field('value', ref('_pattern')), ')'),
  language_pattern: ($, ref) => seq('^(', repeat1(ref('_pattern')), ')'),

  pattern_function: ($, ref) => choice(
    seq(alias(choice('max', 'min'), $.function_name), token.immediate('('), repeat1(ref('_pattern')), ')'),
    seq(alias('many', $.function_name), token.immediate('('), ref('_pattern'), optional(seq(ref('_pattern'), optional(ref('_pattern')))), ')'),
    seq(alias('sized', $.function_name), token.immediate('('), ref('_pattern'), ref('_pattern'), ')'),
    seq($.unary_function, token.immediate('('), ref('_pattern'), ')'),
  ),
};

function patterns(inComment) {
  const ruleName = name => inComment ? `_comment_${name}` : name;
  return Object.fromEntries(Object.entries(patternRules).map(([name, rule]) => [
    ruleName(name), $ => rule($, target => {
      const node = $[ruleName(target)];
      return inComment && !target.startsWith('_') ? alias(node, $[target]) : node;
    }, inComment ? [$.local_word, $.qualified_word] : []),
  ]));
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

    comment: $ => seq('///', field('operand', $._comment__pattern)),
    require_declaration: $ => seq('req', field('module', $.module_path)),
    module_path: _ => path,

    word_declaration: $ => seq(
      field('name', $.local_word),
      field('body', choice($.block, $.control_group)),
    ),
    local_word: _ => token(seq(/[.!]/, name)),
    qualified_word: _ => token(seq(path, /[.!]/, name)),

    kind_declaration: $ => seq(
      field('name', $.kind_name), '{', repeat(choice($.kind_rule, $.comment)), '}',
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
    pattern_control: $ => seq(choice('get', 'set', 'die', 'new'), $._pattern),
    call: $ => seq('exe', field('word', choice($.local_word, $.qualified_word))),
    quantifier: $ => seq(choice('all', 'any', 'one', 'job'), $._control_atom),

    integer: _ => /-?[0-9]+/,
    float: _ => token(choice(
      /-?[0-9]+(\.[0-9]+([eE][+-]?[0-9]+)?|[eE][+-]?[0-9]+)/,
      'inf', '-inf', 'nan',
    )),
    string: _ => token(/"([^"\\]|\\[\s\S])*"/),
    bytes: _ => token(choice(/x"([ ]*[0-9a-fA-F][ ]*[0-9a-fA-F])*[ ]*"/, /b"([\x00-\x21\x23-\x5b\x5d-\x7f]|\\[\s\S])*"/)),
    variable: _ => token(seq("?'", name)),
    custom_variable: $ => seq(
      field('kind', choice($.kind_name, $.qualified_kind)),
      field('name', $.custom_variable_name),
    ),
    qualified_kind: _ => token(seq(path, /@!?/, name)),
    custom_variable_name: _ => token.immediate(seq("'", name)),
    symbol: _ => token(seq(optional(path), ':', name)),

    ...patterns(false),
    ...patterns(true),

    unary_function: _ => token(choice(
      'in', 'char', 'byte', 'utf8', 'latin1', 'utf16le', 'utf16be',
      /[ui](8|(16|32|64)(le|be))/,
      /f(32|64)(le|be)/,
    )),
  },
});
