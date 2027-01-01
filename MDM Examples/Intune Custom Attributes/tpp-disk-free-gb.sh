#!/bin/bash
#
# Intune Custom Attribute (macOS) — Third Party Patcher
#   Attribute name : TPP - Disk Free (GB)
#   Data type      : Integer
#
# Free space on the startup volume in whole GB (decimal, rounded down), counted as
# Storage settings counts it, including purgeable space. Compare with
# DiskMinimumFreeGBStage / DiskMinimumFreeGBApply. Blank if the tool is not installed.
#

patcherreport="/usr/local/bin/tpp/patcherreport"
[[ -x "$patcherreport" ]] || { echo ""; exit 0; }

value=$("$patcherreport" get diskAvailableGB 2>/dev/null)

echo "${value}"
