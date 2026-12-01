# Homebrew cask template for the Lightpaper screen saver.
#
# The release workflow (.github/workflows/release.yml) publishes this file to
# the tap repo `dmitri-b/homebrew-tap` at `Casks/lightpaper.rb`, filling in
# @VERSION@ and @SHA256@ from the release tag and its Lightpaper.saver.zip.
# Edit the cask here, not in the tap; everything above `cask` is dropped.
#
# Install with:
#   brew install --cask dmitri-b/tap/lightpaper

cask "lightpaper" do
  version "@VERSION@"
  sha256 "@SHA256@"

  url "https://github.com/dmitri-b/lightpaper/releases/download/v#{version}/Lightpaper.saver.zip"
  name "Lightpaper"
  desc "Lightroom cache mosaic macOS screen saver"
  homepage "https://github.com/dmitri-b/lightpaper"

  depends_on macos: :sonoma

  screen_saver "Lightpaper.saver"

  # macOS caches the loaded screen saver bundle, so after an in-place upgrade
  # the old version keeps activating on idle until these agents are bounced.
  # Both relaunch on demand, so killing them is harmless. Either may not be
  # running (legacyScreenSaver only is while the saver or its wallpaper is up),
  # and killall then fails, so a failure mustn't fail the install.
  postflight do
    system_command "/usr/bin/killall", args: ["legacyScreenSaver"], sudo: false, must_succeed: false, print_stderr: false
    system_command "/usr/bin/killall", args: ["WallpaperAgent"],    sudo: false, must_succeed: false, print_stderr: false
  end

  caveats <<~EOS
    Lightpaper is not notarized. If macOS blocks it, clear the quarantine flag:
      xattr -dr com.apple.quarantine "~/Library/Screen Savers/Lightpaper.saver"

    Then choose Lightpaper in System Settings > Screen Saver.

    If a previously-running version still appears on idle after upgrading,
    log out and back in (or reboot) to force macOS to reload the bundle.
  EOS
end
