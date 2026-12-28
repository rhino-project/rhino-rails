# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "net/http"
require "uri"

module Rhino
  module Commands
    # Downloads the Rhino AI skill from the documentation site into a project.
    #
    # Everything is fetched and checked before anything is written, so a failed
    # download never leaves half a skill behind.
    class SkillInstaller
      URL = "https://rhino-project.org/skills/rhino"

      # Where each AI tool looks for project skills.
      DESTINATIONS = {
        "claude" => ".claude/skills/rhino",
        "agents" => ".agents/skills/rhino"
      }.freeze

      SAFE_PATH = %r{\A[A-Za-z0-9_-][A-Za-z0-9._-]*(/[A-Za-z0-9_-][A-Za-z0-9._-]*)*\z}

      class Error < StandardError; end

      def initialize(url: URL)
        @url = url
      end

      # @param tools [Array<String>] keys of DESTINATIONS
      # @return [Array<String>] the directories written, relative to base_path
      def install(base_path, tools)
        files = download

        tools.map do |tool|
          directory = DESTINATIONS.fetch(tool) { raise Error, "Unknown AI tool: #{tool}" }

          files.each do |path, content|
            target = File.join(base_path.to_s, directory, path)
            FileUtils.mkdir_p(File.dirname(target))
            File.binwrite(target, content)
          end

          directory
        end
      end

      private

      def download
        entries = JSON.parse(get("manifest.json"))["files"]
        raise Error, "The skill file list is not valid." unless entries.is_a?(Array) && entries.any?

        entries.to_h do |entry|
          path = entry["path"].to_s
          # Names come from the network: stay inside the skill directory.
          raise Error, "Unexpected file name in the skill: #{path}" unless path.match?(SAFE_PATH)

          content = get(path)
          unless Digest::SHA256.hexdigest(content) == entry["sha256"]
            raise Error, "#{path} did not download correctly."
          end

          [path, content]
        end
      end

      def get(path)
        uri = URI.parse("#{@url}/#{path}")
        response = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https",
                                                       open_timeout: 15, read_timeout: 15) do |http|
          http.get(uri.request_uri)
        end
        raise Error, "#{uri} answered #{response.code}." unless response.is_a?(Net::HTTPSuccess)

        response.body
      end
    end
  end
end
