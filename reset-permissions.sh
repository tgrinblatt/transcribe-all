#!/bin/bash
# Use this when macOS TCC gets confused after a rebuild and the app says
# permissions are denied even though System Settings shows them as granted.
# After running this, relaunch TranscribeAll and re-grant Microphone +
# Screen Recording when prompted.

set -e

pkill -x TranscribeAll >/dev/null 2>&1 || true
tccutil reset All com.tyler.transcribeall
echo "==> TCC permissions cleared for com.tyler.transcribeall"
echo "Now relaunch TranscribeAll and re-grant Mic + Screen Recording."
