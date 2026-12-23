#!/usr/bin/env bash
# Burn-in test for used SAS disks. Run as root, inside tmux.
#   ./disk-burnin.sh check  sdf [sdg ...]   # SMART report only (non-destructive)
#   ./disk-burnin.sh single sdf [sdg ...]   # DESTRUCTIVE: 1 random write+verify pass
#   ./disk-burnin.sh full   sdf [sdg ...]   # DESTRUCTIVE: 4 pattern write+verify passes
#
#   ./disk-burnin.sh test-notify            # send a test alert and exit
#
# Optional flags (after the disks):
#   --notify-all   also send an alert after each step, for each disk (needs NTFY_URL)
#   --passive      don't ask for ERASE (safety checks still apply)
#   --force        wipe old partitions/signatures first (in-use disks are still refused)
#
# Alerts: set the ntfy address in ~/.bashrc of the user running this script (root), then
# open a new shell. It must be exported, and plain "sudo" drops it (use a root shell):
#   export NTFY_URL="https://ntfy.sh/<your-topic>"
#
# Results: ~/disk-test-results/<date first run>/
#   quick-check, short-test, write-test-<mode>, long-test, final-comparison, combined-results
# Later runs append to the same folder. NEW=1 starts a folder dated today.
#
# Exit codes: 0 all disks PASS | 1 not started (usage, missing tool, safety check)
#             2 at least one FAIL | 3 at least one REVIEW, no FAIL | 130 interrupted
set -u

usage() { echo "Usage: $0 check|single|full disk [disk ...] [--notify-all] [--passive] [--force]  |  $0 test-notify"; exit 1; }
NTFY_URL=${NTFY_URL:-}

need_ntfy() { # reason
  [ -n "$NTFY_URL" ] && return
  echo "NTFY_URL is not set, but $1 needs it. Add this to ~/.bashrc, then open a new shell:"
  echo '  export NTFY_URL="https://ntfy.sh/<your-topic>"'
  exit 1
}

notify() { # title priority tags message
  [ -n "$NTFY_URL" ] || return 0
  curl -fsS --max-time 20 --retry 3 -H "Title: $1" -H "Priority: $2" -H "Tags: $3" -d "$4" "$NTFY_URL" >/dev/null
}

MODE=${1:-}
if [ "$MODE" = test-notify ]; then
  need_ntfy test-notify
  command -v curl >/dev/null || { echo "Missing curl. Run: apt install curl"; exit 1; }
  if notify "Disk test: test alert" default bell "Test notification from $(hostname) at $(date '+%F %T')"; then
    echo "Test alert sent"; exit 0
  fi
  echo "Failed to send test alert"; exit 1
fi
case "$MODE" in check|single|full) shift;; *) usage;; esac
NOTIFY_ALL=0 PASSIVE=0 FORCE=0
ARGS=()
for arg in "$@"; do
  case $arg in
    --notify-all) NOTIFY_ALL=1;;
    --passive) PASSIVE=1;;
    --force) FORCE=1;;
    -*) echo "Unknown option: $arg"; usage;;
    *) ARGS+=("$arg");;
  esac
