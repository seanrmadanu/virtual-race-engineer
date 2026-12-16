#!/bin/bash
set -euo pipefail
project_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
app_path="$project_dir/DerivedData/Build/Products/Release/Racing Trainer.app"
xcodebuild -project "$project_dir/Racing Trainer.xcodeproj" -scheme "Racing Trainer" \
    -configuration Release -derivedDataPath "$project_dir/DerivedData" build
if [[ "${1:-}" == "--test" ]]; then
    shift
    open -n "$app_path" --args --test-video "$project_dir/../Training Video/Video 2.mp4" --test-start 94 \
        --guidance-profile reference-video2-v1 --guidance-speed-unit km/h "$@"
else
    open -n "$app_path" --args "$@"
fi
