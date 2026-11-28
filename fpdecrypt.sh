#!/bin/bash
# Download (optional), embed, build, sign, install, decrypt, pull, and verify one or more IPAs.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage:
  ./fpdecrypt.sh path/to/encrypted1.ipa [encrypted2.ipa ...] [options]
  ./fpdecrypt.sh --download <bundle-id-1> [--download <bundle-id-2> ...] [options]

Options:
  --download <id>              Download the target app with ipatool first (repeatable or comma-separated).
  --jobs <n>                   Concurrent downloads when multiple --download IDs are given (default: 4).
  --coalesce-wait <sec>        Max remaining download ETA (seconds) to wait and merge into the current batch (default: 20).
  --max-batch-wait <sec>       Max seconds ready IPAs wait before dispatching while others still download (default: 45).
  --max-batch-mb <mb>          Max staged encrypted payload size (MB) per FairPlayed batch (default: 1200).
  --device <udid>              Physical iOS/iPadOS device UDID. Auto-detected when one is available.
  --fairplayed-bundle-id <id>  Bundle ID of the FairPlayed helper app.
                               Default: com.m0u.fairplayed
  --team-id <id>               Override the Team selected in Xcode (mainly for CI).
  --platform <name>            ipatool platform (iphone, ipad, etc.) for --download.
  --skip-trust-prompt          Do not pause after installation to verify the developer certificate.
  --no-activate                Launch FairPlayed without bringing it to the foreground.
  --machos-only                Slim-embed & decrypt only encrypted Mach-Os, patching the original IPA on Mac (default).
  --no-machos-only             Embed full .app and pack the full decrypted IPA on device.
  --restore-sidecar            Restore com.apple.sidecar after launch if active on an iPad (default: auto).
  --no-restore-sidecar         Disable automatic Sidecar restoration.
  -h, --help                   Show this help.

Environment equivalents:
  DEVICE, FAIRPLAYED_BUNDLE_ID, TEAM_ID, PLATFORM, DOWNLOAD_JOBS=4,
  COALESCE_WAIT_SEC=20, MAX_BATCH_WAIT_SEC=45, MAX_BATCH_MB=1200,
  SKIP_TRUST_PROMPT=1, NO_ACTIVATE=1, MACHOS_ONLY=0|1, RESTORE_SIDECAR=auto|0|1

Important:
  The target app bundle ID is used only with --download. FairPlayed must use its
  own bundle ID; never use the target app's bundle ID as FAIRPLAYED_BUNDLE_ID.
EOF
}

fail() {
  echo "error: $*" >&2
  exit 1
}

HERE="$(cd "$(dirname "$0")" && pwd)"
LOCAL_CONFIG="$HERE/.fairplayed.env"
SAVED_TEAM_ID=""
SAVED_BUNDLE_ID=""
if [ -f "$LOCAL_CONFIG" ]; then
  SAVED_TEAM_ID="$(sed -n 's/^TEAM_ID=//p' "$LOCAL_CONFIG" | tail -1)"
  SAVED_BUNDLE_ID="$(sed -n 's/^FAIRPLAYED_BUNDLE_ID=//p' "$LOCAL_CONFIG" | tail -1)"
fi

IPAS=()
TARGET_BUNDLE_IDS=()
DEVICE="${DEVICE:-}"
FAIRPLAYED_BUNDLE_ID="${FAIRPLAYED_BUNDLE_ID:-${SAVED_BUNDLE_ID:-com.m0u.fairplayed}}"
TEAM_ID_FROM_ENV="${TEAM_ID:-}"
TEAM_ID="${TEAM_ID_FROM_ENV:-$SAVED_TEAM_ID}"
TEAM_ID_EXPLICIT=0
[ -z "$TEAM_ID_FROM_ENV" ] || TEAM_ID_EXPLICIT=1
SAVE_TEAM_ID=0
PLATFORM="${PLATFORM:-}"
DOWNLOAD_JOBS="${DOWNLOAD_JOBS:-4}"
COALESCE_WAIT_SEC="${COALESCE_WAIT_SEC:-20}"
MAX_BATCH_WAIT_SEC="${MAX_BATCH_WAIT_SEC:-45}"
MAX_BATCH_MB="${MAX_BATCH_MB:-1200}"
SKIP_TRUST_PROMPT="${SKIP_TRUST_PROMPT:-0}"
NO_ACTIVATE="${NO_ACTIVATE:-0}"
MACHOS_ONLY_FROM_ENV="${MACHOS_ONLY:-}"
MACHOS_ONLY="${MACHOS_ONLY_FROM_ENV:-1}"
MACHOS_ONLY_EXPLICIT=0
[ -z "$MACHOS_ONLY_FROM_ENV" ] || MACHOS_ONLY_EXPLICIT=1
RESTORE_SIDECAR="${RESTORE_SIDECAR:-auto}"
INTERNAL_RUN_BATCH=0
INTERNAL_BATCH_NUM=0
INTERNAL_SUMMARY_FILE=""