done
[ ${#ARGS[@]} -gt 0 ] || usage
[ "$NOTIFY_ALL" = 1 ] && need_ntfy --notify-all
[ -n "$NTFY_URL" ] || echo "WARNING: NTFY_URL is not set, so no alerts will be sent"
set -- "${ARGS[@]}"
POLL=${POLL:-600}

[ "$(id -u)" -eq 0 ] || { echo "Run as root"; exit 1; }
for c in smartctl badblocks jq lsblk wipefs sg_readcap flock curl; do
  command -v "$c" >/dev/null || { echo "Missing $c. Run: apt install smartmontools sg3-utils jq e2fsprogs tmux curl"; exit 1; }
done

BASE=${BASE:-$HOME/disk-test-results}
mkdir -p "$BASE" || exit 1
[ "${NEW:-0}" = 1 ] && rm -f "$BASE/.first-run"
[ -s "$BASE/.first-run" ] || date +%Y-%m-%d > "$BASE/.first-run"
OUT=$BASE/$(cat "$BASE/.first-run")
RAW=$OUT/.raw/$(date +%Y%m%d-%H%M%S)-$$
mkdir -p "$RAW" || exit 1

abort() { # message
  echo "ABORT: $1"
  [ "$NOTIFY_ALL" = 1 ] && notify "ABORTED: $(hostname)" urgent rotating_light "$1. No disks were tested."
  exit 1
}

# True if a VM or container config mentions the disk under any of its names
in_guest_config() { # device serial wwn
  local dirs=() dir part parts link links names=("$2") rc
  for dir in /etc/pve/qemu-server /etc/pve/lxc; do [ -d "$dir" ] && dirs+=("$dir"); done
  [ ${#dirs[@]} -gt 0 ] || return 1
  # by-id links write the WWN both as wwn-0x5000... and scsi-35000..., so drop the 0x
  [ -n "$3" ] && names+=("${3#0x}")
  # every /dev/disk/by-* link to the disk or its partitions
  parts=$(lsblk -nrpo NAME "$1") || abort "could not list partitions on $1"
  for part in $parts; do
    links=$(find -L /dev/disk -samefile "$part" 2>/dev/null)
    while IFS= read -r link; do [ -n "$link" ] && names+=("$link"); done <<< "$links"
  done
  grep -rqiF -f <(printf '%s\n' "${names[@]}") "${dirs[@]}"; rc=$?
  [ $rc -eq 1 ] && { grep -rqE "$1([^a-z]|$)" "${dirs[@]}"; rc=$?; }
  [ $rc -le 1 ] || abort "could not read the VM and container configs"
  return $rc
}

# Abort if a disk looks like it's in use. A check that can't run also aborts.
check_unused() { # device name serial wwn
  local d=$1 name=$2 out h
  # in use: mounted, swap, LVM/RAID/dm on top, or part of an LVM volume group
  out=$(lsblk -nro MOUNTPOINT "$d") || abort "could not check mounts on $d"
  [ -z "$(tr -d '[:space:]' <<< "$out")" ] || abort "$d is mounted or used as swap"
  out=$(lsblk -nro TYPE "$d") && [ -n "$out" ] || abort "could not check what is using $d"
  grep -qvxE 'disk|part' <<< "$out" && abort "$d has active LVM, RAID or mapped devices"
  [ -d "/sys/block/$name/holders" ] || abort "could not check what is holding $d"
  for h in "/sys/block/$name/holders"/* "/sys/block/$name/$name"*/holders/*; do
    { [ -e "$h" ] || [ -L "$h" ]; } && abort "$d is held by another device"
  done
  if command -v pvs >/dev/null; then
    out=$(pvs --noheadings -o pv_name,vg_name 2>/dev/null) || abort "could not check LVM (run: pvs)"
    awk -v d="$d" '$1 ~ "^"d"[0-9]*$" && $2 != "" {f=1} END {exit !f}' <<< "$out" && abort "$d belongs to an LVM volume group"
  fi
  # no pool can be imported unless the ZFS module is loaded
  if [ -d /sys/module/zfs ]; then
    out=$(zpool status -LP 2>/dev/null) || abort "could not check ZFS pools (run: zpool status)"
    grep -qE "$d([0-9]|[[:space:]]|$)" <<< "$out" && abort "$d is in a ZFS pool"
  fi
  in_guest_config "$d" "$3" "$4" && abort "$d is referenced by a VM or container config"
  if [ "$FORCE" != 1 ]; then
    out=$(lsblk -nro NAME "$d") || abort "could not list partitions on $d"
    [ "$(wc -l <<< "$out")" -eq 1 ] || abort "$d has partitions (use --force to wipe)"
    out=$(wipefs -n "$d") || abort "could not check signatures on $d"
    [ -z "$out" ] || abort "$d has an existing signature (see: wipefs -n $d, or use --force)"
  fi
}

declare -A DEV NAME
DISKS=()
for arg in "$@"; do
  # Resolve links such as /dev/disk/by-id/... so every check sees the kernel name
  d=$(readlink -f "/dev/${arg#/dev/}") || abort "$arg was not found"
  name=${d#/dev/}
  [ "$(lsblk -dno TYPE "$d" 2>/dev/null)" = disk ] || abort "$arg is not a whole disk"
  s=$(lsblk -dno SERIAL "$d" | tr -d ' ')
  [ -n "$s" ] || abort "$d has no serial number"
  [ -z "${DEV[$s]:-}" ] || abort "$d was listed twice"
  wwn=$(lsblk -dno WWN "$d" | tr -d ' ')
  path=/dev/disk/by-id/wwn-$wwn
  [ -e "$path" ] || path=$d

  # Lock before anything is wiped. Child processes inherit the lock, so it is held
  # until the last of them has exited.
  fd=$((20 + ${#DISKS[@]}))
  eval "exec $fd> \"/run/lock/disk-burnin-\$s.lock\"" || abort "could not create a lock for $d"
  flock -n "$fd" || abort "$d is already being tested by another run"

  [ "$MODE" = check ] || check_unused "$d" "$name" "$s" "$wwn"
  DEV[$s]=$path
  NAME[$s]=$name
  DISKS+=("$s")
done

snapshot() { # serial label
  smartctl -x "${DEV[$1]}" > "$RAW/$1-$2.txt"
  smartctl -j -x "${DEV[$1]}" > "$RAW/$1-$2.json"
}
val() { jq -r "$3 // \"n/a\"" "$RAW/$1-$2.json"; }
health()  { jq -r '.smart_status.passed | tostring' "$RAW/$1-$2.json"; }
defects() { val "$1" "$2" '.scsi_grown_defect_list'; }
pending() { val "$1" "$2" '.scsi_pending_defects.count'; }
uncorr()  { val "$1" "$2" '[.scsi_error_counter_log[]?.total_uncorrected_errors] | if length>0 then add else null end'; }

summary() { # serial label
  echo "healthy=$(health "$1" "$2") hours=$(val "$1" "$2" '.power_on_time.hours') temp=$(val "$1" "$2" '.temperature.current')C"
  echo "grown_defects=$(defects "$1" "$2") pending=$(pending "$1" "$2") uncorrected=$(uncorr "$1" "$2")"
  sg_readcap -l "${DEV[$1]}" | grep -E 'prot_en|Logical block length' | sed 's/^ */  /'
}

# Append stdin to the named results file, and keep a copy for the combined report
publish() { # serial test-name
  local section=$RAW/$1.section
  { echo "===== $2 | serial $1 | ${DEV[$1]} | $(date '+%F %T') ====="; cat; echo; } > "$section"
  cat "$section" >> "$RAW/$1.combined"
  flock "$OUT/.lock" sh -c 'cat "$1" >> "$2"' _ "$section" "$OUT/$2"
  # final-comparison is covered by the end-of-disk alert
  if [ "$NOTIFY_ALL" = 1 ] && [ "$MODE" != check ] && [ "$2" != final-comparison ]; then
    step_notify "$1" "$2" "$section"
  fi
}

step_notify() { # serial step section-file
  local result priority=default tag=hourglass_flowing_sand
  result=$(grep -m1 '^Result:' "$3"); result=${result#Result: }
  result=${result:-DONE}
  case $result in FAIL*) priority=high tag=warning;; esac
  notify "${NAME[$1]}: $2 $result" "$priority" "$tag" "Host: $(hostname)
Disk: /dev/${NAME[$1]}  serial $1
Step: $2
Result: $result" || echo "$1: notification failed"
}

quickcheck() { # serial
  snapshot "$1" before
  { summary "$1" before; echo; cat "$RAW/$1-before.txt"; } | publish "$1" quick-check
}

# Sets WHY to the reason if it fails
selftest() { # serial short|long
  local d=${DEV[$1]} log="" before result=FAIL poll=$POLL limit=3600 start secs misses=0
  WHY=""
  [ "$2" = short ] && [ "$poll" -gt 60 ] && poll=60
  before=$(smartctl -l selftest "$d" | grep '^#')
  if smartctl -t "$2" "$d" > "$RAW/$1-$2.log"; then
    start=$SECONDS
    if [ "$2" = long ]; then
      # three times the drive's own estimate plus an hour, or 48h if it gives none
      secs=$(smartctl -l selftest "$d" | sed -nE 's/^Long \(extended\) Self-test duration: ([0-9]+) seconds.*/\1/p')
      limit=$((${secs:-56400} * 3 + 3600))
    fi
    sleep 30
    while :; do
      log=$(smartctl -l selftest "$d")
      if grep -qi 'in progress' <<< "$log"; then
        misses=0
      elif grep -qE '^# *1 ' <<< "$log"; then
        break
      else
        # no usable answer: retry, since one failed read doesn't mean the test ended
        misses=$((misses + 1))
        [ $misses -ge 5 ] && { WHY=no-status-from-drive; break; }
      fi
      if [ $((SECONDS - start)) -ge $limit ]; then
        WHY=timed-out
        smartctl -X "$d" > /dev/null
        break
      fi
      sleep "$poll"
    done
    echo "$log" >> "$RAW/$1-$2.log"
    if [ -z "$WHY" ]; then
      if [ "$(grep '^#' <<< "$log")" = "$before" ]; then
        WHY=not-recorded   # the newest entry is from an earlier test
      # the segment column is "-" on some drives and a number on others
      elif grep -qE "^# *1 +Background $2 +Completed +(-|[0-9]+) +[0-9]+ +- " <<< "$log"; then
        result=PASS
      else
        WHY=drive-reported-failure
      fi
    fi
  else
    WHY=could-not-start
  fi
  { echo "Result: $result${WHY:+ $WHY}"; cat "$RAW/$1-$2.log"; } | publish "$1" "$2-test"
  [ $result = PASS ]
}

writetest() { # serial
  local s=$1 log=$RAW/$1-badblocks.log bad=$RAW/$1.badblocks args=() result=PASS why=""
  [ "$MODE" = single ] && args=(-t random)
  badblocks -wsv -b 4096 -c 1024 "${args[@]}" -o "$bad" "${DEV[$s]}" 2> "$log" || why+=" badblocks-aborted"
  [ -s "$bad" ] && why+=" bad-blocks"
  grep -q 'Pass completed, 0 bad blocks found. (0/0/0 errors)' "$log" || why+=" badblocks-errors"
  [ -n "$why" ] && result=FAIL
  {
    echo "Result: $result$why"
    # drop the backspace-driven progress counter
    tr '\b\r' '\n\n' < "$log" | grep -vE '^[[:space:]]*$|% done' 
    [ -s "$bad" ] && { echo "Bad block numbers:"; cat "$bad"; }
  } | publish "$s" "write-test-$MODE"
  [ $result = PASS ]
}

burn() { # serial
  local s=$1 fails="" warns=""

  echo "$s: short self-test"
  if selftest "$s" short; then
    echo "$s: write/verify started"
    writetest "$s" || fails+=" write-test"
    echo "$s: long self-test"
    selftest "$s" long || fails+=" long-test:$WHY"
  else
    fails+=" short-test:$WHY(write-and-long-tests-skipped)"
  fi

  snapshot "$s" after
  [ "$(health "$s" after)" = true ] || fails+=" smart-health"
  local u g0 g1 p t
  u=$(uncorr "$s" after); g0=$(defects "$s" before); g1=$(defects "$s" after)
  p=$(pending "$s" after); t=$(val "$s" after '.temperature.current')
  case $u in 0) ;; n/a) warns+=" uncorrected-unreadable";; *) fails+=" uncorrected=$u";; esac
  case $p in 0|n/a) ;; *) fails+=" pending=$p";; esac
  if [ "$g0" = n/a ] || [ "$g1" = n/a ]; then warns+=" defects-unreadable"
  elif [ "$g1" -gt "$g0" ]; then fails+=" defects-grew:$g0->$g1"
  elif [ "$g1" -gt 0 ]; then warns+=" defects=$g1"
  fi
  [ "$t" != n/a ] && [ "$t" -ge 55 ] && warns+=" temp=${t}C"

  local verdict=PASS
  [ -n "$warns" ] && verdict=REVIEW
  [ -n "$fails" ] && verdict=FAIL
  {
    echo "Verdict: $verdict$fails$warns"
    echo "-- before"; summary "$s" before
    echo "-- after";  summary "$s" after
    echo; cat "$RAW/$s-after.txt"
  } | publish "$s" final-comparison
  echo "$s $verdict$fails$warns" > "$RAW/$s.result"
}

