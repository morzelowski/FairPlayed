#!/bin/bash
# Stage one or more (encrypted, App Store) IPAs into FairPlayed/payload/ so the next FairPlayed build embeds them.
# fairplayd only reads SINFs/binaries from installed bundles, so the targets must ship inside FairPlayed.app.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: embed_ipa.sh [--slim] [--append] [--reset] <app.ipa> [app2.ipa ...]

Options:
  --slim     Extract only Info.plist, localized InfoPlist.strings, SC_Info/, and encrypted Mach-Os.
             Dramatically shrinks FairPlayed.app size when Mach-Os will be merged back into the IPA on Mac.
  --append   Keep existing apps in FairPlayed/payload/ instead of clearing it first.
  --reset    Clear FairPlayed/payload/ before staging (default when --append is not passed).
EOF
}

SLIM=0
APPEND=0
IPAS=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --slim) SLIM=1; shift ;;
    --append) APPEND=1; shift ;;
    --reset) APPEND=0; shift ;;
    -h|--help) usage; exit 0 ;;
    --) shift; while [ "$#" -gt 0 ]; do IPAS+=("$1"); shift; done ;;
    -*) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
    *) IPAS+=("$1"); shift ;;
  esac
done

[ "${#IPAS[@]}" -gt 0 ] || { usage >&2; exit 2; }

HERE="$(cd "$(dirname "$0")" && pwd)"
PAYLOAD="$HERE/FairPlayed/payload"

if [ "$APPEND" = "0" ]; then
  rm -rf "$PAYLOAD"
fi
mkdir -p "$PAYLOAD"

