#!/bin/sh
# RemoteHound_Enrol.sh — runs ON the axa VM (as root) through the managed run command
# that ../remotehound-enrol.sh creates; it is sent inline, not downloaded.
# Enrols this VM in RemoteHound with a provisioning code (RemoteHound
# docs/user/provisioning.md, Linux form).
#
# The code arrives as the environment variable RH_PROVISION_CODE: a managed run
# command passes Linux parameters as environment variables, and this one is a
# PROTECTED parameter (encrypted, never shown in the run command's view). printf is
# a shell builtin and `curl -H @-` reads the header from stdin, so the code is never
# on a command line or in a URL. It is never printed. Needs curl 7.55 or later.
#
# Exit status (from the RemoteHound script): 0 connected, 2 enrolled but not online
# within 60 s (its service keeps retrying), 1 any other failure.
set -u
: "${RH_SERVER:=https://rh.aspl.net}"
if [ -z "${RH_PROVISION_CODE:-}" ]; then
    echo "RemoteHound: RH_PROVISION_CODE is not set; nothing to do."
    exit 1
fi
# A refused code or failed download must not look like success: `sh -s` with empty
# input exits 0. With pipefail (bash, newer dash) the documented one-liner reports
# curl's failure; without it (dash 0.5.11 on Ubuntu 22.04) fetch first, then run.
if (set -o pipefail) 2>/dev/null; then
    set -o pipefail
    printf 'X-RemoteHound-Code: %s\n' "$RH_PROVISION_CODE" | curl -fsSL -H @- "$RH_SERVER/e" | sh -s -- --tasks=catalog
    rc=$?
elif rh_script="$(printf 'X-RemoteHound-Code: %s\n' "$RH_PROVISION_CODE" | curl -fsSL -H @- "$RH_SERVER/e")"; then
    printf '%s\n' "$rh_script" | sh -s -- --tasks=catalog
    rc=$?
else
    echo "RemoteHound: could not fetch the enrolment script from $RH_SERVER/e (code refused or server unreachable)."
    rc=1
fi
unset RH_PROVISION_CODE
echo "RemoteHound enrolment finished: exit $rc (0 connected, 2 enrolled but not online yet, 1 failed)."
exit $rc