add_bundle_ids() {
  local raw="$1" id
  local old_ifs="$IFS"
  IFS=','
  for id in $raw; do
    [ -n "$id" ] && TARGET_BUNDLE_IDS+=("$id")
  done
  IFS="$old_ifs"
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --download)
      [ "$#" -ge 2 ] || fail "--download requires the target app bundle ID"
      add_bundle_ids "$2"; shift 2 ;;
    --jobs)
      [ "$#" -ge 2 ] || fail "--jobs requires a positive integer"
      DOWNLOAD_JOBS="$2"; shift 2 ;;
    --coalesce-wait)
      [ "$#" -ge 2 ] || fail "--coalesce-wait requires non-negative integer seconds"
      COALESCE_WAIT_SEC="$2"; shift 2 ;;
    --max-batch-wait)
      [ "$#" -ge 2 ] || fail "--max-batch-wait requires non-negative integer seconds"
      MAX_BATCH_WAIT_SEC="$2"; shift 2 ;;
    --max-batch-mb)
      [ "$#" -ge 2 ] || fail "--max-batch-mb requires a positive integer"
      MAX_BATCH_MB="$2"; shift 2 ;;
    --device)
      [ "$#" -ge 2 ] || fail "--device requires a UDID"
      DEVICE="$2"; shift 2 ;;
    --fairplayed-bundle-id)
      [ "$#" -ge 2 ] || fail "--fairplayed-bundle-id requires a value"
      FAIRPLAYED_BUNDLE_ID="$2"; shift 2 ;;
    --team-id)
      [ "$#" -ge 2 ] || fail "--team-id requires a value"
      TEAM_ID="$2"; TEAM_ID_EXPLICIT=1; SAVE_TEAM_ID=1; shift 2 ;;
    --platform)
      [ "$#" -ge 2 ] || fail "--platform requires a value"
      PLATFORM="$2"; shift 2 ;;
    --skip-trust-prompt)
      SKIP_TRUST_PROMPT=1; shift ;;
    --no-activate)
      NO_ACTIVATE=1; shift ;;
    --machos-only)
      MACHOS_ONLY=1; MACHOS_ONLY_EXPLICIT=1; shift ;;
    --no-machos-only)
      MACHOS_ONLY=0; MACHOS_ONLY_EXPLICIT=1; shift ;;
    --restore-sidecar)
      RESTORE_SIDECAR=1; shift ;;
    --no-restore-sidecar)
      RESTORE_SIDECAR=0; shift ;;
    --_run-batch)
      INTERNAL_RUN_BATCH=1; shift ;;
    --_batch-num)
      INTERNAL_BATCH_NUM="$2"; shift 2 ;;
    --_summary-file)
      INTERNAL_SUMMARY_FILE="$2"; shift 2 ;;
    -h|--help)
      usage; exit 0 ;;
    --)
      shift
      while [ "$#" -gt 0 ]; do IPAS+=("$1"); shift; done ;;
    -*)
      fail "unknown option: $1 (run ./fpdecrypt.sh --help)" ;;
    *)
      IPAS+=("$1"); shift ;;
  esac
done

[ "${#IPAS[@]}" -gt 0 ] || [ "${#TARGET_BUNDLE_IDS[@]}" -gt 0 ] || { usage >&2; exit 2; }
[[ "$DOWNLOAD_JOBS" =~ ^[1-9][0-9]*$ ]] || fail "--jobs must be a positive integer"
[[ "$COALESCE_WAIT_SEC" =~ ^[0-9]+$ ]] || fail "--coalesce-wait must be a non-negative integer"
[[ "$MAX_BATCH_WAIT_SEC" =~ ^[0-9]+$ ]] || fail "--max-batch-wait must be a non-negative integer"
[[ "$MAX_BATCH_MB" =~ ^[1-9][0-9]*$ ]] || fail "--max-batch-mb must be a positive integer"

case "$FAIRPLAYED_BUNDLE_ID" in
  com.example.fairplay|com.example.fairplayed)
    echo "warning: replacing placeholder $FAIRPLAYED_BUNDLE_ID with com.m0u.fairplayed" >&2
    FAIRPLAYED_BUNDLE_ID="com.m0u.fairplayed" ;;
esac

PROJ="$HERE/FairPlayed"
OUT="$PROJ/out"
mkdir -p "$OUT"

if [ "$INTERNAL_RUN_BATCH" = "0" ]; then
  PROJECT_FILE="$PROJ/FairPlayed.xcodeproj/project.pbxproj"
  PROJECT_TEAM_IDS="$(sed -nE 's/^[[:space:]]*DEVELOPMENT_TEAM = ([[:alnum:]]{10});$/\1/p' \
    "$PROJECT_FILE" | sort -u)"
  PROJECT_TEAM_COUNT="$(printf '%s\n' "$PROJECT_TEAM_IDS" | sed '/^$/d' | wc -l | tr -d ' ')"

  if [ "$PROJECT_TEAM_COUNT" -gt 1 ]; then
    printf 'Multiple development teams are configured in Xcode:\n%s\n' "$PROJECT_TEAM_IDS" >&2
    fail "select one Team for every FairPlayed build configuration, then close Xcode"
  elif [ "$PROJECT_TEAM_COUNT" = "1" ]; then
    if [ "$TEAM_ID_EXPLICIT" = "0" ]; then
      TEAM_ID="$PROJECT_TEAM_IDS"
      SAVE_TEAM_ID=1
      echo "==> Imported the Team selected in Xcode"
    elif [ "$TEAM_ID" != "$PROJECT_TEAM_IDS" ]; then
      echo "warning: --team-id/TEAM_ID overrides the different Team selected in Xcode" >&2
    fi

    SANITIZED_PROJECT="$(mktemp "${TMPDIR:-/tmp}/fairplayed-project.XXXXXX")"
    sed -E '/^[[:space:]]*DEVELOPMENT_TEAM = [[:alnum:]]{10};$/d' \
      "$PROJECT_FILE" > "$SANITIZED_PROJECT"
    cp "$SANITIZED_PROJECT" "$PROJECT_FILE"
    rm -f "$SANITIZED_PROJECT"
    echo "==> Removed the private Team ID from project.pbxproj"
  fi
fi

if [ -z "$TEAM_ID" ]; then
  echo "No local Apple Development Team is configured." >&2
  echo "Open FairPlayed/FairPlayed.xcodeproj in Xcode, select the FairPlayed target," >&2
  echo "enable Signing & Capabilities > Automatically manage signing, choose your Team," >&2
  echo "save the project, close Xcode, and run this command again." >&2
  fail "Team setup is required once before the first run"
fi

[[ "$TEAM_ID" =~ ^[[:alnum:]]{10}$ ]] || fail "Team ID must contain exactly 10 letters or digits"
if [ "$SAVE_TEAM_ID" = "1" ] && [ "$INTERNAL_RUN_BATCH" = "0" ]; then
  printf 'TEAM_ID=%s\n' "$TEAM_ID" > "$LOCAL_CONFIG"
  chmod 600 "$LOCAL_CONFIG"
  echo "==> Saved Team locally in $LOCAL_CONFIG (ignored by Git)"
