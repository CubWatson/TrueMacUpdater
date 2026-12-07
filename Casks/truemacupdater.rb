cask "truemacupdater" do
  version "1.3.0"
  sha256 "1a4da5efc6261de5307e67a910ab4be4c5b4e69810e9237d8143991c20ade2e3"

  url "https://github.com/CubWatson/TrueMacUpdater/releases/download/v#{version}/TrueMacUpdater-#{version}.zip"
  name "TrueMacUpdater"
  desc "Updater for apps, Homebrew packages and system software"
  homepage "https://github.com/CubWatson/TrueMacUpdater"

  livecheck do
    url :url
    strategy :github_latest
  end

  auto_updates true
  depends_on arch: :arm64
  depends_on macos: :sonoma

  app "TrueMacUpdater.app"
  binary "#{appdir}/TrueMacUpdater.app/Contents/Resources/tmu"

  # TrueMacUpdater is not notarized by Apple. Homebrew marks every cask download as "downloaded
  # from the internet", and macOS refuses to open an un-notarized app that carries that mark, so
  # it is removed here. Homebrew has already verified the download against the sha256 above.
  postflight_steps do
    run "/usr/bin/xattr", args: ["-dr", "com.apple.quarantine", "{{appdir}}/TrueMacUpdater.app"]
  end

  uninstall quit: "io.github.cubwatson.TrueMacUpdater"

  zap trash: [
    "~/Library/Application Support/TrueMacUpdater",
    "~/Library/Caches/io.github.cubwatson.TrueMacUpdater",
    "~/Library/Caches/TrueMacUpdater",
    "~/Library/HTTPStorages/io.github.cubwatson.TrueMacUpdater",
    "~/Library/Preferences/io.github.cubwatson.TrueMacUpdater.plist",
    "~/Library/Saved Application State/io.github.cubwatson.TrueMacUpdater.savedState",
  ]
end
