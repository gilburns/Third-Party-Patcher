#!/bin/bash
#
# Jamf Pro Extension Attribute — Third Party Patcher
#   Display name : TPP - Disk Space Status
#   Data type    : String
#   Input type   : Script
#
# Whether low disk space is holding back updates that are waiting on this Mac,
# one of:
#   OK                            Nothing held back by disk space
#   Updates Too Big               Some updates don't fit in the space left; the rest go ahead
#   Downloads Paused              Below DiskMinimumFreeGBStage with updates to download
#   Installs Paused               Below DiskMinimumFreeGBApply with updates downloaded
#   Downloads and Installs Paused Both
# Blank if the tool is not installed. See `patcherreport summary` for details.
#

patcherreport="/usr/local/bin/tpp/patcherreport"
[[ -x "$patcherreport" ]] || { echo "<result></result>"; exit 0; }

downloads=$("$patcherreport" get disk.downloadsPaused 2>/dev/null)
installs=$("$patcherreport" get disk.installsPaused 2>/dev/null)
held=$("$patcherreport" get diskHeldLabels 2>/dev/null)

if [[ "$downloads" == "true" && "$installs" == "true" ]]; then
    value="Downloads and Installs Paused"
elif [[ "$installs" == "true" ]]; then
    value="Installs Paused"
elif [[ "$downloads" == "true" ]]; then
    value="Downloads Paused"
elif [[ -n "$held" ]]; then
    value="Updates Too Big"
else
    value="OK"
fi

echo "<result>${value}</result>"
