#!/bin/bash
# All transfers use temporary identities, synthetic captures and loopback only.
set -euo pipefail
cd "$(dirname "$0")/.."
shasum -a 256 -c script/companion-link-1.0.sha256
swift test -j 2 --filter 'CompanionLinkTests|pairingRequiresTheRightStudioAndInstance|companionRoundTripPreservesTheCaptureForImport|RefusesLinkedBundlesAndIntermediateFolders'
