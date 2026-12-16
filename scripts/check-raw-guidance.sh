#!/bin/bash
set -euo pipefail
if [[ $# != 5 || ! "$3" =~ ^[1-9][0-9]*$ ]]; then
    echo "Usage: $0 VIDEO START WHOLE_SECONDS PROFILE UNIT" >&2
    exit 2
fi
root="$(cd "$(dirname "$0")/.." && pwd)"
build="$(mktemp -d /private/tmp/rt-raw.XXXXXX)"
trap 'rm -rf "$build"' EXIT
sources=(CoachSafetyPolicy ModularCoach MinimapCoachModels RoadLineDetector RoadSurfaceDetector RoadBend RoadLineTracker
 RouteTurnSelector MotorfestHUDLayout MotorfestSpeedRecognizer MinimapRouteDetector MinimapGeometryAnalyzer
 MinimapMotionTracker MinimapDrivingCoachEngine LearnedRouteSegmenter LearnedRouteSegmenterWeights
 RouteComponentVerifier RouteComponentVerifierWeights TurnGuidance TurnGuidanceTracker LiveTurnGuidance
 CornerTechnique CornerTechniqueTracker LinkedTurns ModelReviewModels FrameAnalyzer SteeringWheelMotion VehiclePractice)
paths=()
for name in "${sources[@]}"; do paths+=("$root/Racing Trainer/$name.swift"); done
xcrun swiftc -swift-version 5 -parse-as-library -O -module-cache-path "$build/cache" "${paths[@]}" \
    "$root/Training/guidance/modular/RawGuidanceCheck.swift" -o "$build/check"
ffmpeg -nostdin -v error -ss "$2" -i "$1" -t "$3" -vf fps=10,scale=1920:1080 -f rawvideo -pix_fmt bgra - |
    "$build/check" "$2" "$(($3 * 10))" "$4" "$5"
