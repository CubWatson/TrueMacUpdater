cask "truemacupdater" do
  version "1.2.2"
  sha256 "1f5470fb204ae98c52ddd8e0ad9532154e6d7fe2bc65d0cf92ca85711c77d89d"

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
