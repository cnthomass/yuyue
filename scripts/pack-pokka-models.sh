#!/usr/bin/env bash
# Downloads and packs verified Pokka 1.1 Q8 bundles (`pokka-mini-q8` and `pokka-q8`)
# from `bgub/pokka` on Hugging Face into single zip archives for GitHub Releases (`models-1`)
# and ModelScope (`nowtin/yuyue-models`).
#
# Usage:
#   scripts/pack-pokka-models.sh [out-dir]
set -euo pipefail

RAW_OUT_DIR="${1:-$(cd "$(dirname "$0")/.." && pwd)/dist/pokka-models}"
mkdir -p "$RAW_OUT_DIR"
OUT_DIR="$(cd "$RAW_OUT_DIR" && pwd)"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

pack_tier() {
  local hf_dir="$1"
  local zip_name="$2"
  echo "▸ Downloading $hf_dir from bgub/pokka ..."
  python3 - "$hf_dir" "$WORK/$hf_dir" <<'PY'
import hashlib, json, os, sys, urllib.request

hf_dir, dst_root = sys.argv[1], sys.argv[2]

class _Redirect308(urllib.request.HTTPRedirectHandler):
    def http_error_308(self, req, fp, code, msg, headers):
        return self.http_error_302(req, fp, code, msg, headers)

opener = urllib.request.build_opener(_Redirect308)

def get_json(url):
    req = urllib.request.Request(url, headers={"User-Agent": "yuyue-pack-pokka/1.0"})
    with opener.open(req, timeout=60) as r:
        return json.loads(r.read().decode("utf-8"))

def walk(cur):
    out = []
    for item in get_json(f"https://huggingface.co/api/models/bgub/pokka/tree/main/{cur}"):
        if item["type"] == "directory":
            out.extend(walk(item["path"]))
        else:
            p = item["path"]
            rel = p[len(hf_dir)+1:]
            sha = item["lfs"]["oid"] if "lfs" in item else None
            out.append((p, rel, sha))
    return out

files = sorted(walk(hf_dir))
for full_path, rel, expected_sha in files:
    out_path = os.path.join(dst_root, rel)
    os.makedirs(os.path.dirname(out_path), exist_ok=True)
    url = f"https://huggingface.co/bgub/pokka/resolve/main/{full_path}"
    req = urllib.request.Request(url, headers={"User-Agent": "yuyue-pack-pokka/1.0"})
    h = hashlib.sha256()
    with opener.open(req, timeout=300) as r, open(out_path, "wb") as f:
        while True:
            chunk = r.read(1 << 20)
            if not chunk:
                break
            f.write(chunk)
            h.update(chunk)
    if expected_sha and h.hexdigest() != expected_sha:
        raise SystemExit(f"SHA-256 mismatch for {rel}: got {h.hexdigest()}, want {expected_sha}")
print(f"Downloaded {len(files)} verified files for {hf_dir}")
PY
  rm -f "$OUT_DIR/$zip_name"
  (cd "$WORK/$hf_dir" && zip -qry "$OUT_DIR/$zip_name" .)
}

pack_tier "pokka-mini-q8" "pokka-mini-1_1.zip"
pack_tier "pokka-q8" "pokka-standard-1_1.zip"

echo "=== Packed Pokka 1.1 bundles ($OUT_DIR) ==="
for f in "$OUT_DIR"/*.zip; do
  [ -f "$f" ] || continue
  bytes=$(stat -f%z "$f" 2>/dev/null || stat -c%s "$f")
  sha=$(shasum -a 256 "$f" | awk '{print $1}')
  printf "%-28s %12s bytes  sha256:%s\n" "$(basename "$f")" "$bytes" "$sha"
done
