#!/bin/bash
export SK_DIR=${KJ_ROOT:-/workspace/KhadaJhin}/keep/selfkeep
exec /lsiopy/bin/python3 ${KJ_ROOT:-/workspace/KhadaJhin}/keep/selfkeep/wb-selfkeep.py --quiet