fi

for tool in xcodebuild xcrun unzip ditto otool; do
  command -v "$tool" >/dev/null || fail "required tool not found: $tool"
done

if [ "$MACHOS_ONLY" = "1" ] && ! command -v zip >/dev/null 2>&1; then
  if [ "$MACHOS_ONLY_EXPLICIT" = "1" ]; then
    fail "required tool not found for --machos-only: zip"
  fi
  MACHOS_ONLY=0
fi

for ipa in ${IPAS[@]+"${IPAS[@]}"}; do
  [ -f "$ipa" ] || fail "IPA not found: $ipa"
done

if [ -z "$DEVICE" ]; then
  echo "==> Detecting a connected physical device"
  DEVICE_LIST="$(xcrun devicectl list devices 2>/dev/null || true)"
  DEVICE_CANDIDATES="$(printf '%s\n' "$DEVICE_LIST" | grep -E '(^|[[:space:]])available([[:space:]]|\(|$)' | grep -Eo '0000[[:xdigit:]]{4}-[[:xdigit:]]{16}|[[:xdigit:]]{40}' | sort -u || true)"
  if [ -z "$DEVICE_CANDIDATES" ]; then
    DEVICE_CANDIDATES="$(printf '%s\n' "$DEVICE_LIST" | grep -Eo '0000[[:xdigit:]]{4}-[[:xdigit:]]{16}|[[:xdigit:]]{40}' | sort -u || true)"
  fi
  DEVICE_COUNT="$(printf '%s\n' "$DEVICE_CANDIDATES" | sed '/^$/d' | wc -l | tr -d ' ')"
  if [ "$DEVICE_COUNT" = "1" ]; then
    DEVICE="$DEVICE_CANDIDATES"
  elif [ "$DEVICE_COUNT" = "0" ]; then
    fail "no physical iOS/iPadOS device found; connect and unlock it, then use --device <udid>"
  else
    printf 'Multiple physical devices found:\n%s\n' "$DEVICE_CANDIDATES" >&2
    fail "select one with --device <udid>"
  fi
fi

case "$DEVICE" in
  ????????-????-????-????-????????????)
    fail "$DEVICE looks like a simulator UUID; use the physical iPhone UDID from 'xcrun devicectl list devices'" ;;
esac

is_sidecar_active() {
  local dev="$1"
  local details procs
  details="$(xcrun devicectl device info details --device "$dev" 2>/dev/null || true)"
  printf '%s\n' "$details" | grep -Eq 'Device Type:[[:space:]]*iPad' || return 1
  procs="$(xcrun devicectl device info processes --device "$dev" 2>/dev/null || true)"
  printf '%s\n' "$procs" | grep -Eq '/Applications/Sidecar\.app/(PlugIns/ContinuityDisplay\.appex/ContinuityDisplay|Sidecar)'
}

resolve_app_display_name() {
  local app_dir="$1"
  local fallback="$2"
  local plist="$app_dir/Info.plist"
  local candidate=""
  local lproj lstrings key

  for key in CFBundleDisplayName CFBundleName; do
    candidate="$(/usr/libexec/PlistBuddy -c "Print :$key" "$plist" 2>/dev/null || true)"
    [ -n "$candidate" ] && break
    for lproj in zh-Hans.lproj zh_CN.lproj en.lproj Base.lproj; do
      lstrings="$app_dir/$lproj/InfoPlist.strings"
      [ -f "$lstrings" ] || continue
      candidate="$(/usr/libexec/PlistBuddy -c "Print :$key" "$lstrings" 2>/dev/null || true)"
      [ -n "$candidate" ] && break 2
    done
  done

  candidate="${candidate:-$fallback}"
  candidate="$(printf '%s' "$candidate" | tr '/:' '--' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
  printf '%s' "${candidate:-$fallback}"
}

peek_ipa_app_name() {
  if command -v python3 >/dev/null 2>&1; then
    python3 - "$1" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "r") as zf:
    for n in zf.namelist():
        if n.startswith("Payload/"):
            p = n.split("/", 2)
            if len(p) >= 2 and p[1].endswith(".app") and p[1] != ".app":
                print(p[1][:-4])
                break
PY
  else
    (set +o pipefail; unzip -Z1 "$1" 2>/dev/null | sed -nE 's|^Payload/([^/]+)\.app/.*|\1|p' | head -1)
  fi
}

copy_file_fast() {
  local src="$1" dst="$2"
  cp -c "$src" "$dst" 2>/dev/null || cp "$src" "$dst"
}

TOTAL_OK=0
TOTAL_FAIL=0
RESULTS=()

