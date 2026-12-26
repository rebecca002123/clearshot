# Clearshot

Camera that cleans up the picture live, with 1x to 100x zoom. Expo SDK 54.

## Run (Android in Expo Go)
    npm install
    npx expo start

## Build with EAS
    npm install
    npx eas-cli@latest login
    npx eas-cli@latest build -p ios --profile preview

The Expo project is @style-bestie-ai/clearshot. iOS device builds need a paid Apple
Developer account: sign in when asked and register your iPhone. For TestFlight, use
`--profile production --auto-submit`. For an Android APK, use `-p android --profile preview`.

## Editing
iPhone: the camera is native, in `modules/clearshot-camera/ios` (Swift and Metal), with controls in `App.ios.js`. It needs an EAS build and does not run in Expo Go.
