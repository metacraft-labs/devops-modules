# memory-protection textfile exporter (Fleet-OOM-Policy OOM-AREQ7).
#
# One short pass per timer tick: read a fixed set of cgroup v2 files, /proc/vmstat
# and /proc/pressure/memory, count new systemd-oomd / guard kill lines in the
# journal since the last pass, and atomically replace one .prom file in the
# node-exporter textfile directory. No daemon, no network, no language runtime
# beyond bash + coreutils + gawk + journalctl.
#
# Usage: memory-protection-exporter <out.prom> <state-dir>
# Environment:
#   MP_CGROUP_ROOT   cgroup2 mount (default /sys/fs/cgroup; tests point it elsewhere)
#   MP_CGROUP_GLOBS  newline-separated globs relative to MP_CGROUP_ROOT
#   MP_KILL_SOURCES  newline-separated "name|unit|extended-regex" journal counters
#   MP_VMSTAT        path to vmstat (default /proc/vmstat)
#   MP_PRESSURE      path to the host memory PSI file (default /proc/pressure/memory)
#   MP_JOURNAL_DIR   fixture tests: read <dir>/<unit> instead of the journal
set -euo pipefail

out=${1:?usage: memory-protection-exporter <out.prom> <state-dir>}
state=${2:?usage: memory-protection-exporter <out.prom> <state-dir>}
root=${MP_CGROUP_ROOT:-/sys/fs/cgroup}
vmstat=${MP_VMSTAT:-/proc/vmstat}
pressure=${MP_PRESSURE:-/proc/pressure/memory}
start=$(date +%s.%N)

mkdir -p "$state" "$(dirname "$out")"
tmp=$(mktemp "$out.XXXXXX.tmp")
trap 'rm -f "$tmp"' EXIT