run_batch() {
  local batch_ipas=("$@")
  local batch_names=()
  local batch_displays=()
  local embed_args=()
  local i ipa name disp
  local batch_label=""
  [ "$INTERNAL_BATCH_NUM" -gt 0 ] && batch_label=" [batch #$INTERNAL_BATCH_NUM]"

  [ "$MACHOS_ONLY" = "1" ] && embed_args+=(--slim)

  echo "==> Embedding ${#batch_ipas[@]} IPA(s)$batch_label"
  "$HERE/embed_ipa.sh" ${embed_args[@]+"${embed_args[@]}"} "${batch_ipas[@]}"

  for ipa in "${batch_ipas[@]}"; do
    name="$(peek_ipa_app_name "$ipa")"
    [ -n "$name" ] || fail "embedded payload name could not be determined for $ipa"
    [ -d "$PROJ/payload/$name" ] || fail "missing staged payload directory: $PROJ/payload/$name"
    disp="$(resolve_app_display_name "$PROJ/payload/$name" "$name")"
    for existing in ${batch_displays[@]+"${batch_displays[@]}"}; do
      if [ "$existing" = "$disp" ]; then
        disp="$disp-$name"
        break
      fi
    done
    batch_names+=("$name")
    batch_displays+=("$disp")
  done

  local batch_tmp sidecar_flag_file sidecar_pid=""
  batch_tmp="$(mktemp -d "${TMPDIR:-/tmp}/fairplayed-batch.XXXXXX")"
  sidecar_flag_file="$batch_tmp/sidecar_active"
  case "$RESTORE_SIDECAR" in
    1|true|yes|auto)
      # Probe Sidecar in parallel with xcodebuild so devicectl latency costs 0s.
      (is_sidecar_active "$DEVICE" && echo 1 > "$sidecar_flag_file" || echo 0 > "$sidecar_flag_file") &
      sidecar_pid=$! ;;
  esac

  BUILD_LOG="$OUT/build.log"
  echo "==> Building and signing FairPlayed$batch_label (full log: $BUILD_LOG)"
  set +e
  xcodebuild -project "$PROJ/FairPlayed.xcodeproj" -scheme FairPlayed -configuration Debug \
    -destination "id=$DEVICE" -derivedDataPath "$PROJ/build" -allowProvisioningUpdates \
    PRODUCT_BUNDLE_IDENTIFIER="$FAIRPLAYED_BUNDLE_ID" DEVELOPMENT_TEAM="$TEAM_ID" build \
    2>&1 | tee "$BUILD_LOG"
  BUILD_STATUS=${PIPESTATUS[0]}
  set -e
  if [ "$BUILD_STATUS" -ne 0 ]; then
    [ -z "$sidecar_pid" ] || wait "$sidecar_pid" 2>/dev/null || true
    rm -rf "$batch_tmp"
    echo "Build failed. Relevant diagnostics:" >&2
    grep -E '(^| )error:|BUILD FAILED|provisioning profile|Signing' "$BUILD_LOG" | tail -30 >&2 || true
    if grep -q 'No Account for Team' "$BUILD_LOG"; then
      echo "Xcode has no signed-in Apple account for this Team ID." >&2
      echo "Open Xcode > Settings > Apple Accounts and add or re-authenticate that Apple account." >&2
      echo "Keep $LOCAL_CONFIG unless the Team ID itself is incorrect." >&2
    fi
    return "$BUILD_STATUS"
  fi

  APP_PATH="$PROJ/build/Build/Products/Debug-iphoneos/FairPlayed.app"
  if [ ! -d "$APP_PATH" ]; then
    [ -z "$sidecar_pid" ] || wait "$sidecar_pid" 2>/dev/null || true
    rm -rf "$batch_tmp"
    fail "built app not found: $APP_PATH"
  fi

  echo "==> Installing FairPlayed$batch_label"
  xcrun devicectl device install app --device "$DEVICE" "$APP_PATH"

  if [ "$TRUST_VERIFIED" != "1" ]; then
    echo
    echo "==> Verify the developer certificate on the device"
    echo "    Keep the device unlocked and connected. Open:"
    echo "    Settings > General > VPN & Device Management > Developer App"
    echo "    Select your developer account and tap Trust/Verify if it is shown."
    echo
    if [ -t 0 ]; then
      read -r -p "Press Enter after the developer certificate is trusted... " _
      TRUST_VERIFIED=1
    else
      [ -z "$sidecar_pid" ] || wait "$sidecar_pid" 2>/dev/null || true
      rm -rf "$batch_tmp"
      fail "certificate verification requires an interactive terminal; rerun normally or use --skip-trust-prompt"
    fi
  fi

  echo "==> Decrypting ${#batch_ipas[@]} embedded payload(s)$batch_label"
  SIDECAR_ACTIVE=0
  case "$RESTORE_SIDECAR" in
    0|false|no)
      SIDECAR_ACTIVE=0 ;;
    1|true|yes|auto)
      [ -z "$sidecar_pid" ] || wait "$sidecar_pid" 2>/dev/null || true
      [ "$(cat "$sidecar_flag_file" 2>/dev/null || echo 0)" = "1" ] && SIDECAR_ACTIVE=1 ;;
    *)
      rm -rf "$batch_tmp"
      fail "invalid RESTORE_SIDECAR value: $RESTORE_SIDECAR (expected auto, 0, or 1)" ;;
  esac

  LAUNCH_ARGS=(device process launch --console --terminate-existing --device "$DEVICE")
  [ "$NO_ACTIVATE" != "1" ] || LAUNCH_ARGS+=(--no-activate)
  if [ "$MACHOS_ONLY" = "1" ]; then
    LAUNCH_ENV='{"FPD_AUTORUN":"export","FPD_EXIT":"1","FPD_MACHOS_ONLY":"1","FPD_ZIP_LEVEL":"1","FPD_CLEAN_OUT":"1"}'
  else
    LAUNCH_ENV='{"FPD_AUTORUN":"export","FPD_EXIT":"1","FPD_CLEAN_OUT":"1"}'
  fi

  if [ "${#batch_displays[@]}" -eq 1 ]; then
    EXPORT_LOG="$OUT/export-${batch_displays[0]}.txt"
  else
    EXPORT_LOG="$OUT/export-batch${INTERNAL_BATCH_NUM:+-$INTERNAL_BATCH_NUM}.txt"
  fi

  if [ "$SIDECAR_ACTIVE" = "1" ]; then
    echo "==> Active iPad Sidecar detected; will restore Sidecar immediately after launch"
    : > "$EXPORT_LOG"
    (xcrun devicectl "${LAUNCH_ARGS[@]}" --environment-variables "$LAUNCH_ENV" "$FAIRPLAYED_BUNDLE_ID" > "$EXPORT_LOG" 2>&1) &
    LAUNCH_PID=$!
    for _ in $(seq 1 40); do
      if grep -q "== FairPlayed" "$EXPORT_LOG" 2>/dev/null || ! kill -0 "$LAUNCH_PID" 2>/dev/null; then
        break
      fi
      sleep 0.1
    done
    if kill -0 "$LAUNCH_PID" 2>/dev/null; then
      # Wait past SceneDelegate window activation so com.apple.sidecar isn't immediately overridden.
      sleep 0.8
    fi
    xcrun devicectl device process launch --device "$DEVICE" com.apple.sidecar >/dev/null 2>&1 || true
    set +e
    wait "$LAUNCH_PID"
    LAUNCH_STATUS=$?
    set -e
    cat "$EXPORT_LOG"
    if [ "$LAUNCH_STATUS" -ne 0 ]; then
      rm -rf "$batch_tmp"
      return "$LAUNCH_STATUS"
    fi
  else
    xcrun devicectl "${LAUNCH_ARGS[@]}" \
      --environment-variables "$LAUNCH_ENV" \
      "$FAIRPLAYED_BUNDLE_ID" 2>&1 | tee "$EXPORT_LOG"
  fi

  echo "==> Pulling and assembling decrypted IPA(s)$batch_label"
  local worker_pids=()
  for i in "${!batch_ipas[@]}"; do
    ipa="${batch_ipas[$i]}"
    name="${batch_names[$i]}"
    disp="${batch_displays[$i]}"
    local pulled_ok=0
    local suffix destination remote_src pulled_file

    for suffix in decrypted PARTIAL; do
      destination="$OUT/$disp-$suffix.ipa"
      rm -f "$destination"
      if [ "$MACHOS_ONLY" = "1" ]; then
        remote_src="Documents/Decrypted/$name-machos-$suffix.ipa"
        pulled_file="$OUT/$disp-machos-$suffix.ipa"
        rm -f "$pulled_file"
        if xcrun devicectl device copy from --device "$DEVICE" \
             --domain-type appDataContainer --domain-identifier "$FAIRPLAYED_BUNDLE_ID" \
             --source "$remote_src" --destination "$pulled_file" \
             >/dev/null 2>&1; then
          # Overlap Mac-side zip patching and verification with the next USB pull.
          (
            local assemble_tmp log_file="$batch_tmp/log-$i" res_file="$batch_tmp/res-$i"
            {
              echo "==> Patching IPA on Mac: $disp"
              copy_file_fast "$ipa" "$destination"
              zip -q -d "$destination" '*/SC_Info/*' '*/SC_Info/' 'Payload/*/Watch/*' 'Payload/*/Watch/' >/dev/null 2>&1 || true
              if unzip -Z1 "$pulled_file" >/dev/null 2>&1; then
                assemble_tmp="$(mktemp -d)"
                unzip -o -q "$pulled_file" -d "$assemble_tmp"
                if [ -d "$assemble_tmp/Payload" ]; then
                  (cd "$assemble_tmp" && zip -q -r -y -1 "$destination" Payload)
                fi
                rm -rf "$assemble_tmp"
              fi
              rm -f "$pulled_file"
              echo "pulled $destination"
              if "$HERE/verify_ipa.sh" "$destination"; then
                printf '1\tOK      %s\n' "$destination" > "$res_file"
              else
                printf '0\tFAILED  %s (still encrypted slices)\n' "$destination" > "$res_file"
              fi
            } > "$log_file" 2>&1
          ) &
          worker_pids+=("$!")
          pulled_ok=1
          break
        fi
      else
        if xcrun devicectl device copy from --device "$DEVICE" \
             --domain-type appDataContainer --domain-identifier "$FAIRPLAYED_BUNDLE_ID" \
             --source "Documents/Decrypted/$name-$suffix.ipa" --destination "$destination" \
             >/dev/null 2>&1; then
          (
            local log_file="$batch_tmp/log-$i" res_file="$batch_tmp/res-$i"
            {
              echo "pulled $destination"
              if "$HERE/verify_ipa.sh" "$destination"; then
                printf '1\tOK      %s\n' "$destination" > "$res_file"
              else
                printf '0\tFAILED  %s (still encrypted slices)\n' "$destination" > "$res_file"
              fi
            } > "$log_file" 2>&1
          ) &
          worker_pids+=("$!")
          pulled_ok=1
          break
        fi
      fi
    done

    if [ "$pulled_ok" != "1" ]; then
      printf '0\tFAILED  %s (no output IPA found on device; inspect %s)\n' "$disp" "$EXPORT_LOG" > "$batch_tmp/res-$i"
    fi
  done

  local pid status_flag line
  for pid in ${worker_pids[@]+"${worker_pids[@]}"}; do
    wait "$pid" || true
  done
  for i in "${!batch_ipas[@]}"; do
    [ ! -f "$batch_tmp/log-$i" ] || cat "$batch_tmp/log-$i"
    if [ -f "$batch_tmp/res-$i" ]; then
      IFS=$'\t' read -r status_flag line < "$batch_tmp/res-$i"
      if [ "$status_flag" = "1" ]; then
        TOTAL_OK=$((TOTAL_OK + 1))
      else
        TOTAL_FAIL=$((TOTAL_FAIL + 1))
      fi
    else
      TOTAL_FAIL=$((TOTAL_FAIL + 1))
      line="FAILED  ${batch_displays[$i]} (worker exited unexpectedly)"
    fi
    RESULTS+=("$line")
    [ -z "$INTERNAL_SUMMARY_FILE" ] || printf '%s\n' "$line" >> "$INTERNAL_SUMMARY_FILE"
  done
  rm -rf "$batch_tmp"
}

