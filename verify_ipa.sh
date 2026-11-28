#!/bin/bash
# Report the encryption state of every Mach-O in an IPA. Exit 1 if any 64-bit slice is still encrypted.
set -euo pipefail
IPA="${1:?usage: verify_ipa.sh app.ipa}"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

if command -v python3 >/dev/null 2>&1; then
  # Extract only Mach-O binaries > 4KB to avoid decompressing hundreds of MB of assets.
  python3 - "$IPA" "$TMP" <<'PY'
import os, sys, zipfile

ipa, tmp = sys.argv[1], sys.argv[2]
MAGICS = {
    b"\xcf\xfa\xed\xfe", b"\xce\xfa\xed\xfe",
    b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca",
    b"\xca\xfe\xba\xbf", b"\xbf\xba\xfe\xca",
}
with zipfile.ZipFile(ipa, "r") as zf:
    for info in zf.infolist():
        if info.is_dir() or not info.filename.startswith("Payload/") or info.file_size <= 4096:
            continue
        if ((info.external_attr >> 16) & 0o170000) == 0o120000:
            continue
        with zf.open(info, "r") as f:
            hdr = f.read(4)
            if hdr not in MAGICS:
                continue
            data = hdr + f.read()
        out_path = os.path.join(tmp, info.filename)
        os.makedirs(os.path.dirname(out_path), exist_ok=True)
        with open(out_path, "wb") as out:
            out.write(data)
PY
else
  unzip -q "$IPA" -d "$TMP"
fi

enc=0; dec=0; plain=0
if [ -d "$TMP/Payload" ]; then
  while IFS= read -r -d '' f; do
    file -b "$f" | grep -q 'Mach-O' || continue
    rel="${f#$TMP/Payload/}"
    ids="$(otool -arch arm64 -l "$f" 2>/dev/null | grep -A4 LC_ENCRYPTION_INFO_64 | awk '/cryptid/{print $2}' | tr '\n' ' ' || true)"
    case "$ids" in
      *1*) enc=$((enc + 1)); echo "ENCRYPTED  $rel" ;;
      *0*) dec=$((dec + 1)); echo "cryptid=0  $rel" ;;
      *)   plain=$((plain + 1)) ;;
    esac
  done < <(find "$TMP/Payload" -type f -size +4k -print0)
fi
echo "summary: $dec with cryptid 0, $enc still encrypted, $plain without LC_ENCRYPTION_INFO_64"
[ "$enc" -eq 0 ]
