"""Map positions on a page image to positions on the spread image.
book.json holds the same lines in both page and spread coordinates, so the projective transform is fitted to those pairs."""
import numpy as np

C = ("tl", "tr", "br", "bl")


def fit(src, dst):
    """Normalized DLT. Returns the 3x3 matrix for src -> dst"""
    def norm(p):
        m, s = p.mean(0), max(p.std(), 1e-9)
        return np.array([[1 / s, 0, -m[0] / s], [0, 1 / s, -m[1] / s], [0, 0, 1]])
    A, B = norm(src), norm(dst)
    p, q = apply(A, src), apply(B, dst)
    M = []
    for (x, y), (u, v) in zip(p, q):
        M += [[x, y, 1, 0, 0, 0, -u * x, -u * y, -u], [0, 0, 0, x, y, 1, -v * x, -v * y, -v]]
    H = np.linalg.svd(np.array(M))[2][-1].reshape(3, 3)
    return np.linalg.inv(B) @ H @ A


def apply(H, p):
    q = np.c_[p, np.ones(len(p))] @ H.T
    return q[:, :2] / q[:, 2:]


def maps(pages, spread, right_bound):
    """For one capture. Returns [(3x3 matrix, error or None)] in page order"""
    if len(pages) == 1: return [(np.eye(3), 0.0)]
    counts, out, at = [len(p["lines"]) for p in pages], [], 0
    same = spread and sum(counts) == len(spread["lines"])
    for i, p in enumerate(pages):
        old = spread["lines"][at:at + counts[i]] if same else []
        at += counts[i]
        ok = len(old) >= 2 and all(a["text"] == b["text"] for a, b in zip(p["lines"], old))
        if ok:
            s = np.array([l[c] for l in p["lines"] for c in C], float); d = np.array([l[c] for l in old for c in C], float)
            if min(np.ptp(s, axis=0)) > .05:
                H = fit(s, d); e = float(np.abs(apply(H, s) - d).max())
                if e < .01: out.append((H, e)); continue
        left = (i == 1) if right_bound else (i == 0)      # nothing to go by: place the page on its half (approximate)
        out.append((np.array([[.5, 0, 0 if left else .5], [0, 1, 0], [0, 0, 1]], float), None))
    return out