TRUST_VERIFIED=0
[ "$SKIP_TRUST_PROMPT" = "1" ] && TRUST_VERIFIED=1

if [ "$INTERNAL_RUN_BATCH" = "1" ]; then
  run_batch "${IPAS[@]}"
  [ "$TOTAL_FAIL" -eq 0 ]
  exit $?
fi

echo "==> Configuration"
echo "    Device:              $DEVICE"
echo "    FairPlayed bundle:   $FAIRPLAYED_BUNDLE_ID"
echo "    Development team:    $TEAM_ID"
echo "    Mode:                $([ "$MACHOS_ONLY" = "1" ] && echo "machos-only (slim embed + fast IPA patch)" || echo "full bundle on device")"
echo "    Queued local IPAs:   ${#IPAS[@]}"
echo "    Queued downloads:    ${#TARGET_BUNDLE_IDS[@]} (jobs=$DOWNLOAD_JOBS, coalesce=${COALESCE_WAIT_SEC}s, max-wait=${MAX_BATCH_WAIT_SEC}s)"

if [ "${#TARGET_BUNDLE_IDS[@]}" -gt 0 ]; then
  command -v ipatool >/dev/null || fail "ipatool is required for --download (brew install ipatool)"
  command -v python3 >/dev/null || fail "python3 is required for pipelined downloads"
  DL_DIR="$OUT/downloads"
  mkdir -p "$DL_DIR"
  SUMMARY_TMP="$(mktemp "${TMPDIR:-/tmp}/fairplayed-summary.XXXXXX")"
  trap 'rm -f "$SUMMARY_TMP"' EXIT

  # Pipelined concurrent downloader + dynamic ETA batch scheduler.
  # Keeps downloading slow/large apps in the background while earlier ready batches decrypt on device.
  set +e
  python3 - "$HERE/fpdecrypt.sh" "$DL_DIR" "$SUMMARY_TMP" "$DOWNLOAD_JOBS" "$COALESCE_WAIT_SEC" "$MAX_BATCH_WAIT_SEC" "$MAX_BATCH_MB" \
    "$DEVICE" "$FAIRPLAYED_BUNDLE_ID" "$TEAM_ID" "$PLATFORM" "$SKIP_TRUST_PROMPT" "$NO_ACTIVATE" "$MACHOS_ONLY" "$RESTORE_SIDECAR" \
    "${IPAS[@]+"${IPAS[@]}"}" "--" "${TARGET_BUNDLE_IDS[@]}" <<'PY'