report() { # serial
  local s=$1 line verdict detail="" u p g stage=after priority=default tag=white_check_mark
  if [ "$MODE" = check ]; then
    stage=before verdict=PASS
    u=$(uncorr "$s" before); p=$(pending "$s" before); g=$(defects "$s" before)
    { [ "$g" = 0 ] && [ "$u" = 0 ]; } || verdict=REVIEW
    case $u in 0|n/a) ;; *) verdict=FAIL;; esac
    case $p in 0|n/a) ;; *) verdict=FAIL;; esac
    [ "$(health "$s" before)" = true ] || verdict=FAIL
    detail="SMART check only, no surface test"
    echo "$s $verdict" > "$RAW/$s.result"
  else
    line=$(cat "$RAW/$s.result" 2>/dev/null)
    read -r _ verdict detail <<< "$line"
    verdict=${verdict:-FAIL}
    [ -n "$line" ] || detail="no result recorded"
  fi
  case $verdict in
    REVIEW) priority=high tag=warning;;
    FAIL) priority=urgent tag=rotating_light;;
  esac
  notify "$verdict: ${NAME[$s]} ($MODE)" "$priority" "$tag" "Host: $(hostname)
Disk: /dev/${NAME[$s]}  serial $s
Result: $verdict ${detail}
$(summary "$s" $stage 2>/dev/null | head -n 2)
Run time: $((SECONDS / 3600))h $((SECONDS % 3600 / 60))m
Reports: $OUT" || echo "$s: notification failed (results are still saved)"
}

