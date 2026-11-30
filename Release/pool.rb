cask "pool" do
  version "@VERSION@"
  sha256 "@SHA256@"

  url "https://github.com/ram-company/pool-cli/releases/download/v#{version}/pool-macos-arm64.tar.gz"
  name "Pool CLI"
  desc "Search your photo library by what photos show, when and where"
  homepage "https://github.com/ram-company/pool-cli"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on arch: :arm64
  depends_on macos: :tahoe

  binary "#{HOMEBREW_PREFIX}/share/pool/Pool CLI.app/Contents/MacOS/pool"
  # A fixed place, not the versioned Caskroom: the background service names pool by its path.
  # Homebrew moves the folder there and back out on uninstall; it carries no installer mark,
  # so `pool uninstall` leaves it to Homebrew.
  artifact "pool", target: "#{HOMEBREW_PREFIX}/share/pool"

  # Only a full removal takes what pool keeps: an upgrade must leave the index and the names given to people.
  zap launchctl: "day.pool.index",
      trash:     [
        "~/.config/pool",
        "~/Library/Application Support/Pool",
        "~/Library/LaunchAgents/day.pool.index.plist",
        "~/Library/Logs/Pool",
      ]

  caveats <<~EOS
    Allow Photos access once, build the index (the first run downloads the
    model, about 376 MB; after it, search works with --partial), then search:
      pool permissions request
      pool index
      pool search "a dog on a beach"

    pool records anonymous usage counts. `pool telemetry` shows what is sent;
    `pool telemetry disable` or DO_NOT_TRACK=1 turns it off.

    After an upgrade, a background indexer you installed keeps running the old
    copy until you run `pool service install` again.

    Before `brew uninstall pool`, run `pool service uninstall` if you installed
    the background indexer: an upgrade uninstalls too, so the cask leaves it be.
    `pool uninstall --yes` removes everything pool keeps and its privacy grants;
    `brew uninstall --zap pool` removes its files only.
  EOS
end