import collections
import concurrent.futures
import os
import pty
import re
import select
import subprocess
import sys
import threading
import time
import zipfile

(
    fpdecrypt_path, dl_dir, summary_file, jobs_s, coalesce_s, max_wait_s, max_batch_mb_s,
    device, bundle_id, team_id, platform, skip_trust, no_activate, machos_only, restore_sidecar,
    *rest
) = sys.argv[1:]

sep = rest.index("--")
local_ipas = rest[:sep]
download_ids = rest[sep + 1:]

jobs = int(jobs_s)
coalesce_sec = float(coalesce_s)
max_wait_sec = float(max_wait_s)
max_batch_bytes = int(max_batch_mb_s) * 1024 * 1024

UNIT_MULT = {
    "B": 1, "KB": 1000, "KIB": 1024, "MB": 1000**2, "MIB": 1024**2,
    "GB": 1000**3, "GIB": 1024**3,
}
ANSI_RE = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")
PROG_BYTES_RE = re.compile(
    r"([\d.]+)\s*([KMG]?i?B)?\s*/\s*([\d.]+)\s*([KMG]?i?B)(?:,\s*([\d.]+)\s*([KMG]?i?B)/s)?",
    re.IGNORECASE,
)
PROG_TIME_RE = re.compile(r"\[([0-9hms]+):([0-9hms]+)\]")

def parse_duration(s):
    total = 0
    for val, unit in re.findall(r"(\d+)([hms])", s):
        v = int(val)
        if unit == "h":
            total += v * 3600
        elif unit == "m":
            total += v * 60
        else:
            total += v
    return total

def to_bytes(val_s, unit_s):
    return float(val_s) * UNIT_MULT.get(unit_s.upper(), 1)

def inspect_ready_ipa(ipa_path):
    """Returns (app_name, estimated_staged_bytes) quickly for batch packing."""
    app_name = os.path.basename(ipa_path)
    staged_bytes = 0
    slim = (machos_only == "1")
    try:
        with zipfile.ZipFile(ipa_path, "r") as zf:
            prefix = None
            for n in zf.namelist():
                if n.startswith("Payload/"):
                    parts = n.split("/", 2)
                    if len(parts) >= 2 and parts[1].endswith(".app") and parts[1] != ".app":
                        prefix = f"Payload/{parts[1]}/"
                        app_name = parts[1][:-4]
                        break
            if prefix:
                for info in zf.infolist():
                    if info.is_dir() or not info.filename.startswith(prefix):
                        continue
                    rel = info.filename[len(prefix):]
                    if rel.startswith("Watch/"):
                        continue
                    if slim:
                        if rel == "Info.plist" or "SC_Info/" in rel or rel.endswith(".dylib") or "." not in os.path.basename(rel):
                            staged_bytes += info.file_size
                    else:
                        staged_bytes += info.file_size
    except Exception:
        staged_bytes = os.path.getsize(ipa_path) if os.path.exists(ipa_path) else 0
    return app_name, max(staged_bytes, 1024)

lock = threading.Lock()
tasks = {}
for bid in download_ids:
    tasks[bid] = {
        "bid": bid,
        "state": "queued",  # queued | downloading | done | failed
        "started_at": 0.0,
        "done_bytes": 0,
        "total_bytes": 0,
        "speed_bps": 0.0,
        "eta_sec": None,
        "ipa": os.path.join(dl_dir, f"{bid}.ipa"),
        "log": os.path.join(dl_dir, f"{bid}.log"),
        "last_sample_t": 0.0,
        "last_sample_b": 0,
    }

ready_queue = collections.deque()
for p in local_ipas:
    aname, smem = inspect_ready_ipa(p)
    ready_queue.append({"ipa": p, "label": os.path.basename(p), "app_name": aname, "staged_bytes": smem})

completed_speeds = []
download_failures = []
stop_event = threading.Event()