# Labels for a cgroup path relative to the root: cgroup, slice (the unit name
# without its suffix) and uid (the owning user manager, if any).
labels() {
  local rel=$1 base uid=""
  base=${rel##*/}
  base=${base%.slice}
  base=${base%.service}
  base=${base%.scope}
  case $base in lxc.payload.*) base=lxc.payload ;; esac
  if [[ $rel =~ user@([0-9]+)\.service ]]; then uid=${BASH_REMATCH[1]}; fi
  local e=${rel//\\/\\\\} b=${base//\\/\\\\}
  e=${e//\"/\\\"} b=${b//\"/\\\"}
  L="cgroup=\"$e\",slice=\"$b\",uid=\"$uid\""
}

# First line of a cgroup file into $REPLY, without forking; "max" becomes +Inf.
val() { REPLY=; [ -r "$1" ] && read -r REPLY < "$1" 2>/dev/null; [ "$REPLY" = max ] && REPLY=+Inf; [ -n "$REPLY" ]; }

{
  echo '# HELP memory_protection_cgroup_memory_bytes cgroup memory.current / memory.swap.current.'
  echo '# TYPE memory_protection_cgroup_memory_bytes gauge'
  echo '# HELP memory_protection_cgroup_limit_bytes cgroup memory.{min,low,high,max,swap.max} (+Inf = unlimited).'
  echo '# TYPE memory_protection_cgroup_limit_bytes gauge'
  echo '# HELP memory_protection_cgroup_events_total cgroup memory.events counters (hierarchical).'
  echo '# TYPE memory_protection_cgroup_events_total counter'
  echo '# HELP memory_protection_cgroup_pressure_seconds_total cgroup memory.pressure total stall time.'
  echo '# TYPE memory_protection_cgroup_pressure_seconds_total counter'
  echo '# HELP memory_protection_cgroup_pressure_avg10_ratio cgroup memory.pressure avg10 (0..1).'
  echo '# TYPE memory_protection_cgroup_pressure_avg10_ratio gauge'
  echo '# HELP memory_protection_cgroup_stat cgroup memory.stat fields (bytes or event counts).'
  echo '# TYPE memory_protection_cgroup_stat untyped'

  declare -A seen=()
  while IFS= read -r glob; do
    [ -n "$glob" ] || continue
    for dir in "$root"/$glob; do
      [ -f "$dir/memory.current" ] || continue
      rel=${dir#"$root"/}
      [ -z "${seen[$rel]:-}" ] || continue
      seen[$rel]=1
      labels "$rel"; l=$L
      val "$dir/memory.current" && echo "memory_protection_cgroup_memory_bytes{$l,kind=\"ram\"} $REPLY"
      val "$dir/memory.swap.current" && echo "memory_protection_cgroup_memory_bytes{$l,kind=\"swap\"} $REPLY"
      for k in min low high max swap.max; do
        val "$dir/memory.$k" && echo "memory_protection_cgroup_limit_bytes{$l,kind=\"${k/./_}\"} $REPLY"
      done
      # One awk for the three multi-line files.
      awk -v l="$l" '
        FILENAME ~ /memory\.events$/ { printf "memory_protection_cgroup_events_total{%s,event=\"%s\"} %s\n", l, $1, $2; next }
        FILENAME ~ /memory\.pressure$/ {
          for (i = 2; i <= NF; i++) { split($i, kv, "=")
            if (kv[1] == "avg10") printf "memory_protection_cgroup_pressure_avg10_ratio{%s,kind=\"%s\"} %.4f\n", l, $1, kv[2] / 100
            if (kv[1] == "total") printf "memory_protection_cgroup_pressure_seconds_total{%s,kind=\"%s\"} %.6f\n", l, $1, kv[2] / 1e6 }
          next }
        $1 ~ /^(anon|file|shmem|pgscan|pgsteal|pgmajfault|workingset_refault_anon|workingset_refault_file)$/ {
          printf "memory_protection_cgroup_stat{%s,field=\"%s\"} %s\n", l, $1, $2 }' \
        "$dir/memory.events" "$dir/memory.pressure" "$dir/memory.stat" 2>/dev/null || true
    done
  done <<< "${MP_CGROUP_GLOBS:-}"

  echo '# HELP memory_protection_vmstat_total /proc/vmstat reclaim and OOM counters (direct reclaim, kswapd, allocstall, major faults, kernel OOM kills).'
  echo '# TYPE memory_protection_vmstat_total counter'
  awk '$1 ~ /^(pgscan_direct|pgsteal_direct|pgscan_kswapd|pgsteal_kswapd|pgscan_khugepaged|pgsteal_khugepaged|allocstall_.*|pgmajfault|oom_kill|pswpin|pswpout|compact_stall)$/ {
         printf "memory_protection_vmstat_total{counter=\"%s\"} %s\n", $1, $2 }' "$vmstat"

  if [ -r "$pressure" ]; then
    echo '# HELP memory_protection_host_pressure_seconds_total host memory PSI total stall time.'
    echo '# TYPE memory_protection_host_pressure_seconds_total counter'
    awk '{ for (i = 2; i <= NF; i++) { split($i, kv, "=");
             if (kv[1] == "total") printf "memory_protection_host_pressure_seconds_total{kind=\"%s\"} %.6f\n", $1, kv[2] / 1e6 } }' "$pressure"
  fi
} > "$tmp"

# --- kill counters from the journal (per boot; reset when the boot id changes) ---
counts=$state/kill-counts
boot=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null || echo unknown)
if [ "$(cat "$state/boot-id" 2>/dev/null)" != "$boot" ]; then
  : > "$counts"
  rm -f "$state"/cursor-*
  echo "$boot" > "$state/boot-id"
fi
touch "$counts"

# New journal lines of one unit since the last pass (per-boot cursor file).
jread() {
  if [ -n "${MP_JOURNAL_DIR:-}" ]; then
    cat "$MP_JOURNAL_DIR/$1" 2>/dev/null || true
  else
    journalctl -b -q -o cat --no-pager -u "$1" --cursor-file="$state/$2" 2>/dev/null || true
  fi
}

