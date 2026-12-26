# Clearshot

Camera that cleans up the picture live, with 1x to 100x zoom. Expo SDK 54.

## Try it in Expo Go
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
The camera is `web/index.html`. After changing it, run `npm run embed`.
