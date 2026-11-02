# Checks the exact plans in doc/two.md §4.5 against brute-force enumeration.
#
#   set {?x1} . ... . {?xm} . ?r1 . ... . ?rv     (union)
#   set {?x1} \\. ... \\. {?xm} \\. ?r1 \\. ... \\. ?rv   (disjoint union)
#
# against an n-element set. Run with: python3 doc/count.py
from itertools import product
from math import comb, perm as falling

def stirling2(m, k):
    if m == k == 0: return 1
    if m == 0 or k == 0: return 0
    return k * stirling2(m-1, k) + stirling2(m-1, k-1)

def brute(n, m, v, disjoint):
    S = range(n); out = set()
    # each element gets a subset of the m+v operands (as a bitmask)
    for lab in product(range(1, 2**(m+v)), repeat=n):
        parts = [frozenset(e for e in S if lab[e] >> j & 1) for j in range(m+v)]
        if any(len(parts[j]) != 1 for j in range(m)): continue
        if disjoint and any(bin(l).count('1') != 1 for l in lab): continue
        out.add(tuple(next(iter(parts[j])) for j in range(m)) + tuple(parts[m:]))
    return out

def count_union(n, m, v):
    return sum(stirling2(m, k) * falling(n, k) * (2**v - 1)**(n-k) * 2**(v*k)
               for k in range(0, min(m, n) + 1))

def count_disjoint(n, m, v):
    return falling(n, m) * (v ** (n - m) if n > m else 1) if m <= n else 0

# --- unranking for the union shape ---------------------------------------
def rgs_count(m, k):          # T[i][j]: ways to fill positions i..m-1 having used j blocks, ending with k
    T = [[0]*(k+2) for _ in range(m+1)]
    for j in range(k+2): T[m][j] = 1 if j == k else 0
    for i in range(m-1, -1, -1):
        for j in range(k+1):
            T[i][j] = j * T[i+1][j] + (T[i+1][j+1] if j < k else 0)
    return T

def unrank_rgs(i, m, k):      # restricted growth string = set partition of m positions into k blocks
    T = rgs_count(m, k); out = []; j = 0
    for pos in range(m):
        for b in range(j + 1):
            if b > k - 1: break
            c = T[pos+1][j+1] if b == j else T[pos+1][j]
            if i < c:
                out.append(b); j = max(j, b + 1); break
            i -= c
    return out

def unrank_kperm(i, xs, k):   # i-th injective sequence of length k from xs
    xs = list(xs); out = []
    for t in range(k):
        f = falling(len(xs) - 1, k - t - 1)
        d, i = divmod(i, f); out.append(xs.pop(d))
    return out

def unrank_union(i, n, m, v):
    S = list(range(n))
    for k in range(0, min(m, n) + 1):
        c = stirling2(m, k) * falling(n, k) * (2**v - 1)**(n-k) * 2**(v*k)
        if i < c: break
        i -= c
    nr = (2**v - 1)**(n-k) * 2**(v*k)
    i, ir = divmod(i, nr)
    ip, ib = divmod(i, falling(n, k))
    blocks = unrank_rgs(ip, m, k)
    elems = unrank_kperm(ib, S, k)
    xs = tuple(elems[b] for b in blocks)
    covered = set(elems); R = [set() for _ in range(v)]
    for e in S:                               # mixed radix over elements
        base = 2**v if e in covered else 2**v - 1
        ir, d = divmod(ir, base)
        mask = d if e in covered else d + 1
        for j in range(v):
            if mask >> j & 1: R[j].add(e)
    return xs + tuple(frozenset(r) for r in R)

for n in range(0, 5):
    for m in range(0, 4):
        for v in range(0, 3):
            if n + m + v > 7: continue
            bu, bd = brute(n, m, v, False), brute(n, m, v, True)
            assert len(bu) == count_union(n, m, v), (n, m, v, len(bu))
            assert len(bd) == count_disjoint(n, m, v), (n, m, v, 'd', len(bd))
            got = [unrank_union(i, n, m, v) for i in range(len(bu))]
            assert set(got) == bu and len(set(got)) == len(got), (n, m, v)
print("all checks pass")
print("n=4, {?x ?y} . ?r :", count_union(4, 2, 1))
print("n=4, {?x} \\. {?y} \\. ?r :", count_disjoint(4, 2, 1))