def download_worker(bid):
    dst = tasks[bid]["ipa"]
    tmp_dst = dst + ".tmp"
    log_path = tasks[bid]["log"]
    for p in (dst, tmp_dst, log_path):
        try:
            os.remove(p)
        except FileNotFoundError:
            pass

    cmd = ["ipatool", "download", "--bundle-identifier", bid, "--purchase", "--output", dst]
    if platform:
        cmd.extend(["--platform", platform])

    with lock:
        tasks[bid]["state"] = "downloading"
        tasks[bid]["started_at"] = time.monotonic()
        tasks[bid]["last_sample_t"] = time.monotonic()
        print(f"==> Downloading {bid}", flush=True)

    master_fd, slave_fd = pty.openpty()
    proc = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=slave_fd, stderr=slave_fd, close_fds=True)
    os.close(slave_fd)

    buf = b""
    captured = []
    try:
        while True:
            r, _, _ = select.select([master_fd], [], [], 0.25)
            if master_fd in r:
                try:
                    chunk = os.read(master_fd, 4096)
                except OSError:
                    chunk = b""
                if not chunk:
                    break
                buf += chunk
                lines = re.split(rb"[\r\n]+", buf)
                buf = lines[-1]
                for raw_line in lines[:-1]:
                    clean = ANSI_RE.sub("", raw_line.decode("utf-8", errors="replace")).strip()
                    if not clean:
                        continue
                    captured.append(clean)
                    m_bytes = PROG_BYTES_RE.search(clean)
                    m_time = PROG_TIME_RE.search(clean)
                    if m_bytes:
                        done_b = to_bytes(m_bytes.group(1), m_bytes.group(2) or m_bytes.group(4))
                        tot_b = to_bytes(m_bytes.group(3), m_bytes.group(4))
                        spd_b = to_bytes(m_bytes.group(5), m_bytes.group(6)) if m_bytes.group(5) else 0.0
                        with lock:
                            t = tasks[bid]
                            t["done_bytes"] = int(done_b)
                            t["total_bytes"] = int(tot_b)
                            if spd_b > 0:
                                t["speed_bps"] = spd_b if t["speed_bps"] <= 0 else (0.6 * t["speed_bps"] + 0.4 * spd_b)
                            if m_time:
                                t["eta_sec"] = float(parse_duration(m_time.group(2)))
                            elif t["speed_bps"] > 0:
                                t["eta_sec"] = max(0.0, (tot_b - done_b) / t["speed_bps"])
            elif proc.poll() is not None:
                break
    finally:
        os.close(master_fd)

    rc = proc.wait()
    if buf:
        clean = ANSI_RE.sub("", buf.decode("utf-8", errors="replace")).strip()
        if clean:
            captured.append(clean)
    with open(log_path, "w", encoding="utf-8") as lf:
        lf.write("\n".join(captured[-200:]) + "\n")

    if rc == 0 and os.path.isfile(dst):
        dur = max(0.1, time.monotonic() - tasks[bid]["started_at"])
        sz = os.path.getsize(dst)
        aname, smem = inspect_ready_ipa(dst)
        with lock:
            tasks[bid]["state"] = "done"
            tasks[bid]["done_bytes"] = sz
            tasks[bid]["total_bytes"] = sz
            tasks[bid]["eta_sec"] = 0.0
            completed_speeds.append(sz / dur)
            ready_queue.append({"ipa": dst, "label": bid, "app_name": aname, "staged_bytes": smem})
            print(f"    downloaded {bid} ({sz / 1048576.0:.1f} MB in {dur:.1f}s -> {sz / dur / 1048576.0:.1f} MB/s)", flush=True)
    else:
        with lock:
            tasks[bid]["state"] = "failed"
            download_failures.append((bid, log_path))
            print(f"error: failed to download {bid} (log: {log_path})", file=sys.stderr, flush=True)
            for line in captured[-15:]:
                print(f"  {line}", file=sys.stderr, flush=True)

def update_tmp_file_rates():
    """Fallback byte-rate updater when progressbar text isn't emitted yet."""
    now = time.monotonic()
    with lock:
        for t in tasks.values():
            if t["state"] != "downloading":
                continue
            tmp = t["ipa"] + ".tmp"
            if os.path.isfile(tmp):
                sz = os.path.getsize(tmp)
                dt = now - t["last_sample_t"]
                if dt >= 1.5 and sz >= t["last_sample_b"]:
                    rate = (sz - t["last_sample_b"]) / dt
                    if rate > 0:
                        t["speed_bps"] = rate if t["speed_bps"] == 0 else (0.5 * t["speed_bps"] + 0.5 * rate)
                    t["last_sample_t"] = now
                    t["last_sample_b"] = sz
                if sz > t["done_bytes"]:
                    t["done_bytes"] = sz
                if t["total_bytes"] > t["done_bytes"] and t["speed_bps"] > 0:
                    t["eta_sec"] = (t["total_bytes"] - t["done_bytes"]) / t["speed_bps"]

def take_batch_from_ready():
    """Greedily takes collision-free prefix fitting max_batch_bytes."""
    batch = []
    seen_names = set()
    total_b = 0
    while ready_queue:
        item = ready_queue[0]
        if item["app_name"] in seen_names:
            break
        if batch and (total_b + item["staged_bytes"] > max_batch_bytes):
            break
        ready_queue.popleft()
        seen_names.add(item["app_name"])
        total_b += item["staged_bytes"]
        batch.append(item)
    return batch, len(ready_queue) > 0

def run_decrypt_batch(batch_items, batch_num, trust_already_done):
    cmd = [
        fpdecrypt_path,
        "--_run-batch",
        "--_batch-num", str(batch_num),
        "--_summary-file", summary_file,
        "--device", device,
        "--fairplayed-bundle-id", bundle_id,
        "--team-id", team_id,
    ]
    if platform:
        cmd.extend(["--platform", platform])
    if skip_trust == "1" or trust_already_done:
        cmd.append("--skip-trust-prompt")
    if no_activate == "1":
        cmd.append("--no-activate")
    cmd.append("--machos-only" if machos_only == "1" else "--no-machos-only")
    cmd.append("--")
    cmd.extend(item["ipa"] for item in batch_items)
    child_env = os.environ.copy()
    child_env["RESTORE_SIDECAR"] = restore_sidecar
    return subprocess.run(cmd, env=child_env).returncode

executor = concurrent.futures.ThreadPoolExecutor(max_workers=jobs)
futures = [executor.submit(download_worker, bid) for bid in download_ids]

batch_num = 0
batch_failures = 0
trust_done = (skip_trust == "1")
first_ready_at = None
last_wait_log = 0.0

