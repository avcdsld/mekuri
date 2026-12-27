"""Re-read a scanned book more accurately. The original files are not modified.
Usage: ./reocr.sh <book folder>   (results go to <book folder>/再OCR/)"""
import json, os, subprocess, sys, time
from pathlib import Path
import numpy as np
from fusion import fuse_page, paragraphs
from spread import C, apply, maps

HERE = Path(__file__).resolve().parent
VISION, NDL = HERE / "vision", HERE / ".venv/bin/ndlocr-lite"


def run(*a, **k): return subprocess.run([str(x) for x in a], check=True, **k)


def ndl_lines(f, scale):
    out = []
    for l in (x for c in json.loads(f.read_text())["contents"] for x in c):
        xs, ys = [p[0] / scale for p in l["boundingBox"]], [p[1] / scale for p in l["boundingBox"]]
        out.append(([min(xs), min(ys), max(xs), max(ys)], l["text"]))
    return out


def main():
    book = Path(sys.argv[1]).resolve()
    out = Path(os.environ.get("REOCR_OUT") or book / "再OCR")
    work = Path(os.environ.get("REOCR_WORK") or HERE / "work" / book.name)
    work.mkdir(parents=True, exist_ok=True)
    pdfs = list(book.glob("*.pdf"))
    title = pdfs[0].stem if len(pdfs) == 1 else book.name
    t0 = time.time()
    say = lambda s: print(f"[{time.time() - t0:6.0f}s] {s}", flush=True)

    if not (work / "geo.json").exists(): say("Preparing page images"); run(VISION, "prep", book, work)
    geo = json.loads((work / "geo.json").read_text()); keys = sorted(geo)
    jobs = []
    for n in (1, 2):      # run 1x and 2x at the same time
        d = work / f"ndl{n}"
        if any(not (d / f"{k}.json").exists() for k in keys):
            say(f"NDLOCR-Lite ({n}x)"); d.mkdir(exist_ok=True)
            jobs.append(subprocess.Popen([str(NDL), "--sourcedir", str(work / f"x{n}"), "--output", str(d), "--json-only"], stdout=subprocess.DEVNULL))
    if any([j.wait() for j in jobs]): sys.exit("NDLOCR-Lite failed")
    lost = [k for k in keys if not all((work / f"ndl{n}/{k}.json").exists() for n in (1, 2))]
    if lost: sys.exit(f"Pages without an NDL result: {lost}")

    (work / "boxes").mkdir(exist_ok=True)
    N = {k: (ndl_lines(work / f"ndl1/{k}.json", 1), ndl_lines(work / f"ndl2/{k}.json", 2)) for k in keys}
    for k in keys: (work / f"boxes/{k}.json").write_text(json.dumps([dict(box=b, text=t) for b, t in N[k][1]], ensure_ascii=False))
    failures = 0
    while True:
        todo = [k for k in keys if not (work / f"v/{k}.json").exists()]
        if not todo: break
        say(f"Reading line by line with Vision: {len(todo)} pages left")
        try: run(VISION, "read", work, *todo[:20], timeout=300)
        except (subprocess.TimeoutExpired, subprocess.CalledProcessError) as e:   # Vision occasionally hangs, so retry
            failures += 1; say(f"Retry {failures}: {type(e).__name__}")
            if failures > 5: raise

    say("Merging")
    old = json.loads((book / "book.json").read_text())
    before = {"%04d-%d" % (p["shot"], p["side"] + 1): p for p in old["pages"]}
    fused, kept = {}, []
    for k in keys:
        W, H = geo[k]["w"], geo[k]["h"]
        rect = lambda l: [min(l[c][0] for c in C) * W, min(l[c][1] for c in C) * H, max(l[c][0] for c in C) * W, max(l[c][1] for c in C) * H]
        ls = fuse_page(N[k][0], N[k][1], json.loads((work / f"v/{k}.json").read_text()), [(rect(l), l["text"]) for l in before[k]["lines"]])
        if ls is None:
            if before[k]["text"].strip(): kept.append(k)
            fused[k] = {"text": before[k]["text"], "lines": before[k]["lines"]}
            continue
        c = lambda x, y: [min(1, max(0, x / W)), min(1, max(0, y / H))]
        fused[k] = {"text": paragraphs(ls), "lines": [dict(text=t, tl=c(b[0], b[1]), tr=c(b[2], b[1]), br=c(b[2], b[3]), bl=c(b[0], b[3])) for b, t, _ in ls]}
    say(f"Pages that keep the original reading (mostly pictures, or body text was lost) {len(kept)}: {kept}")
    fixes = HERE / "corrections" / f"{book.name}.json"
    if fixes.exists():      # manual fixes. pages replaces whole pages, edits is [old, new, box (optional)] per line
        F = json.loads(fixes.read_text()); stale = []
        for k, p in F["pages"].items(): fused[k] = {"text": p["text"], "lines": p["lines"]}
        for k, es in F["edits"].items():
            f = fused[k] = {"text": fused[k]["text"], "lines": [dict(l) for l in fused[k]["lines"]]}
            for a, b, *box in es:
                i = max((i for i, l in enumerate(f["lines"]) if l["text"] == a), default=None)
                if i is None: stale.append((k, a)); continue
                T = f["text"].split("\n")
                if a in T:
                    j = len(T) - 1 - T[::-1].index(a)
                    T[j:j + 1] = [] if b is None else [b]
                    f["text"] = "\n".join(T)
                else: f["text"] = f["text"].replace(a, b or "", 1)
                if b is None: del f["lines"][i]; continue
                f["lines"][i]["text"] = b
                if box: x0, y0, x1, y1 = box[0]; f["lines"][i].update(tl=[x0, y0], tr=[x1, y0], br=[x1, y1], bl=[x0, y1])
        say(f"Applied corrections: {len(F['pages'])} pages and {sum(map(len, F['edits'].values()))} lines, not matched {len(stale)}: {stale}")
    spreads, shots, rough, worst = {s["shot"]: s for s in old.get("spreads") or []}, {}, [], 0
    for p in old["pages"]: shots.setdefault(p["shot"], []).append(p)
    for shot, ps in shots.items():
        ps.sort(key=lambda p: p["side"])
        for p, (M, err) in zip(ps, maps(ps, spreads.get(shot), old.get("mode") == "rightBound")):
            f = fused["%04d-%d" % (shot, p["side"] + 1)]
            f["spread"] = [dict(text=l["text"], **{c: apply(M, np.array([l[c]], float))[0].tolist() for c in C}) for l in f["lines"]]
            if err is None: rough.append("%04d-%d" % (shot, p["side"] + 1))
            else: worst = max(worst, err)
    say(f"Positions on spreads: max error {worst:.5f} (relative to image size), placed approximately {len(rough)}: {rough}")
    (work / "fused.json").write_text(json.dumps(fused, ensure_ascii=False))
    run(VISION, "finish", book, work, out, title)
    say(f"Done: {out}")


main()
