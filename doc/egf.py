# See doc/two.md §4.5. Run with: python3 doc/egf.py
#
# When all m singletons have the same inner counts c(e), the subset DP collapses:
#   .  :  m! [t^m] prod_e ( u + 2^v (e^{c(e) t} - 1) )      u = 2^v - 1
#   \. :  m! [t^m] prod_e ( v + c(e) t )
import random
from fractions import Fraction
from math import factorial
from nested import options

def subset_dp(op, cvals, m, v):
    full = (1 << m) - 1
    D = [0] * (full + 1); D[full] = 1
    for c in reversed(cvals):
        D = [sum(w * D[U | B] for B, w in options(op, m, v, [c] * m) if not U & B)
             for U in range(full + 1)]
    return D[0]

def egf(op, cvals, m, v):
    poly = [Fraction(1)] + [Fraction(0)] * m
    for c in cvals:
        if op == '.':
            f = [Fraction(2**v - 1)] + [Fraction(2**v * c**s, factorial(s)) for s in range(1, m + 1)]
        else:
            f = [Fraction(v), Fraction(c)] + [Fraction(0)] * (m - 1)
        poly = [sum(poly[a] * f[d - a] for a in range(d + 1)) for d in range(m + 1)]
    return poly[m] * factorial(m)

rng = random.Random(1)
for _ in range(500):
    op = rng.choice(['.', '\\.']); m = rng.randrange(0, 4); v = rng.randrange(0, 3)
    cvals = [rng.randrange(0, 4) for _ in range(rng.randrange(0, 6))]
    assert subset_dp(op, cvals, m, v) == egf(op, cvals, m, v), (op, cvals, m, v)
print("generating-function shortcut agrees with the subset DP")
print("{?x ?y} . ?r on 4 elements:", egf('.', [1, 1, 1, 1], 2, 1))