run_disk() { # serial
  quickcheck "$1"
  if [ "$MODE" = check ]; then
    echo "$1 (${DEV[$1]})"; summary "$1" before | sed 's/^/  /'
  else
    burn "$1"
  fi
  report "$1"
}

save_combined() { # finished|interrupted
  {
    echo "########## $MODE run $1 $(date '+%F %T') ##########"
    [ "$MODE" = check ] || { echo "SUMMARY"; cat "$RAW"/*.result 2>/dev/null; echo; }
    for s in "${DISKS[@]}"; do cat "$RAW/$s.combined" 2>/dev/null; done
  } >> "$OUT/combined-results"
}

# Stop the workers, cancel self-tests still running inside the drives, and say so
PIDS=()
interrupted() {
  trap '' INT TERM HUP
  local pid s stopped=""
  echo "Interrupted: stopping tests"
  if [ ${#PIDS[@]} -gt 0 ]; then
    # each worker leads its own process group, which includes its badblocks
    for pid in "${PIDS[@]}"; do kill -TERM -- "-$pid" 2>/dev/null; done
    sleep 3
    for pid in "${PIDS[@]}"; do kill -KILL -- "-$pid" 2>/dev/null; done
  fi
  for s in "${DISKS[@]}"; do
    [ -s "$RAW/$s.result" ] && continue
    [ "$MODE" != check ] && [ ${#PIDS[@]} -gt 0 ] && smartctl -X "${DEV[$s]}" > /dev/null
    echo "$s FAIL interrupted" > "$RAW/$s.result"
    stopped+=" ${NAME[$s]}"
  done
  save_combined interrupted
  [ "$MODE" = check ] || notify "INTERRUPTED: $(hostname)" urgent rotating_light "The $MODE run was stopped before it finished.
Unfinished disks:${stopped:- none}
Reports: $OUT"
  echo "Unfinished disks:${stopped:- none}"
  exit 130
}

if [ "$MODE" != check ]; then
  echo "ALL DATA on these disks will be destroyed:"
  for s in "${DISKS[@]}"; do echo "  ${DEV[$s]}  serial $s"; done
  if [ "$PASSIVE" = 1 ]; then
    echo "Passive mode: continuing without confirmation"
  else
    read -rp "Type ERASE to continue: " answer
    [ "$answer" = ERASE ] || { echo "Cancelled"; exit 1; }
  fi
  trap interrupted INT TERM HUP
  # only reached once every disk is locked and has passed the in-use checks
  if [ "$FORCE" = 1 ]; then
    for s in "${DISKS[@]}"; do
      d=/dev/${NAME[$s]}
      echo "$s: wiping old partitions and signatures on $d"
      for p in $(lsblk -nrpo NAME "$d" | tac); do wipefs -af "$p" >> "$RAW/$s-wipe.log" || abort "could not wipe $p"; done
      blockdev --rereadpt "$d"
      udevadm settle
      left=$(wipefs -n "$d") || abort "could not check $d after wiping"
      [ -z "$left" ] && [ "$(lsblk -nro NAME "$d" | wc -l)" -eq 1 ] || abort "$d still has partitions or signatures after wiping"
    done
  fi
  if [ "$NOTIFY_ALL" = 1 ]; then
    for s in "${DISKS[@]}"; do
      notify "${NAME[$s]}: safety-checks PASS" default hourglass_flowing_sand "Host: $(hostname)
Disk: /dev/${NAME[$s]}  serial $s
Starting $MODE test" || echo "$s: notification failed"
    done
  fi
fi

trap interrupted INT TERM HUP
set -m   # give each worker its own process group, so interrupted() can stop all of it
for s in "${DISKS[@]}"; do run_disk "$s" & PIDS+=($!); done
set +m
wait
trap - INT TERM HUP

# A worker that died without a verdict counts as a failure
status=0
for s in "${DISKS[@]}"; do
  if [ ! -s "$RAW/$s.result" ]; then
    echo "$s FAIL no-result" > "$RAW/$s.result"
    [ "$MODE" = check ] || report "$s"
  fi
  read -r _ verdict _ < "$RAW/$s.result"
  case $verdict in
    PASS) ;;
    REVIEW) [ $status -eq 0 ] && status=3;;
    *) status=2;;
  esac
done

save_combined finished
[ "$MODE" = check ] || { echo; echo "===== RESULTS ====="; cat "$RAW"/*.result; }
echo "Results in $OUT"
exit $status