{
  # systemd-oomd, one line per kill:
  #   systemd >= 258: "Marked /<victim> for killing due to memory pressure for /<monitored> being 84.88% > 60.00% ..."
  #                   "Marked /<victim> for killing due to swap used (...) / total (...) being more than 90.00%"
  #   older:          "Killed /sys/fs/cgroup/<victim> due to memory pressure for /sys/fs/cgroup/<monitored> being ..."
  # Paths are normalised relative to the cgroup root.
  jread systemd-oomd.service cursor-oomd \
    | awk '/^(Marked [^ ]+ for killing|Killed [^ ]+) due to / {
        reason = ($0 ~ / due to memory pressure /) ? "memory_pressure" : (($0 ~ / due to swap /) ? "swap" : "other")
        mon = ""
        if (match($0, / for \/[^ ]+ being/)) mon = substr($0, RSTART + 5, RLENGTH - 11)
        if (mon == "") { mon = $2; n = split(mon, p, "/"); mon = substr(mon, 1, length(mon) - length(p[n]) - 1) }
        sub(/^\/sys\/fs\/cgroup/, "", mon); sub(/^\//, "", mon)
        print "oomd|" reason "|" mon }' >> "$counts.new" || true

  while IFS='|' read -r name unit regex; do
    [ -n "$name" ] || continue
    jread "$unit" "cursor-src-$name" \
      | grep -E -- "$regex" | sed "s/.*/src|$name|/" >> "$counts.new" || true
  done <<< "${MP_KILL_SOURCES:-}"
}

if [ -s "$counts.new" ]; then cat "$counts.new" >> "$counts"; fi
rm -f "$counts.new"

{
  echo '# HELP memory_protection_oomd_kills_total systemd-oomd kills this boot, by monitored cgroup and reason.'
  echo '# TYPE memory_protection_oomd_kills_total counter'
  echo '# HELP memory_protection_guard_kills_total kills logged by other host arbiters (e.g. runner-memory-guard) this boot.'
  echo '# TYPE memory_protection_guard_kills_total counter'
  awk -F'|' '
    function esc(s) { gsub(/\\/, "\\\\", s); gsub(/"/, "\\\"", s); return s }
    $1 == "oomd" { o[$3 "|" $2]++ }
    $1 == "src"  { s[$2]++ }
    END {
      for (k in o) { split(k, p, "|"); mon = p[1]; uid = ""
        if (match(mon, /user@[0-9]+\.service/)) uid = substr(mon, RSTART + 5, RLENGTH - 13)
        base = mon; sub(/.*\//, "", base); sub(/\.(slice|service|scope)$/, "", base)
        printf "memory_protection_oomd_kills_total{monitored=\"%s\",slice=\"%s\",uid=\"%s\",reason=\"%s\"} %d\n", esc(mon), esc(base), uid, p[2], o[k] }
      for (k in s) printf "memory_protection_guard_kills_total{source=\"%s\"} %d\n", esc(k), s[k]
    }' "$counts"
  while IFS='|' read -r name _; do
    [ -n "$name" ] || continue
    grep -q "^src|$name|" "$counts" || echo "memory_protection_guard_kills_total{source=\"$name\"} 0"
  done <<< "${MP_KILL_SOURCES:-}"

  end=$(date +%s.%N)
  echo '# HELP memory_protection_exporter_last_run_timestamp_seconds when this file was written.'
  echo '# TYPE memory_protection_exporter_last_run_timestamp_seconds gauge'
  echo "memory_protection_exporter_last_run_timestamp_seconds ${end%.*}"
  echo '# HELP memory_protection_exporter_duration_seconds how long the pass took.'
  echo '# TYPE memory_protection_exporter_duration_seconds gauge'
  awk -v a="$start" -v b="$end" 'BEGIN { printf "memory_protection_exporter_duration_seconds %.3f\n", b - a }'
} >> "$tmp"

chmod 0644 "$tmp"
mv -f "$tmp" "$out"
trap - EXIT
