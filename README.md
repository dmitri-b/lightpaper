# Lightpaper

Photographers often have tens or hundreds of thousands of photos sitting unused in Lightroom. Lightpaper turns your local Lightroom cache into a macOS wallpaper and screen saver, so those photos keep resurfacing for you, your family, and friends.

Lightpaper tells your library as stories. Each story opens on a random month and moves forward through your photos in the order you took them. The screen is a full-height wall of photos that glides on about every 15 seconds, with no text over it. Photos read down each column and then to the right in capture order, and look-alike frames of the same moment are shown once. At a natural pause, such as the end of a trip, the screen fades briefly to black and the next story begins in another year. If the screen saver starts again within half an hour, the story carries on where it left off.

Lightpaper only reads files already cached on your Mac. It does not contact Adobe, sign in to your account, or connect to remote Adobe storage.

![Final Lightpaper wallpaper screenshot](docs/screenshots/final-wallpaper.png)

## Requirements

- macOS Sonoma or later.
- Lightroom for desktop on your Mac (the cloud-based Lightroom app, formerly Lightroom CC, not Lightroom Classic).
- A Lightroom library in `~/Pictures` (`Lightroom Library.lrlibrary` or any other `*.lrlibrary` folder there).

Lightpaper uses the photo previews Lightroom has cached locally on your Mac. Photos stored only in the cloud with no local preview are not shown.

## Install

