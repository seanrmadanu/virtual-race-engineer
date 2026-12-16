#!/bin/bash
set -euo pipefail
project_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
build_dir="$(mktemp -d /private/tmp/racing-lookahead.XXXXXX)"
trap 'rm -rf "$build_dir"' EXIT
sources=(CoachSafetyPolicy ModularCoach MinimapCoachModels RoadLineDetector RoadSurfaceDetector RoadBend RoadLineTracker RouteTurnSelector
 MotorfestHUDLayout MotorfestSpeedRecognizer MinimapRouteDetector MinimapGeometryAnalyzer MinimapMotionTracker MinimapDrivingCoachEngine
 LearnedRouteSegmenter LearnedRouteSegmenterWeights RouteComponentVerifier RouteComponentVerifierWeights
 TurnGuidance TurnGuidanceTracker LiveTurnGuidance CornerTechnique CornerTechniqueTracker LinkedTurns ModelReviewModels FrameAnalyzer SteeringWheelMotion TrafficPrediction TrafficMonitor VehiclePractice)
paths=()
for source in "${sources[@]}"; do
 cp -X "$project_dir/Racing Trainer/$source.swift" "$build_dir/$source.swift"
 paths+=("$build_dir/$source.swift")
done
cp -X "$project_dir/Training/guidance/modular/LookaheadChecks.swift" "$build_dir/LookaheadChecks.swift"
xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path "$build_dir/cache" \
 "${paths[@]}" "$build_dir/LookaheadChecks.swift" -o "$build_dir/check-lookahead"
"$build_dir/check-lookahead" "$@"
