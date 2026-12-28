# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "rhino/commands/skill_installer"

RSpec.describe Rhino::Commands::SkillInstaller do
  subject(:installer) { described_class.new }

  let(:project) { Dir.mktmpdir("rhino_skill") }

  after { FileUtils.remove_entry(project) }

  # `served` overrides what the site returns, to simulate a damaged download.
  def fake_skill(files, served = {})
    manifest = { name: "rhino", files: files.map { |path, body| { path: path, sha256: Digest::SHA256.hexdigest(body) } } }
    allow(installer).to receive(:get) do |path|
      path == "manifest.json" ? manifest.to_json : served.fetch(path) { files.fetch(path) }
    end
  end

  it "writes every file for each tool" do
    fake_skill("SKILL.md" => "# Rhino", "references/server.md" => "rules")

    written = installer.install(project, %w[claude agents])

    expect(written).to eq([".claude/skills/rhino", ".agents/skills/rhino"])
    written.each do |directory|
      expect(File.read(File.join(project, directory, "SKILL.md"))).to eq("# Rhino")
      expect(File.read(File.join(project, directory, "references/server.md"))).to eq("rules")
    end
    expect(installer).to have_received(:get).exactly(3).times
  end

  it "replaces an older copy" do
    target = File.join(project, ".claude/skills/rhino/SKILL.md")
    FileUtils.mkdir_p(File.dirname(target))
    File.write(target, "old")
    fake_skill("SKILL.md" => "new")

    installer.install(project, ["claude"])

    expect(File.read(target)).to eq("new")
  end

  it "writes nothing when a file is damaged" do
    fake_skill({ "SKILL.md" => "# Rhino", "references/server.md" => "rules" }, { "references/server.md" => "rul" })

    expect { installer.install(project, ["claude"]) }.to raise_error(described_class::Error, /did not download correctly/)
    expect(Dir.children(project)).to be_empty
  end

  it "writes nothing when the site is not available" do
    allow(Net::HTTP).to receive(:start).and_return(Net::HTTPServiceUnavailable.new("1.1", "503", "Unavailable"))

    expect { installer.install(project, ["claude"]) }.to raise_error(described_class::Error, /503/)
    expect(Dir.children(project)).to be_empty
  end

  ["../evil.md", "references/../../evil.md", "/etc/evil", ".env", "a\\..\\evil", "", "ok.md\n"].each do |path|
    it "refuses the path #{path.inspect}" do
      fake_skill(path => "x")

      expect { installer.install(project, ["claude"]) }.to raise_error(described_class::Error, /Unexpected file name/)
      expect(Dir.children(project)).to be_empty
    end
  end

  it "refuses an empty file list" do
    fake_skill({})

    expect { installer.install(project, ["claude"]) }.to raise_error(described_class::Error, /not valid/)
  end
end
