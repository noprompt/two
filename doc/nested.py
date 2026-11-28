# Exact plans (count + decode) for nested, linear set patterns, checked against brute force.
# See doc/two.md §4.5, "Exact plans for nested set patterns". Run with: python3 doc/nested.py
#
# Patterns:  ('var', name) | ('atom', a) | ('single', q) | ('op', '.' or '\\.', [operands])
# where every operand of an op is a ('single', q) or a ('var', name).
# Objects:   ints (atoms) and frozensets.
import random
from itertools import product

def key(w):
    return (0, w) if isinstance(w, int) else (1, tuple(sorted(key(x) for x in w)))

def elems(S):
    return sorted(S, key=key)

# ---------------------------------------------------------------- brute force
def brute(p, w):
    t = p[0]
    if t == 'var':   return [{p[1]: w}]
    if t == 'atom':  return [{}] if w == p[1] else []
    if t == 'single':
        if isinstance(w, frozenset) and len(w) == 1:
            return brute(p[1], next(iter(w)))
        return []
    _, op, ops = p
    if not isinstance(w, frozenset): return []
    es = elems(w); k = len(ops); out = []
    choices = range(1, 2**k) if op == '.' else [1 << j for j in range(k)]
    if k == 0: return [{}] if not es else []
    for lab in product(choices, repeat=len(es)):
        parts = [frozenset(e for e, l in zip(es, lab) if l >> j & 1) for j in range(k)]
        subs = [brute(o, W) for o, W in zip(ops, parts)]
        for combo in product(*subs):
            s = {}
            for d in combo: s.update(d)
            out.append(s)
    return out

# ---------------------------------------------------------------- the exact plan
def split_ops(ops):
    qs = [o[1] for o in ops if o[0] == 'single']
    vs = [o[1] for o in ops if o[0] == 'var']
    return qs, vs

def options(op, m, v, cs):
    """For one element with inner counts cs[j], yield (B, weight): B = set of singleton
    positions that take this element (as a bitmask), weight = ways to finish this element."""
    full = (1 << m) - 1
    if op == '.':
        if v >= 1: yield 0, 2**v - 1             # covered by rests only (non-empty subset)
        sub = full
        while sub:                               # every non-empty subset of positions
            w = 2**v
            for j in range(m):
                if sub >> j & 1: w *= cs[j]
            if w: yield sub, w
            sub = (sub - 1) & full
    else:
        if v >= 1: yield 0, v                    # goes to exactly one rest variable
        for j in range(m):
            if cs[j]: yield 1 << j, cs[j]        # goes to exactly one singleton

def table(op, qs, v, es):
    m = len(qs); full = (1 << m) - 1
    cs = [[count(q, e) for q in qs] for e in es]
    D = [[0] * (full + 1) for _ in range(len(es) + 1)]
    D[len(es)][full] = 1
    for i in range(len(es) - 1, -1, -1):
        for U in range(full + 1):
            D[i][U] = sum(w * D[i + 1][U | B]
                          for B, w in options(op, m, v, cs[i]) if not (U & B))
    return cs, D

def count(p, w):
    t = p[0]
    if t == 'var':   return 1
    if t == 'atom':  return int(w == p[1])
    if t == 'single':
        return count(p[1], next(iter(w))) if isinstance(w, frozenset) and len(w) == 1 else 0
    _, op, ops = p
    if not isinstance(w, frozenset): return 0
    qs, vs = split_ops(ops)
    _, D = table(op, qs, len(vs), elems(w))
    return D[0][0]

def decode(p, w, i):
    t = p[0]
    if t == 'var':   return {p[1]: w}
    if t == 'atom':  return {}
    if t == 'single': return decode(p[1], next(iter(w)), i)
    _, op, ops = p
    qs, vs = split_ops(ops); m, v = len(qs), len(vs)
    es = elems(w); cs, D = table(op, qs, v, es)
    U = 0; sub = {}; picked = [None] * m; inner = [None] * m; rest = [set() for _ in vs]
    for n_, e in enumerate(es):
        for B, wt in options(op, m, v, cs[n_]):
            if U & B: continue
            block = wt * D[n_ + 1][U | B]
            if i < block: break
            i -= block
        i, local = divmod(i, wt)                 # local index: this element's choices
        # this element's own digits: rest-variable label, then inner answers of each q_j in B
        if B == 0:
            if op == '.':
                local, d = divmod(local, 2**v - 1); mask = d + 1
            else:
                local, d = divmod(local, v); mask = 1 << d
        else:
            if op == '.':
                local, mask = divmod(local, 2**v)
            else:
                mask = 0
            for j in range(m):
                if B >> j & 1:
                    local, inner[j] = divmod(local, cs[n_][j]); picked[j] = e
        for r in range(v):
            if mask >> r & 1: rest[r].add(e)
        U |= B
    for j in range(m):
        sub.update(decode(qs[j], picked[j], inner[j]))
    for r, name in enumerate(vs):
        sub[name] = frozenset(rest[r])
    return sub

# ---------------------------------------------------------------- random testing
def rand_obj(depth, rng):
    if depth == 0 or rng.random() < 0.3: return rng.randrange(3)
    return frozenset(rand_obj(depth - 1, rng) for _ in range(rng.randrange(4)))

def rand_pat(depth, rng, names):
    def fresh(): names[0] += 1; return f'v{names[0]}'
    r = rng.random()
    if depth == 0 or r < 0.25: return ('var', fresh())
    if r < 0.35: return ('atom', rng.randrange(3))
    op = rng.choice(['.', '\\.'])
    ops = []
    for _ in range(rng.randrange(1, 4)):
        ops.append(('single', rand_pat(depth - 1, rng, names)) if rng.random() < 0.6
                   else ('var', fresh()))
    return ('op', op, ops)

def canon(s):
    return tuple(sorted((k, key(x)) for k, x in s.items()))

if __name__ == '__main__':
    rng = random.Random(0); checked = 0; nonzero = 0
    for trial in range(3000):
        p = rand_pat(3, rng, [0]); w = rand_obj(3, rng)
        b = brute(p, w); N = count(p, w)
        assert N == len(b), (p, w, N, len(b))
        got = [canon(decode(p, w, i)) for i in range(N)]
        assert len(set(got)) == N and set(got) == {canon(s) for s in b}, (p, w)
        checked += 1; nonzero += N > 0
    print(f"{checked} random nested patterns checked ({nonzero} with answers)")

    # the worked example from the doc
    S = frozenset({frozenset({1, 2}), frozenset({3}), frozenset()})
    pat = ('op', '\\.', [('single', ('op', '.', [('single', ('var', 'a')), ('var', 'b')])), ('var', 'r')])
    print("{ {?a} . ?b } \\. ?r  against", "{{1 2} {3} {}}:", count(pat, S), "answers")
