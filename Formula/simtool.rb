class Simtool < Formula
  desc "Stream and automate Apple Simulators"
  homepage "https://github.com/platacard/SimTool"
  url "https://github.com/platacard/SimTool/releases/download/v1.4.1/simtool-v1.4.1-macos-arm64.tar.gz"
  version "1.4.1"
  sha256 "88fbe679ae58412435a2dfe3022bbc04dba53446eba0f1fd51a7c2010423166a"

  def install
    bin.install "bin/simtool"
    # SimTool's own AXe, which it runs from libexec/axe.
    libexec.install "libexec/axe" if File.directory?("libexec/axe")
    prefix.install "README.md" if File.exist?("README.md")
  end

  def caveats
    <<~EOS
      SimTool requires local Apple simulator tooling.
      Install Xcode or Command Line Tools, select it with xcode-select, and install simulator runtimes.
      SimTool carries its own AXe, which drives the accessibility tree, typing and buttons,
      and every physical iPhone or iPad. AXe is GPL-3.0 software: #{libexec}/axe/LICENSE.
      Add it to your coding agent (.mcp.json):
        {"mcpServers":{"simtool":{"command":"simtool","args":["mcp"]}}}
      The viewer, for people: simtool serve --web
    EOS
  end

  test do
    assert_match "Stream and automate Apple Simulators", shell_output("#{bin}/simtool --help")
    assert_match version.to_s, shell_output("#{bin}/simtool --version")
  end
end
