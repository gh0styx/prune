# Homebrew formula for the prune CLI (terminal companion to Prune.app).
# Not in a tap yet (gh0styx/homebrew-tap does not exist); install locally with
# brew install --formula cli/Formula/prune.rb
class Prune < Formula
  desc "Find and clean reclaimable disk space on macOS from the terminal"
  homepage "https://prune.gh0styx.com"
  url "https://github.com/gh0styx/prune/archive/refs/tags/cli-v0.1.14.tar.gz"
  sha256 "1636a945e3db3556f1c17ebe9efaef58baefb3926184641c753e35d6c847907f"
  license "MIT"

  depends_on xcode: ["16.0", :build]
  depends_on macos: :ventura

  def install
    cd "cli" do
      system "swift", "build", "--disable-sandbox", "--configuration", "release"
      bin.install ".build/release/prune"
    end
  end

  test do
    assert_match "prune #{version}", shell_output("#{bin}/prune --version")
    # Dry run only: the test never removes anything.
    assert_match "node_modules", shell_output("#{bin}/prune purge --root #{testpath}")
  end
end
