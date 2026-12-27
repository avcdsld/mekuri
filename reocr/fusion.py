"""Merge the NDLOCR-Lite and Vision readings line by line and character by character."""
import re
import unicodedata

HAN = "々〇㐀-䶿一-鿿豈-﫿"
KANA = "ぁ-ゖァ-ヶ"
_ja = re.compile("[" + HAN + KANA + "]")
_han = re.compile("[" + HAN + "]")
_ld = re.compile(r"[A-Za-z0-9.,:;&'\"\-×()%À-ɏ ]+")
_br = re.compile(r"[『』〈〉《》〔〕\[\]<>]")
_latin = re.compile(r"[A-Za-z]")


def canon(s):
    s = unicodedata.normalize("NFKC", s or "")
    s = re.sub("[“”″〝〟]", '"', s)
    s = re.sub("[―—–─]", "―", s)
    s = re.sub(r"\s+", " ", s)
    return re.sub(r"([^\x00-\x7f]) (?=[^\x00-\x7f])", r"\1", s).strip()


def dist(a, b):
    p = list(range(len(b) + 1))
    for i, x in enumerate(a, 1):
        q = [i]
        for j, y in enumerate(b, 1):
            q.append(min(p[j] + 1, q[-1] + 1, p[j - 1] + (x != y)))
        p = q
    return p[-1]


def align(P, R):
    n, m = len(P), len(R)
    D = [list(range(m + 1))]
    for i in range(1, n + 1):
        row, up = [i], D[-1]
        for j in range(1, m + 1):
            row.append(min(up[j] + 1, row[-1] + 1, up[j - 1] + (P[i - 1] != R[j - 1])))
        D.append(row)
    i, j, ops = n, m, []
    while i or j:
        if i and j and D[i][j] == D[i - 1][j - 1] + (P[i - 1] != R[j - 1]):
            ops.append((i - 1, j - 1, P[i - 1] == R[j - 1])); i -= 1; j -= 1
        elif i and D[i][j] == D[i - 1][j] + 1:
            ops.append((i - 1, -1, False)); i -= 1
        else:
            ops.append((-1, j - 1, False)); j -= 1
    return ops[::-1]


def segments(P, R):
    out, cur, pi, ri = [], None, 0, 0
    for p, r, eq in align(P, R):
        if eq:
            if cur: out.append(cur); cur = None
            pi += 1; ri += 1
        else:
            cur = cur or [pi, pi, ri, ri]
            pi += p >= 0; ri += r >= 0
            cur[1], cur[3] = pi, ri
    if cur: out.append(cur)
    return out


class Aligned:
    """Looks up the part of R that corresponds to a range of P"""
    def __init__(self, P, R):
        self.R, self.n = R, len(P)
        lo, hi, pi, ri = [0] * (self.n + 1), [0] * (self.n + 1), 0, 0
        for p, r, _ in align(P, R):
            if p >= 0:
                hi[pi] = ri; pi += 1; ri += r >= 0; lo[pi] = ri
            else:
                ri += 1
        hi[self.n] = len(R)
        self.lo, self.hi = lo, hi

    def at(self, a, b):
        if a == b: return self.R[self.lo[a]:self.hi[a]]
        return self.R[0 if a == 0 else self.lo[a]:len(self.R) if b == self.n else self.hi[b]]


def medoid(xs):
    xs = [x for x in xs if x]
    return min(xs, key=lambda x: sum(dist(x, y) for y in xs)) if xs else ""


def fuse_line(n1, n2, vision):
    """n1/n2: NDL at 1x/2x, vision: the Vision readings"""
    q = canon(n1); p = canon(n2) or q
    vs = [x for x in map(canon, vision) if x]
    v = medoid(vs)
    if not v: return p if len(_ja.findall(p)) >= 2 else ""   # Vision reads nothing and it is not Japanese: treat as a pattern
    if not p: return v
    lat = len(_latin.findall(v)) / len(v)
    enough = len(v) >= len(p) * 0.6
    if lat > 0.5: return v                                                      # Vision is better at English
    if lat > 0.12 and enough and dist(p, v) / max(len(p), len(v)) > 0.2: return v    # mixed line that NDL garbled
    if not enough: return p
    others = [Aligned(p, r) for r in [q] + vs]
    out, at, nv = "", 0, len(vs)
    for p0, p1, r0, r1 in segments(p, v):
        out += p[at:p0]; at = p1
        a, b = p[p0:p1], v[r0:r1]
        sup = [o.at(p0, p1) for o in others]
        ndl, vb = sup[0] == a, sum(x == b for x in sup[1:])
        A, B = a.strip(), b.strip()
        if A == B: pick = a if A else ""
        elif not A:
            if _ld.fullmatch(B) or re.fullmatch("[・ー、。…]+", B): ok = vb >= nv / 2
            else: ok = (vb == nv and len(B) <= 2) or (sup[0] == b and vb >= nv / 2)
            pick = b if ok else a
        elif not B: pick = a if _han.search(A) or _br.search(A) or re.search(r"[、。―\-「」]", A) else (b if vb >= nv * .75 else a)
        elif all(_br.match(c) or c in "()。" for c in A): pick = a
        elif re.fullmatch("[-―]+", A) and not re.search("[0-9A-Za-z]", p[max(0, p0 - 1):p0] + p[p1:p1 + 1]): pick = a
        elif _ld.fullmatch(A) and _ld.fullmatch(B): pick = b if (not ndl and vb >= nv / 2) or len(p) >= 95 else a
        elif _ld.fullmatch(B): pick = a
        elif _han.search(a) or _han.search(b): pick = b if sup[0] == b else a
        elif re.fullmatch("[よょつっやゃゆゅ]", A): pick = a if ndl else b
        else: pick = b if vb >= nv * .75 or (not ndl and vb >= nv / 2) else a
        out += pick
    return out + p[at:]


