#!/usr/bin/env bash
#
# fakedrive.sh - Detect fake-capacity USB drives / SSDs and reformat them
#                to their real usable size.
#
# Licence: MIT. Provided as-is, no warranty. Read the README before use.
#
set -uo pipefail

VERSION="1.1"
PROG="$(basename "$0")"

# ---------------------------------------------------------------- colours ---
if [ -t 1 ]; then
  R=$'\033[31m'; G=$'\033[32m'; Y=$'\033[33m'; B=$'\033[34m'
  BOLD=$'\033[1m'; N=$'\033[0m'
else
  R=""; G=""; Y=""; B=""; BOLD=""; N=""
fi

info()  { echo "${B}==>${N} $*"; }
ok()    { echo "${G}  ok${N}  $*"; }
warn()  { echo "${Y}  !!${N}  $*"; }
err()   { echo "${R}  xx${N}  $*" >&2; }
die()   { err "$*"; exit 1; }

# ------------------------------------------------------------------ state ---
DEV=""             # resolved /dev/sdX
DEV_ID=""          # stable /dev/disk/by-id/... path
SECTOR=512         # logical sector size
ANNOUNCED=0        # announced size in bytes
REAL_BYTES=0       # measured usable size in bytes
ASSUME_YES=0
MARGIN_PCT=3       # safety margin subtracted from the measured size

# =========================================================== helpers ========

need_root() {
  [ "$(id -u)" -eq 0 ] || die "This command needs root. Re-run with sudo."
}