Both options install a prebuilt universal `.saver` from the latest [GitHub release](https://github.com/dmitri-b/lightpaper/releases). No developer tools are required.

With Homebrew (recommended):

```sh
brew install --cask dmitri-b/tap/lightpaper
```

Or run this one-line script in Terminal:

```sh
curl -fsSL https://raw.githubusercontent.com/dmitri-b/lightpaper/master/scripts/install.sh | sh
```

## Turn it on

1. Open **System Settings**.
2. Go to **Screen Saver**.
3. Pick **Lightpaper**.

If macOS blocks Lightpaper the first time you select it, follow the steps in [If macOS blocks it](#if-macos-blocks-it) to allow it once.

![Lightpaper selected in macOS Screen Saver settings](docs/screenshots/macos-screen-saver-settings-123.png)

## First run

Quit Lightroom the first time Lightpaper runs. Lightpaper reads capture dates from a Lightroom file that only exists while Lightroom is not running.

While indexing, Lightpaper briefly shows an "Indexing your library…" screen. It keeps that date index and reuses it later, even while Lightroom is open. If Lightpaper has never been able to index your library, it still works, but it shows random photos instead of stories.

The index is refreshed whenever the screen saver starts up again while Lightroom is closed, for example after you log out and back in. After importing a lot of new photos, quit Lightroom before then so they are included.

## How stories work

A story is a walk through your library in the order you took the photos.

- **Where it starts.** At the first photo of a random month. Months that recent stories already passed through are skipped, and so is the year the last story ended in.
- **Each screen.** The next stretch of photos, in capture order. Lightpaper looks at up to 30 distinct photos and adds about six of them to the wall, so not every photo appears. The wall then glides forward, leaving part of the previous view on screen. Read down each column, then to the right.
- **Look-alikes.** Near-identical frames are shown once. Shots taken within ten minutes of each other are thinned harder, so a burst, or a colour and a black-and-white edit of the same frame, appears only once.
- **Blurry shots.** Photos that are blurred all over, from camera shake, a missed focus or a subject that moved, are skipped, and so are frames that came out nearly black. A portrait with a sharp face against a soft background is kept. This needs macOS Sequoia or later.
- **Pages.** A screen stops early at a gap of more than three days once it has enough photos, so a trip doesn't share a screen with whatever came weeks later.
- **The end.** After about three minutes (12 screens), a story ends at the next gap of a week or more, such as the end of a trip. The longer a story runs, the shorter the gap it waits for, so even a busy stretch ends within about 15 minutes, at an overnight gap rather than mid-afternoon. A story also ends when it reaches your newest photos.
- **Between stories.** The screen fades briefly to black, and the next story begins somewhere else in your library.
- **Picking up again.** If the screen saver starts again within half an hour, the story carries on where it left off. After a longer break, a new story begins.
- **Several displays.** All displays share one story and take turns showing its pages. The preview in System Settings tells a story of its own and doesn't move yours along.

## Options

### Privacy mode

If a shared screen should not show portraits, turn on privacy mode. Photos that prominently feature a person, such as headshots and posed shots, are skipped. Scenery with a small, distant bystander is kept. Detection runs entirely on your Mac using Apple's Vision framework, and no photo ever leaves your computer.

Turn privacy mode on in Terminal:

```sh
defaults -currentHost write dev.lightpaper.Lightpaper.ScreenSaver hidePeople -bool true
```

Turn it back off with `-bool false`. Either way, restart the screen saver processes afterward so the change takes effect:

```sh
killall legacyScreenSaver legacyScreenSaver-x86_64 WallpaperAgent 2>/dev/null
```

### Motion

If **Reduce Motion** is on in the macOS accessibility settings, Lightpaper fades between screens instead of gliding. To keep the glide anyway:

```sh
defaults -currentHost write dev.lightpaper.Lightpaper.ScreenSaver alwaysGlide -bool true
```

Then restart the screen saver processes as above.

## Updating

If you installed with Homebrew:

```sh
brew upgrade --cask lightpaper
```

The cask restarts the screen saver processes for you, so macOS loads the new version.

If you installed with the one-line script, run the install command from [Install](#install) again. macOS may keep running the older version from memory, so restart the screen saver processes afterward:

```sh
killall legacyScreenSaver legacyScreenSaver-x86_64 WallpaperAgent 2>/dev/null
```

Either way, quit and reopen **System Settings** if it was open, since its preview can keep showing the old version. If the old version still appears, log out and back in.

## Troubleshooting

### If macOS blocks it

Lightpaper is not notarized, so Gatekeeper blocks it the first time with "Apple could not verify ... is free of malware". To allow it once per Mac:

1. In **System Settings > Screen Saver**, select **Lightpaper** and dismiss the dialog.
2. Open **System Settings > Privacy & Security** and scroll to the **Security** section.
3. Click **Open Anyway** next to the Lightpaper message and authenticate.
4. Select **Lightpaper** again in **Screen Saver**. It now loads.

The one-line install script clears the download quarantine flag for you. On older macOS versions that alone is enough, though recent versions still require the **Open Anyway** step above.

### Photos appear in random order instead of stories

Lightpaper has not been able to index your capture dates yet, because Lightroom was running every time the screen saver started. Quit Lightroom, restart the screen saver processes, and let Lightpaper run:

```sh
killall legacyScreenSaver legacyScreenSaver-x86_64 WallpaperAgent 2>/dev/null
```

### Some photos or recent imports do not appear

Lightpaper only shows photos that have previews cached locally by Lightroom. Cloud-only photos with no local preview are skipped. Newly imported photos appear once the index is refreshed; see [First run](#first-run).

## Uninstall

If you installed with Homebrew:

```sh
brew uninstall --cask lightpaper
```

If you installed with the one-line script, delete `~/Library/Screen Savers/Lightpaper.saver`.

## For developers

### Build from source

Build and install the screen saver from source:

```sh
gh repo clone dmitri-b/lightpaper
cd lightpaper
./scripts/install-saver.sh
```

For layout work, `./autoresearch.sh` scores the mosaic layout on a fixture.

### Developer viewer and scanner

`lightpaper-view` and `lightpaper-scan` are a separate, older developer viewer and catalog scanner. They do not run the screen saver's code.

Build and open the viewer app:

```sh
./scripts/build-app.sh
open .build/Lightpaper.app
```

Run the viewer in a window:

```sh
swift run lightpaper-view -- --windowed --mode mosaic --limit 500
swift run lightpaper-view -- --windowed --mode slideshow --source previews
```

Viewer keys:

- `Space`, `Right`, `Down`, `L`: next
- `Left`, `Up`, `J`: previous
- `Esc`, `Q`: quit

Scan the Lightroom cache:

```sh
swift run lightpaper-scan -- --source previews --limit 10
swift run lightpaper-scan -- --json
```