def pretty(s):
    if not _ja.search(s): return s
    s = re.sub("<(?=[^<>]*[>〉])", "〈", s).replace(">", "〉").replace("(", "（").replace(")", "）")
    s = re.sub(r"(?<=[^\x00-\x7f])-(?=[^\x00-\x7f])", "―", s)
    s = re.sub("―+", "―", s)
    s = re.sub('"([^"]*[' + HAN + KANA + '][^"]*)"', r"“\1”", s)
    s = re.sub("([一二三四五六七八九〇十])[ー|](?=[一二三四五六七八九〇十])", r"\1―", s)
    s = re.sub(" (?=[）」』、。])", "", s)
    s = re.sub("(?<=[（「『、。]) ", "", s)
    return s.replace("!", "！").replace("?", "？")


def overlap(a, b):
    """Share of b that lies inside a"""
    w, h = min(a[2], b[2]) - max(a[0], b[0]), min(a[3], b[3]) - max(a[1], b[1])
    return w * h / max(1e-9, (b[2] - b[0]) * (b[3] - b[1])) if w > 0 and h > 0 else 0


def similar(a, b):
    a, b = re.sub(r"\s", "", canon(a)), re.sub(r"\s", "", canon(b))
    return 1 - dist(a, b) / max(len(a), len(b)) if a and b else 0


def fuse_page(n1, n2, vis, old):
    """n1, n2: NDL [(box, text)], vis: Vision per line, old: original reading [(box, text)]
    Returns [(box, text, is_extra)], or None to keep the original reading (pages that are mostly pictures)"""
    lines, good, bad, body = [], 0, 0, []
    for i, (box, text) in enumerate(n2):
        reads = [vis[v][i] for v in ("raw2", "clean2", "wide2") if vis[v][i] is not None]      # only raw2 when the first reading agreed with NDL
        v = medoid([canon(x) for x in reads])
        k = 0 if box[3] - box[1] > box[2] - box[0] else 1
        inside = [(b, t) for b, t in old if overlap(box, b) > 0.6]
        strips = [1 for b, _ in inside if b[k + 2] - b[k] < (box[k + 2] - box[k]) * .45]
        ja = len(_ja.findall(canon(text))) >= 2
        # When the two engines disagree, the text may have been made up from a picture, so drop the line
        trust = len(strips) < 3 and (similar(text, v) >= .5 if ja else max(similar(v, "".join(t for _, t in inside)), similar(v, text)) >= .5)
        if re.search(r"(\b\w+\b)(\W+\1\b){7,}", canon(text)) and not re.search(r"(\b\w+\b)(\W+\1\b){3,}", v): trust = False   # NDL got stuck repeating a word
        size = max(len(canon(text)), len(v))
        if not trust: bad += size; continue
        good += size
        m = max(n1, key=lambda x: overlap(box, x[0]), default=None)
        t = pretty(fuse_line(m[1] if m and overlap(box, m[0]) > .6 else "", text, reads))
        if t: lines.append((box, t, False))
        if t and ja: body.append((box, t, False))
    others = lambda ls: [(b, canon(t), True) for b, t in old if canon(t) and not any(overlap(b, x) > .5 or overlap(x, b) > .2 for x, _, _ in ls)
                         and (sum(overlap(x, b) for x, _, _ in ls) < .3 or re.fullmatch(r"[0-9\s]+", t))]      # drop lines read across the vertical columns
    extra = others(lines)
    if good < max(bad, sum(len(t) for _, t, _ in extra)):      # mostly pictures: replace only the Japanese body text
        if sum(len(_ja.findall(t)) for _, t, _ in body) < 40: return None
        lines, extra = body, others(body)
    count = lambda ls: sum(len(_ja.findall(t)) for t in ls)
    if count(t for _, t, _ in lines + extra) < count(canon(t) for _, t in old) * .9: return None      # body text was lost, e.g. on a tilted page
    top = min(b[1] for b, _, _ in lines) if lines else 0
    head = [e for e in extra if (e[0][1] + e[0][3]) / 2 < top]
    return head + lines + [e for e in extra if e not in head]


def paragraphs(lines):
    """Join a line to the next when it runs to the end of the column and the next one is not indented"""
    out = ""
    for i, (b, t, x) in enumerate(lines):
        out += t
        if i + 1 == len(lines): break
        c, u, y = lines[i + 1]
        vert, nv = b[3] - b[1] > b[2] - b[0], c[3] - c[1] > c[2] - c[0]
        join = False
        if not x and not y and vert == nv:
            s, e = (1, 3) if vert else (0, 2)            # start and end of the line
            w = min(b[2] - b[0], c[2] - c[0]) if vert else min(b[3] - b[1], c[3] - c[1])
            gap = (b[0] - c[2]) if vert else (c[1] - b[3])
            near = [lines[k][0][e] for k in range(i - 3, i + 4) if 0 <= k < len(lines) and not lines[k][2]]
            full = b[e] >= max(near) - w * .9 and b[e] - b[s] > w * 12
            full = full and sum(.5 if ord(ch) < 128 else 1 for ch in t) * w > (b[e] - b[s]) * .72     # not for lines with gaps, such as a table of contents
            join = -w * .5 < gap < w * 1.6 and full and c[s] - b[s] < w * .6 and b[s] - c[s] < w * 2.6 and not re.match(r"[（(][0-9]+[)）]", u)
        if join:
            if re.search("[A-Za-z0-9.,;:)]$", t) and re.match("[A-Za-z0-9(\"'&]", u): out += " "
        else: out += "\n"
    return out
