#!/bin/bash
#
# Intune Custom Attribute (macOS) — Third Party Patcher
#   Attribute name : TPP - Removal Candidate Labels
#   Data type      : String
#
# Comma-separated list of RemovalLabels whose apps report mode would remove from
# this Mac. Blank when there are none (or RemovalMode is 'remove' and they're gone).
#

patcherreport="/usr/local/bin/tpp/patcherreport"
[[ -x "$patcherreport" ]] || { echo ""; exit 0; }

value=$("$patcherreport" get candidateLabels --from removals 2>/dev/null \
        | paste -sd ',' - \
        | sed 's/,/, /g')

echo "${value}"