embed_slim_python_batch() {
  python3 - "$PAYLOAD" "$@" <<'PY'
import concurrent.futures, os, plistlib, shutil, struct, sys, threading, zipfile

payload_root = sys.argv[1]
ipa_paths = sys.argv[2:]
print_lock = threading.Lock()

MACHO_MAGICS = {
    b"\xcf\xfa\xed\xfe",  # MH_MAGIC_64 (little-endian)
    b"\xce\xfa\xed\xfe",  # MH_MAGIC (little-endian)
    b"\xca\xfe\xba\xbe",  # FAT_MAGIC (big-endian)
    b"\xbe\xba\xfe\xca",  # FAT_CIGAM
    b"\xca\xfe\xba\xbf",  # FAT_MAGIC_64
    b"\xbf\xba\xfe\xca",  # FAT_CIGAM_64
}
LC_ENCRYPTION_INFO = 0x21
LC_ENCRYPTION_INFO_64 = 0x2C
CPU_ARCH_ABI64 = 0x01000000
DISPLAY_STRINGS = {
    "zh-Hans.lproj/InfoPlist.strings",
    "zh_CN.lproj/InfoPlist.strings",
    "en.lproj/InfoPlist.strings",
    "Base.lproj/InfoPlist.strings",
}

def inspect_thin_64(data, offset):
    if offset + 32 > len(data):
        return (False, False)
    magic, cputype, _, _, ncmds, sizeofcmds, _, _ = struct.unpack_from("<IIIIIIII", data, offset)
    if magic != 0xFEEDFACF:
        return (False, False)
    pos = offset + 32
    end = min(len(data), pos + sizeofcmds)
    for _ in range(ncmds):
        if pos + 8 > end:
            break
        cmd, cmdsize = struct.unpack_from("<II", data, pos)
        if cmdsize < 8 or pos + cmdsize > end:
            break
        if cmd in (LC_ENCRYPTION_INFO, LC_ENCRYPTION_INFO_64) and pos + 20 <= end:
            _, _, cryptid = struct.unpack_from("<III", data, pos + 8)
            return (True, cryptid != 0)
        pos += cmdsize
    return (True, False)

def analyze_macho(data):
    """Returns (is_macho, is_encrypted_64)."""
    if len(data) < 32:
        return (False, False)
    hdr4 = data[:4]
    if hdr4 == b"\xcf\xfa\xed\xfe":
        return inspect_thin_64(data, 0)
    if hdr4 == b"\xce\xfa\xed\xfe":
        return (True, False)
    if hdr4 in (b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca", b"\xca\xfe\xba\xbf", b"\xbf\xba\xfe\xca"):
        magic_be, nfat = struct.unpack_from(">II", data, 0)
        is64 = magic_be in (0xCAFEBABF, 0xBFBAFECA)
        entry_sz = 32 if is64 else 20
        if nfat == 0 or nfat > 32 or 8 + nfat * entry_sz > len(data):
            return (False, False)
        any_macho = False
        any_enc = False
        pos = 8
        for _ in range(nfat):
            if is64:
                ct, _, off, _ = struct.unpack_from(">IIQQ", data, pos)
            else:
                ct, _, off, _, _ = struct.unpack_from(">IIIII", data, pos)
            pos += entry_sz
            if not (ct & CPU_ARCH_ABI64):
                continue
            m, enc = inspect_thin_64(data, off)
            if m:
                any_macho = True
            if enc:
                any_enc = True
        return (any_macho, any_enc)
    return (False, False)

def dir_size_str(path):
    total = 0
    for root, _, files in os.walk(path):
        for fn in files:
            try:
                total += os.path.getsize(os.path.join(root, fn))
            except OSError:
                pass
    for unit in ("B", "K", "M", "G"):
        if total < 1024.0 or unit == "G":
            return f"{total:.0f}{unit}" if unit == "B" else f"{total:.1f}{unit}"
        total /= 1024.0
    return f"{total:.1f}G"

def process_one(ipa_path):
    lines = []
    with zipfile.ZipFile(ipa_path, "r") as zf:
        app_prefix = None
        for name in zf.namelist():
            if name.startswith("Payload/"):
                parts = name.split("/", 2)
                if len(parts) >= 2 and parts[1].endswith(".app") and parts[1] != ".app":
                    app_prefix = f"Payload/{parts[1]}/"
                    app_name = parts[1][:-4]
                    break
        if not app_prefix:
            raise RuntimeError(f"no Payload/*.app in {ipa_path}")

        dst_root = os.path.join(payload_root, app_name)
        if os.path.exists(dst_root):
            shutil.rmtree(dst_root)
        os.makedirs(dst_root, exist_ok=True)

        total_macho = 0
        enc_macho = 0

        for info in zf.infolist():
            if info.is_dir() or not info.filename.startswith(app_prefix):
                continue
            rel = info.filename[len(app_prefix):]
            if not rel or rel.startswith("Watch/"):
                continue
            # Skip symlinks (S_IFLNK = 0o120000)
            if ((info.external_attr >> 16) & 0o170000) == 0o120000:
                continue

            is_sc = rel.startswith("SC_Info/") or "/SC_Info/" in rel
            keep_meta = (rel == "Info.plist") or is_sc or (rel in DISPLAY_STRINGS)

            if keep_meta:
                out_path = os.path.join(dst_root, rel)
                os.makedirs(os.path.dirname(out_path), exist_ok=True)
                with zf.open(info, "r") as src_f, open(out_path, "wb") as dst_f:
                    shutil.copyfileobj(src_f, dst_f)
                continue

            if info.file_size <= 4096:
                continue

            with zf.open(info, "r") as f:
                hdr4 = f.read(4)
                if hdr4 not in MACHO_MAGICS:
                    continue
                data = hdr4 + f.read()

            is_macho, is_enc = analyze_macho(data)
            if not is_macho:
                continue
            total_macho += 1
            if is_enc:
                enc_macho += 1
                out_path = os.path.join(dst_root, rel)
                os.makedirs(os.path.dirname(out_path), exist_ok=True)
                with open(out_path, "wb") as dst_f:
                    dst_f.write(data)
                os.chmod(out_path, 0o755)

    man_path = os.path.join(dst_root, "SC_Info", "Manifest.plist")
    rep = 0
    main_sinf_rel = None
    if os.path.isfile(man_path):
        try:
            with open(man_path, "rb") as f:
                man = plistlib.load(f)
            sinf_paths = man.get("SinfPaths") or []
            if sinf_paths:
                main_sinf_rel = sinf_paths[0]
                main_sinf_abs = os.path.join(dst_root, main_sinf_rel)
                if os.path.isfile(main_sinf_abs):
                    for p in man.get("SinfReplicationPaths") or []:
                        if not isinstance(p, str) or p.startswith("Watch/") or ".." in p:
                            continue
                        target = os.path.join(dst_root, p)
                        if not os.path.exists(target):
                            os.makedirs(os.path.dirname(target), exist_ok=True)
                            shutil.copyfile(main_sinf_abs, target)
                            rep += 1
        except Exception:
            pass

    if main_sinf_rel:
        lines.append(f"replicated {main_sinf_rel} to {rep} nested SC_Info location(s)")
    lines.append(f"embedded {app_name} (slim, {dir_size_str(dst_root)}): {total_macho} Mach-O files, {enc_macho} encrypted")
    with print_lock:
        for ln in lines:
            print(ln, flush=True)

if len(ipa_paths) == 1:
    process_one(ipa_paths[0])
else:
    with concurrent.futures.ThreadPoolExecutor(max_workers=min(4, len(ipa_paths))) as ex:
        futs = [ex.submit(process_one, p) for p in ipa_paths]
        for fut in futs:
            fut.result()
PY
}

embed_full() {
  local ipa="$1"
  local tmp
  tmp="$(mktemp -d)"
  unzip -q "$ipa" -d "$tmp"
  local app
  app="$(find "$tmp/Payload" -maxdepth 1 -name '*.app' -type d | head -1)"
  if [ -z "$app" ]; then
    rm -rf "$tmp"
    echo "no Payload/*.app in $ipa" >&2
    exit 1
  fi
  local name
  name="$(basename "$app" .app)"

  rm -rf "$PAYLOAD/$name"
  ditto "$app" "$PAYLOAD/$name"       # stored without the .app suffix so codesign treats it as plain resources
  rm -rf "$PAYLOAD/$name/Watch"       # watchOS binaries are not decryptable on the iPhone
  rm -rf "$tmp"

  # Nested SC_Info dirs ship without a .sinf; installd copies the main SINF to every SinfReplicationPaths
  # entry at install time. FairPlayed's install will not do that for embedded payload, so replicate here.
  local man="$PAYLOAD/$name/SC_Info/Manifest.plist"
  if [ -f "$man" ]; then
    local main_sinf i=0 rep=0 p
    main_sinf="$(/usr/libexec/PlistBuddy -c 'Print :SinfPaths:0' "$man")"
    while p="$(/usr/libexec/PlistBuddy -c "Print :SinfReplicationPaths:$i" "$man" 2>/dev/null)"; do
      i=$((i + 1))
      case "$p" in Watch/*|*..*) continue ;; esac
      if [ ! -f "$PAYLOAD/$name/$p" ]; then
        mkdir -p "$(dirname "$PAYLOAD/$name/$p")"
        cp "$PAYLOAD/$name/$main_sinf" "$PAYLOAD/$name/$p"
        rep=$((rep + 1))
      fi
    done
    echo "replicated $main_sinf to $rep nested SC_Info location(s)"
  fi

  local enc=0 total=0 f
  while IFS= read -r -d '' f; do
    file -b "$f" | grep -q 'Mach-O' || continue
    total=$((total + 1))
    otool -l "$f" 2>/dev/null | grep -A4 LC_ENCRYPTION_INFO | grep -q 'cryptid 1' && enc=$((enc + 1))
  done < <(find "$PAYLOAD/$name" -type f -size +4k -print0)
  echo "embedded $name ($(du -sh "$PAYLOAD/$name" | cut -f1)): $total Mach-O files, $enc encrypted"
}

if [ "$SLIM" = "1" ] && command -v python3 >/dev/null 2>&1; then
  embed_slim_python_batch "${IPAS[@]}"
else
  for ipa in "${IPAS[@]}"; do
    embed_full "$ipa"
  done
fi