try:
    while True:
        update_tmp_file_rates()
        now = time.monotonic()
        batch_to_run = None

        with lock:
            if ready_queue and first_ready_at is None:
                first_ready_at = now

            pending_dl = [t for t in tasks.values() if t["state"] in ("queued", "downloading")]
            if ready_queue:
                # Check if ready_queue already requires splitting (collision or batch size ceiling).
                seen = set()
                b_sum = 0
                must_split = False
                for idx, item in enumerate(ready_queue):
                    if item["app_name"] in seen or (idx > 0 and b_sum + item["staged_bytes"] > max_batch_bytes):
                        must_split = True
                        break
                    seen.add(item["app_name"])
                    b_sum += item["staged_bytes"]

                if not pending_dl or must_split:
                    batch_to_run, _ = take_batch_from_ready()
                else:
                    waited = now - first_ready_at
                    fast = [
                        t for t in pending_dl
                        if t["state"] == "downloading" and t["eta_sec"] is not None and t["eta_sec"] <= coalesce_sec
                    ]
                    warming = [
                        t for t in pending_dl
                        if t["state"] == "downloading" and t["total_bytes"] == 0 and (now - t["started_at"]) < 5.0
                    ]
                    if waited >= max_wait_sec:
                        print(f"==> [scheduler] dispatching {len(ready_queue)} ready app(s) (waited {waited:.0f}s cap)", flush=True)
                        batch_to_run, _ = take_batch_from_ready()
                    elif fast or (warming and waited < 6.0):
                        if now - last_wait_log >= 5.0:
                            last_wait_log = now
                            if fast:
                                desc = ", ".join(f"{t['bid']} ~{t['eta_sec']:.0f}s" for t in sorted(fast, key=lambda x: x["eta_sec"])[:3])
                                print(f"==> [scheduler] {len(ready_queue)} ready, coalescing with finishing download(s): {desc}", flush=True)
                            else:
                                print(f"==> [scheduler] {len(ready_queue)} ready, briefly checking {len(warming)} starting download(s)...", flush=True)
                    else:
                        known_etas = [t["eta_sec"] for t in pending_dl if t["eta_sec"] is not None]
                        if known_etas:
                            min_eta = min(known_etas)
                            reason = f"next finishing download ETA ~{min_eta:.0f}s > {coalesce_sec:.0f}s coalesce window"
                        else:
                            reason = f"{len(pending_dl)} background download(s) still sizing/queued"
                        print(f"==> [scheduler] dispatching {len(ready_queue)} ready app(s) now ({reason})", flush=True)
                        batch_to_run, _ = take_batch_from_ready()

            if batch_to_run is not None:
                first_ready_at = now if ready_queue else None

        if batch_to_run:
            batch_num += 1
            rc = run_decrypt_batch(batch_to_run, batch_num, trust_done)
            if rc != 0:
                batch_failures += 1
            else:
                trust_done = True
            # Immediately re-loop without sleeping in case new downloads completed during decryption.
            continue

        with lock:
            all_dl_done = all(t["state"] in ("done", "failed") for t in tasks.values())
            empty_ready = (len(ready_queue) == 0)
        if all_dl_done and empty_ready:
            break

        time.sleep(0.5)
finally:
    executor.shutdown(wait=True)

sys.exit(1 if (download_failures or batch_failures) else 0)
PY
  PIPE_STATUS=$?
  set -e

  echo
  echo "==> Summary"
  if [ -s "$SUMMARY_TMP" ]; then
    while IFS= read -r line; do
      echo "    $line"
      case "$line" in
        OK*) TOTAL_OK=$((TOTAL_OK + 1)) ;;
        *) TOTAL_FAIL=$((TOTAL_FAIL + 1)) ;;
      esac
    done < "$SUMMARY_TMP"
  fi
  echo "    ($TOTAL_OK ok, $TOTAL_FAIL failed)"
  [ "$PIPE_STATUS" -eq 0 ] && [ "$TOTAL_FAIL" -eq 0 ]
  exit $?
fi

# Local-IPA-only path: group all IPAs in one batch unless .app basenames collide or slim payload exceeds MAX_BATCH_MB.
BATCH_IPAS=()
BATCH_NAMES=()
BATCH_BYTES=0
MAX_BATCH_BYTES=$((MAX_BATCH_MB * 1024 * 1024))
BATCH_COUNTER=0
for ipa in "${IPAS[@]}"; do
  app_name="$(peek_ipa_app_name "$ipa")"
  [ -n "$app_name" ] || fail "no Payload/*.app found in $ipa"
  ipa_bytes="$(wc -c < "$ipa" | tr -d ' ')"
  collision=0
  for existing in ${BATCH_NAMES[@]+"${BATCH_NAMES[@]}"}; do
    if [ "$existing" = "$app_name" ]; then
      collision=1
      break
    fi
  done
  if [ "${#BATCH_IPAS[@]}" -gt 0 ] && { [ "$collision" = "1" ] || [ $((BATCH_BYTES + ipa_bytes)) -gt "$MAX_BATCH_BYTES" ]; }; then
    BATCH_COUNTER=$((BATCH_COUNTER + 1))
    INTERNAL_BATCH_NUM="$BATCH_COUNTER"
    run_batch "${BATCH_IPAS[@]}"
    TRUST_VERIFIED=1
    BATCH_IPAS=()
    BATCH_NAMES=()
    BATCH_BYTES=0
  fi
  BATCH_IPAS+=("$ipa")
  BATCH_NAMES+=("$app_name")
  BATCH_BYTES=$((BATCH_BYTES + ipa_bytes))
done
if [ "${#BATCH_IPAS[@]}" -gt 0 ]; then
  if [ "$BATCH_COUNTER" -gt 0 ]; then
    BATCH_COUNTER=$((BATCH_COUNTER + 1))
    INTERNAL_BATCH_NUM="$BATCH_COUNTER"
  fi
  run_batch "${BATCH_IPAS[@]}"
fi

echo
echo "==> Summary ($TOTAL_OK ok, $TOTAL_FAIL failed)"
for line in ${RESULTS[@]+"${RESULTS[@]}"}; do
  echo "    $line"
done

[ "$TOTAL_FAIL" -eq 0 ]
