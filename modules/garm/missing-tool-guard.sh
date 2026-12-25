# Prepended to every shell script of the GARM module (see `missingToolGuard`
# in default.nix), and exercised by t_garm_scripts_list_their_tools.
#
# A command that is not on PATH makes bash return 127. Used as a condition
# (`if tool …`, `tool || …`, `! tool`), that reads as a plain "no", and the
# script carries on with a wrong answer: a missing awk once made the
# reconcile's failure ledger look empty. Bash calls command_not_found_handle
# instead of printing "command not found"
# (https://www.gnu.org/software/bash/manual/html_node/Command-Search-and-Execution.html).
# It runs in a separate execution environment, so it stops the script by
# signalling it:
#
# - USR1, which the script traps as `exit 127`, so its EXIT trap still runs
#   (the database backup removes its working copy there). A script with
#   other cleanup replaces this trap after the guard.
# - To the whole process group when the script leads it (a systemd service,
#   or a job of an interactive shell), so a loop body running in a pipeline
#   subshell stops too: a subshell resets the trap, and USR1's default action
#   ends it. When another program started the script inside its own group,
#   only the script is signalled, so the caller is never hit; a pipeline
#   subshell may then finish its current loop before the script stops. A
#   program the script pipes into (an operator's `| tee log`) is in the group
#   too and may stop before it copies this line; the journal still has it
#   under systemd.
trap 'exit 127' USR1
# shellcheck disable=SC2317,SC2329 # invoked by bash, not by the script
command_not_found_handle() {
  echo "<3>${0##*/}: required command '$1' is not on PATH; this is a packaging defect: add it to the script's runtimeInputs" >&2
  local stat pgrp
  # This handler's own process is in the group: let it reach `exit 127`.
  trap '' USR1
  read -r stat < "/proc/$$/stat" || stat=""
  # proc_pid_stat(5): after "(comm) " come state, ppid and pgrp. comm may
  # itself hold ") ", hence the longest match.
  stat="${stat##*) }"
  pgrp="${stat#* * }"
  pgrp="${pgrp%% *}"
  if [ "$pgrp" = "$$" ]; then
    kill -s USR1 -- "-$$"
  else
    kill -s USR1 "$$"
  fi
  exit 127
}
