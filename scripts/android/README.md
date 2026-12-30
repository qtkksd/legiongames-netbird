# LegionGames NetBird Android client build

The Android app lives in the upstream `netbirdio/android-client` repository.
This fork builds it from the pinned v0.79.0-compatible upstream commit
`bce174d` (`Bump netbird submodule to v0.79.0`) and pins its `netbird`
submodule to this fork's ref (`v0.79.0-awg.17` by default).

`legiongames-android.patch` carries the two local app customizations:

- force device-code login (`PlatformUtils.requiresDeviceCodeFlow` -> `true`);
- default management server `https://netbird.legiongames.ru:443`
  (`Preferences.defaultServer`).

The workflow `.github/workflows/android.yml` builds an unsigned debug APK and
uploads it as an artifact (`netbird-android-<version>-debug`). It is separate
from `build.yml` so the Windows/Linux/macOS release workflows are unaffected.

Manual dispatch:

```
gh workflow run android.yml -f version=0.79.0-awg.17 -f netbird_ref=v0.79.0-awg.17
```
