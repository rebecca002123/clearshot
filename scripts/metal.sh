#!/bin/bash
# EAS's Xcode 26 image ships without the Metal compiler that Shaders.metal needs.
if [ "$EAS_BUILD_PLATFORM" = "ios" ]; then
  xcodebuild -downloadComponent MetalToolchain
fi
