#!/bin/bash
#
# Jamf Pro Extension Attribute — Third Party Patcher
#   Display name : TPP - Removal Candidate Labels
#   Data type    : String
#   Input type   : Script
#
# Comma-separated list of RemovalLabels whose apps report mode would remove from
# this Mac. Blank when there are none (or RemovalMode is 'remove' and they're gone).
#

patcherreport="/usr/local/bin/tpp/patcherreport"
[[ -x "$patcherreport" ]] || { echo "<result></result>"; exit 0; }

value=$("$patcherreport" get candidateLabels --from removals 2>/dev/null \
        | paste -sd ',' - \
        | sed 's/,/, /g')

echo "<result>${value}</result>"
