#!/usr/bin/env bash
# A codemode runtime that follows a script, for Pea.Codemode.ClientTest.
#
#   fake_runtime.sh <log> <action>...
#
# Each request line is appended to <log>. Each action answers one request:
#
#   exit:<n>   exits with status n without answering
#   die:<n>    exits with status n before reading the next request
#   hang       answers nothing and never exits
#   <line>     writes <line> as the response
#
# Once the actions run out, the codemode runtime reads until stdin closes and
# exits 0.

log=$1
shift

for action in "$@"; do
  case $action in
    die:*) exit "${action#die:}" ;;
  esac

  IFS= read -r request || exit 0
  printf '%s\n' "$request" >>"$log"

  case $action in
    exit:*) exit "${action#exit:}" ;;
    hang) exec sleep 3600 ;;
    *) printf '%s\n' "$action" ;;
  esac
done

while IFS= read -r request; do
  printf '%s\n' "$request" >>"$log"
done
