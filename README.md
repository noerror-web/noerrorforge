# NoErrorForge

An automated builder for patched Android apps — YouTube and YouTube Music on the
[Morphe](https://github.com/MorpheApp/morphe-patches) engine — running entirely on
GitHub Actions. Every time the patch engine or the app ships a new version, this
repository rebuilds, signs and publishes installable artifacts on its own.

## Downloads

Everything is published under **[Releases](../../releases)**:

| File | What it is |
| --- | --- |
| `youtube-morphe-v<ver>-<arch>.apk` | YouTube, patched and signed |
| `youtube-morphe-module-v<ver>-<arch>.zip` | Magisk / KernelSU module (replaces the stock app in place) |
| `youtube-music-morphe-v<ver>-<arch>.apk` | YouTube Music, patched and signed |
| `youtube-music-morphe-module-v<ver>-<arch>.zip` | Magisk / KernelSU module for YouTube Music |

Pick the architecture your phone uses — `arm64-v8a` for almost every modern
device, `arm-v7a` for older 32-bit ones. Install the APK directly, or flash the
module if you want the stock app replaced without losing its data.

Builds are signed with a project key. Updating over an existing install works
while the key stays the same; moving between different builders' APKs requires
an uninstall first.

## How it works

- A scheduled **CI** workflow runs every ~4 hours. It polls the patch source and
  the app's published versions.
- When something changed, it builds every requested app/architecture, signs the
  result, and attaches it to a dated release.
- A **Cleanup** pass prunes old artifacts, and failures are reported without
  stopping the other apps.
- `main` holds code only. Configs, watcher state and build metadata live on the
  `data` branch, and are committed back by the bot after each run.

## Adding apps

Edit a file in `configs/patches/` on the `data` branch — one TOML table per app:

```toml
[YouTube-Morphe]
enabled = true
pkg-name = "com.google.android.youtube"
app-name = "YouTube"
patches-source = "MorpheApp/morphe-patches"
brand = "Morphe"
patches-version = "stable"
build-mode = "both"
apkmirror-dlurl = "https://apkmirror.com/apk/google-inc/youtube"
```

See `CONFIG.md` for every option, and `docs/` for the pipeline internals.

## Upstream

This project is a derivative of [nullcpy/rvb](https://github.com/nullcpy/rvb)
(GPL-3.0) with its own branding, config and signing identity. Upstream code
changes are merged into `main` by the scheduled `sync-upstream` workflow; if
upstream edits the same lines this repo branded, the merge stops and files an
issue rather than forcing a resolution.

## License

GPL-3.0. See [LICENSE](LICENSE).