need_tools() {
  local missing=()
  for t in lsblk blockdev dd wipefs; do
    command -v "$t" >/dev/null 2>&1 || missing+=("$t")
  done
  [ ${#missing[@]} -eq 0 ] || die "Missing tools: ${missing[*]}"
}

human() {  # bytes -> human readable
  local b=$1
  if   [ "$b" -ge 1099511627776 ]; then printf '%.2f TiB' "$(echo "$b/1099511627776" | bc -l)"
  elif [ "$b" -ge 1073741824 ];    then printf '%.2f GiB' "$(echo "$b/1073741824" | bc -l)"
  elif [ "$b" -ge 1048576 ];       then printf '%.2f MiB' "$(echo "$b/1048576" | bc -l)"
  else printf '%d B' "$b"; fi
}

# Resolve a user-supplied identifier (sdb, /dev/sdb, by-id path, serial
# fragment or model fragment) into a real device node. Because /dev/sdX is
# reassigned on every replug, we always look up and remember the by-id path.
resolve_device() {
  local input="$1" cand=""

  # by-id path given directly
  if [ -L "$input" ]; then
    cand="$(readlink -f "$input")"
  # /dev/sdX or bare sdX
  elif [ -b "$input" ]; then
    cand="$input"
  elif [ -b "/dev/$input" ]; then
    cand="/dev/$input"
  else
    # treat as a fragment to search for in by-id names
    local matches
    matches=$(find /dev/disk/by-id -maxdepth 1 -name "*${input}*" ! -name "*-part*" 2>/dev/null)
    local count
    count=$(printf '%s\n' "$matches" | grep -c . || true)
    [ "$count" -eq 0 ] && die "No device matches '$input'. Run: $PROG list"
    [ "$count" -gt 1 ] && {
      err "'$input' matches several devices:"
      printf '%s\n' "$matches" | sed 's/^/       /' >&2
      exit 1
    }
    cand="$(readlink -f "$matches")"
  fi

  [ -b "$cand" ] || die "'$cand' is not a block device."

  # reject partitions: we always work on the whole disk
  local base; base=$(basename "$cand")
  if [ -f "/sys/class/block/$base/partition" ]; then
    die "'$cand' is a partition. Pass the whole disk instead (e.g. /dev/sdb)."
  fi

  DEV="$cand"
  DEV_ID=""
  local l
  for l in /dev/disk/by-id/*; do
    [ -L "$l" ] || continue
    case "$l" in *-part*) continue ;; esac
    if [ "$(readlink -f "$l")" = "$DEV" ]; then DEV_ID="$l"; break; fi
  done
}

# Guard against wiping the system disk or anything currently in use by the OS.
safety_check() {
  local base; base=$(basename "$DEV")

  # Is the root filesystem on this disk?
  local rootsrc rootdisk
  rootsrc=$(findmnt -no SOURCE / 2>/dev/null || true)
  if [ -n "$rootsrc" ] && [ -b "$rootsrc" ]; then
    rootdisk=$(lsblk -no PKNAME "$rootsrc" 2>/dev/null | head -1)
    [ -z "$rootdisk" ] && rootdisk=$(basename "$rootsrc")
    if [ "$rootdisk" = "$base" ]; then
      die "REFUSING: $DEV holds the root filesystem."
    fi
  fi

  # Any mounted partition on this disk?
  local mounted
  mounted=$(lsblk -no MOUNTPOINT "$DEV" 2>/dev/null | grep -c . || true)
  if [ "$mounted" -gt 0 ]; then
    warn "Partitions of $DEV are mounted:"
    lsblk -no NAME,MOUNTPOINT "$DEV" | grep -v '^\S*\s*$' | sed 's/^/       /'
    warn "They will be unmounted."
  fi

  # Removable flag (informational only: many USB-SATA bridges report 0)
  local rem=0
  [ -r "/sys/class/block/$base/removable" ] && rem=$(cat "/sys/class/block/$base/removable")
  local tran; tran=$(lsblk -dno TRAN "$DEV" 2>/dev/null || true)
  if [ "$rem" != "1" ] && [ "$tran" != "usb" ]; then
    warn "$DEV is not flagged removable and is not on the USB bus."
    warn "Make very sure this is the drive you want to destroy."
  fi
}

unmount_all() {
  local p
  for p in $(lsblk -lno NAME "$DEV" | tail -n +2); do
    if findmnt -rno TARGET "/dev/$p" >/dev/null 2>&1; then
      umount "/dev/$p" 2>/dev/null && ok "unmounted /dev/$p"
    fi
  done
  findmnt -rno TARGET "$DEV" >/dev/null 2>&1 && umount "$DEV" 2>/dev/null
  return 0
}

load_geometry() {
  SECTOR=$(blockdev --getss "$DEV")
  ANNOUNCED=$(blockdev --getsize64 "$DEV")
}

confirm_destructive() {
  local action="$1"
  echo
  echo "${BOLD}${R}  ##  DESTRUCTIVE OPERATION  ##${N}"
  echo "  Action : $action"
  echo "  Device : $DEV"
  [ -n "$DEV_ID" ] && echo "  Stable : $DEV_ID"
  echo "  Model  : $(lsblk -dno MODEL "$DEV" 2>/dev/null | xargs || echo '?')"
  echo "  Size   : $(human "$ANNOUNCED") (announced)"
  echo
  echo "  ${R}ALL DATA ON THIS DEVICE WILL BE LOST.${N}"
  echo
  if [ "$ASSUME_YES" -eq 1 ]; then
    warn "--yes given, proceeding without confirmation."
    return 0
  fi
  local reply
  read -r -p "  Type exactly ${BOLD}DESTROY${N} to continue: " reply
  [ "$reply" = "DESTROY" ] || die "Aborted."
}

# =========================================================== marker I/O =====
# A test position P is genuinely backed by real flash only if BOTH hold:
#   1. the marker written at P reads back correctly, and
#   2. the marker written at block 0 is still intact afterwards.
# Check 2 is what catches wrap-around fakes: those silently redirect high
# addresses onto low ones, so writing at P would clobber block 0 while
# still reading back "correctly" at P.

MARK0="FAKEDRIVE-ORIGIN-BLOCK-0000"

write_marker() {  # $1=block index, $2=payload string
  local blk="$1" payload="$2" tmp
  tmp=$(mktemp)
  { printf '%s' "$payload"; head -c "$SECTOR" /dev/zero | tr '\0' '.'; } \
    | head -c "$SECTOR" > "$tmp"
  dd if="$tmp" of="$DEV" bs="$SECTOR" seek="$blk" count=1 \
     oflag=direct conv=fsync status=none 2>/dev/null
  local rc=$?
  rm -f "$tmp"
  return $rc
}

read_marker() {  # $1=block index -> prints payload prefix, empty on failure
  local blk="$1"
  dd if="$DEV" bs="$SECTOR" skip="$blk" count=1 iflag=direct status=none 2>/dev/null \
    | tr -d '\0' | head -c 40
}

drop_cache() {
  sync 2>/dev/null
  echo 3 > /proc/sys/vm/drop_caches 2>/dev/null || true
  blockdev --flushbufs "$DEV" 2>/dev/null || true
}

# Returns 0 if block index $1 is genuinely usable, 1 otherwise.
test_block() {
  local blk="$1"
  local payload="FAKEDRIVE-BLOCK-${blk}-MARKER"

  write_marker 0 "$MARK0" || return 1
  write_marker "$blk" "$payload" || return 1
  drop_cache

  local got_p got_0
  got_p=$(read_marker "$blk")
  got_0=$(read_marker 0)

  case "$got_p" in "$payload"*) ;; *) return 1 ;; esac   # dead / unreadable
  case "$got_0" in "$MARK0"*)   ;; *) return 1 ;; esac   # wrap-around detected
  return 0
}

# =========================================================== commands =======

cmd_list() {
  echo
  printf '%-12s %-10s %-22s %-18s %-6s %s\n' \
         "DEVICE" "SIZE" "MODEL" "SERIAL" "BUS" "STABLE PATH"
  printf '%s\n' "--------------------------------------------------------------------------------------------"
  local d
  for d in /sys/block/*; do
    local name; name=$(basename "$d")
    case "$name" in loop*|ram*|zram*|dm-*|sr*|md*) continue ;; esac
    local dev="/dev/$name"
    [ -b "$dev" ] || continue
    local size model serial tran byid=""
    size=$(lsblk -dno SIZE "$dev" 2>/dev/null | xargs)
    model=$(lsblk -dno MODEL "$dev" 2>/dev/null | xargs)
    serial=$(lsblk -dno SERIAL "$dev" 2>/dev/null | xargs)
    tran=$(lsblk -dno TRAN "$dev" 2>/dev/null | xargs)
    local l
    for l in /dev/disk/by-id/*; do
      [ -L "$l" ] || continue
      case "$l" in *-part*) continue ;; esac
      if [ "$(readlink -f "$l")" = "$dev" ]; then byid="$l"; break; fi
    done
    printf '%-12s %-10s %-22s %-18s %-6s %s\n' \
           "$dev" "${size:-?}" "${model:0:22}" "${serial:0:18}" "${tran:-?}" "${byid:-—}"
  done
  echo
  echo "Use the stable path (or a serial fragment) instead of /dev/sdX:"
  echo "  it survives unplug/replug, /dev/sdX does not."
  echo
}

cmd_probe() {
  need_root; load_geometry; safety_check

  echo
  info "Probing $DEV"
  echo "    announced : $(human "$ANNOUNCED")  ($((ANNOUNCED / SECTOR)) blocks of ${SECTOR} B)"
  [ -n "$DEV_ID" ] && echo "    stable id : $DEV_ID"
  echo
  warn "This test WRITES to the device. Existing data will be corrupted."
  confirm_destructive "capacity probe (writes markers across the device)"

  unmount_all

  local total_blocks=$((ANNOUNCED / SECTOR))

  info "Phase 1 - coarse sweep"
  local lo=0 hi=0 gb
  for gb in 1 2 4 8 16 32 64 128 256 512 1024 2048 4096 8192 16384; do
    local blk=$(( gb * 1073741824 / SECTOR ))
    [ "$blk" -ge "$total_blocks" ] && break
    printf '    %6s GiB ... ' "$gb"
    if test_block "$blk"; then
      echo "${G}ok${N}"; lo=$blk
    else
      echo "${R}fail${N}"; hi=$blk; break
    fi
  done

  if [ "$hi" -eq 0 ]; then
    hi=$total_blocks
    printf '    %6s     ... ' "last block"
    if test_block $((total_blocks - 1)); then
      echo "${G}ok${N}"
      REAL_BYTES=$ANNOUNCED
      echo
      ok "No fake capacity detected. The drive appears genuine."
      echo "    usable: $(human "$REAL_BYTES")"
      return 0
    else
      echo "${R}fail${N}"
    fi
  fi

  echo
  info "Phase 2 - binary search between $(human $((lo * SECTOR))) and $(human $((hi * SECTOR)))"
  local iter=0
  while [ $((hi - lo)) -gt $((268435456 / SECTOR)) ] && [ $iter -lt 40 ]; do
    local mid=$(( (lo + hi) / 2 ))
    printf '    testing %-12s ... ' "$(human $((mid * SECTOR)))"
    if test_block "$mid"; then echo "${G}ok${N}"; lo=$mid
    else echo "${R}fail${N}"; hi=$mid; fi
    iter=$((iter + 1))
  done

  REAL_BYTES=$(( lo * SECTOR ))

  echo
  echo "${BOLD}  RESULT${N}"
  echo "    announced : $(human "$ANNOUNCED")"
  echo "    real      : ~$(human "$REAL_BYTES")"
  if [ "$REAL_BYTES" -lt $((ANNOUNCED / 2)) ]; then
    local ratio=$(( ANNOUNCED / (REAL_BYTES > 0 ? REAL_BYTES : 1) ))
    echo
    err "COUNTERFEIT DRIVE - overstated by a factor of ~${ratio}"
    echo
    echo "    Writing past $(human "$REAL_BYTES") is silently discarded or"
    echo "    overwrites earlier data. Reformat before using it:"
    echo
    echo "      sudo $PROG format ${DEV_ID:-$DEV}"
    echo
  fi

  # persist for a later 'format' run
  local statedir="/var/lib/fakedrive"
  mkdir -p "$statedir" 2>/dev/null && \
    echo "$REAL_BYTES" > "$statedir/$(basename "${DEV_ID:-$DEV}").size" 2>/dev/null
  return 0
}

cmd_format() {
  local fstype="ext4" label="RECOVERED" forced_size=""
  while [ $# -gt 0 ]; do
    case "$1" in
      -t|--type)  fstype="$2"; shift 2 ;;
      -L|--label) label="$2"; shift 2 ;;
      -s|--size)  forced_size="$2"; shift 2 ;;
      *) die "Unknown option for format: $1" ;;
    esac
  done

  need_root; load_geometry; safety_check

  # Determine the size to use
  if [ -n "$forced_size" ]; then
    REAL_BYTES=$(parse_size "$forced_size")
  else
    local statefile="/var/lib/fakedrive/$(basename "${DEV_ID:-$DEV}").size"
    if [ -r "$statefile" ]; then
      REAL_BYTES=$(cat "$statefile")
      info "Using measured size from a previous probe: $(human "$REAL_BYTES")"
    else
      die "No probe result for this device. Run '$PROG probe ${DEV_ID:-$DEV}' first, or pass --size."
    fi
  fi

  local target=$(( REAL_BYTES * (100 - MARGIN_PCT) / 100 ))
  target=$(( target / 1048576 * 1048576 ))   # round down to whole MiB
  [ "$target" -gt 1048576 ] || die "Usable size is too small to format ($(human "$target"))."

  echo
  info "Formatting plan"
  echo "    measured usable : $(human "$REAL_BYTES")"
  echo "    safety margin   : ${MARGIN_PCT}%"
  echo "    filesystem size : $(human "$target")"
  echo "    filesystem type : $fstype"
  echo "    label           : $label"
  echo
  echo "    Note: the filesystem is written directly to the whole device,"
  echo "    without a partition table. A partition table would need to write"
  echo "    a backup header at the (non-existent) end of the disk and fail."

  confirm_destructive "format as $fstype, capped at $(human "$target")"

  unmount_all
  info "Clearing old signatures"
  wipefs -a "$DEV" >/dev/null 2>&1 || warn "wipefs reported an error (usually harmless)"
  dd if=/dev/zero of="$DEV" bs=1M count=16 oflag=direct conv=fsync status=none 2>/dev/null || true

  case "$fstype" in
    ext4|ext3|ext2)
      local blocks=$(( target / 4096 ))
      info "mkfs.$fstype -b 4096 (${blocks} blocks)"
      mkfs."$fstype" -q -b 4096 -L "$label" -m 0 "$DEV" "$blocks" \
        || die "mkfs.$fstype failed."
      ;;
    vfat|fat32)
      local kb=$(( target / 1024 ))
      info "mkfs.vfat -F 32 (${kb} KiB)"
      mkfs.vfat -F 32 -n "${label:0:11}" "$DEV" "$kb" \
        || die "mkfs.vfat failed."
      warn "FAT32 cannot store files larger than 4 GiB."
      ;;
    *)
      die "Unsupported filesystem '$fstype'. Use ext4 or vfat.
     exfat/ntfs need a partition table, which this device cannot accept."
      ;;
  esac

  sync
  ok "Filesystem created."
  echo
  info "Mount it with:"
  echo "      sudo mkdir -p /mnt/usb"
  echo "      sudo mount ${DEV_ID:-$DEV} /mnt/usb"
  echo
  info "Then validate the whole surface:"
  echo "      sudo $PROG verify /mnt/usb"
  echo
}

parse_size() {  # accepts 56G, 56GiB, 57000M, or raw bytes
  local s="${1^^}"
  local num="${s//[^0-9.]/}"
  case "$s" in
    *T*) echo "$(echo "$num * 1099511627776" | bc | cut -d. -f1)" ;;
    *G*) echo "$(echo "$num * 1073741824"    | bc | cut -d. -f1)" ;;
    *M*) echo "$(echo "$num * 1048576"       | bc | cut -d. -f1)" ;;
    *K*) echo "$(echo "$num * 1024"          | bc | cut -d. -f1)" ;;
    *)   echo "${num%.*}" ;;
  esac
}

cmd_verify() {
  local mnt="${1:-}"
  [ -n "$mnt" ] || die "Usage: $PROG verify <mountpoint>"
  [ -d "$mnt" ] || die "'$mnt' is not a directory."
  findmnt -rno TARGET "$mnt" >/dev/null 2>&1 || die "'$mnt' is not a mountpoint."

  command -v f3write >/dev/null 2>&1 || die "f3 is not installed. Run: sudo dnf install f3"

  local avail; avail=$(df -B1 --output=avail "$mnt" | tail -1 | xargs)
  echo
  info "Full surface verification of $mnt"
  echo "    free space : $(human "$avail")"
  echo "    This fills the volume, then reads everything back."
  echo "    On a slow counterfeit drive (10-15 MB/s) expect several hours."
  echo
  read -r -p "  Continue? [y/N] " reply
  case "$reply" in y|Y|yes|YES) ;; *) die "Aborted." ;; esac

  f3write "$mnt" || warn "f3write ended with an error"
  echo
  f3read "$mnt"
  echo
  info "Interpreting the output: 'Data LOST' must be 0. Any non-zero value"
  echo "    means the real capacity is lower than assumed — re-run 'format'"
  echo "    with a smaller --size."
  rm -f "$mnt"/*.h2w 2>/dev/null || true
}

cmd_auto() {
  cmd_probe || return 1
  [ "$REAL_BYTES" -ge "$ANNOUNCED" ] && { ok "Drive is genuine, nothing to fix."; return 0; }
  echo
  read -r -p "  Reformat now to the real size? [y/N] " reply
  case "$reply" in y|Y|yes|YES) ;; *) { info "Stopping here."; return 0; } ;; esac
  cmd_format
}

usage() {
  cat <<EOF
${BOLD}$PROG v$VERSION${N} — detect fake-capacity USB drives and reclaim the real space

${BOLD}USAGE${N}
  $PROG list
  sudo $PROG probe  <device> [--yes]
  sudo $PROG format <device> [-t ext4|vfat] [-L LABEL] [-s SIZE] [--yes]
  sudo $PROG verify <mountpoint>
  sudo $PROG auto   <device>

${BOLD}DEVICE${N}
  Anything that identifies the disk:
    /dev/sdb                              (changes on replug — avoid)
    /dev/disk/by-id/usb-SSD_SSD-0:0       (stable — preferred)
    SSD_SSD                               (model or serial fragment)

${BOLD}COMMANDS${N}
  list     Show all disks with their stable by-id paths.
  probe    Measure the real capacity. DESTRUCTIVE (writes test markers).
  format   Create a filesystem capped at the measured real size.
  verify   Fill and read back the mounted volume with f3 (slow, thorough).
  auto     probe, then offer to format.

${BOLD}OPTIONS${N}
  -t, --type    ext4 (default) or vfat. exfat/ntfs need a partition table
                and generally cannot be used on these devices.
  -L, --label   Volume label.
  -s, --size    Skip the probe and force a size (56G, 57000M, ...).
  --yes         Skip the typed confirmation. Dangerous — scripting only.

${BOLD}TYPICAL SESSION${N}
  $PROG list
  sudo $PROG auto /dev/disk/by-id/usb-SSD_SSD-0:0
  sudo mount /dev/disk/by-id/usb-SSD_SSD-0:0 /mnt/usb
  sudo $PROG verify /mnt/usb

EOF
}

# =========================================================== dispatch =======

need_tools
command -v bc >/dev/null 2>&1 || die "Missing tool: bc. Run: sudo dnf install bc"

CMD="${1:-}"; shift || true

# pull out --yes wherever it appears
ARGS=()
for a in "$@"; do
  if [ "$a" = "--yes" ] || [ "$a" = "-y" ]; then ASSUME_YES=1; else ARGS+=("$a"); fi
done
set -- "${ARGS[@]+"${ARGS[@]}"}"

case "$CMD" in
  list)   cmd_list ;;
  probe)  [ $# -ge 1 ] || die "Usage: $PROG probe <device>"
          resolve_device "$1"; shift; cmd_probe ;;
  format) [ $# -ge 1 ] || die "Usage: $PROG format <device> [options]"
          resolve_device "$1"; shift; cmd_format "$@" ;;
  verify) cmd_verify "${1:-}" ;;
  auto)   [ $# -ge 1 ] || die "Usage: $PROG auto <device>"
          resolve_device "$1"; shift; cmd_auto ;;
  -h|--help|help|"") usage ;;
  *) die "Unknown command '$CMD'. Run '$PROG --help'." ;;
esac
