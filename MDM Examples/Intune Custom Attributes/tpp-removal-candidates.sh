#!/bin/bash
#
# Intune Custom Attribute (macOS) — Third Party Patcher
#   Attribute name : TPP - Removal Candidates
#   Data type      : Integer
#
# Number of app copies the removal pass found and would remove or is still trying
# to remove (RemovalLabels). In report mode these are the apps remove mode would
# take off this Mac. See `patcherreport removals` for details.
#

patcherreport="/usr/local/bin/tpp/patcherreport"
[[ -x "$patcherreport" ]] || { echo ""; exit 0; }

value=$("$patcherreport" get candidateCount --from removals 2>/dev/null)
failed=$("$patcherreport" get failedCount --from removals 2>/dev/null)
skipped=$("$patcherreport" get skippedCount --from removals 2>/dev/null)

echo "$(( ${value:-0} + ${failed:-0} + ${skipped:-0} ))"
