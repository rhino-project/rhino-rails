# frozen_string_literal: true

require "spec_helper"
require "open3"
require "tempfile"

# spec_helper requires request_store itself, which is exactly how the missing
# require went unnoticed. So boot a real application in a clean process that
# loads nothing but Rails and Rhino, as Bundler.require does.
RSpec.describe "loading rhino" do
  let(:script) do
    <<~'RUBY'
      require "rails"
      require "action_controller/railtie"
      require "active_record/railtie"
      require "rhino"

      class ProbeApp < Rails::Application
        config.eager_load = false
        config.logger = Logger.new(File::NULL)
        config.secret_key_base = "x" * 32
      end

      ActiveRecord::Base.establish_connection(adapter: "sqlite3", database: ":memory:")
      class ApplicationRecord < ActiveRecord::Base; self.abstract_class = true; end
      Rails.application.initialize!

      puts "store:#{defined?(RequestStore).inspect}"
      puts "middleware:#{Rails.application.middleware.map(&:name).include?('RequestStore::Middleware')}"

      ActiveRecord::Base.establish_connection(adapter: "sqlite3", database: ":memory:")
      ActiveRecord::Schema.verbose = false
      ActiveRecord::Schema.define do
        create_table(:organizations) { |t| t.string :slug }
        create_table(:notes) { |t| t.integer :organization_id; t.string :title }
      end
      class Organization < ApplicationRecord; end
      class Note < ApplicationRecord; include Rhino::BelongsToOrganization; end
      mine, other = %w[mine other].map { |slug| Organization.create!(slug: slug) }
      Note.create!(organization: mine, title: "mine")
      Note.create!(organization: other, title: "other")

      # What a custom controller sees behind the tenant middleware.
      env = Rack::MockRequest.env_for("/", "action_dispatch.request.path_parameters" => { organization: mine.id })
      app = ->(_env) { [200, {}, [Note.pluck(:title).join(",")]] }
      puts "visible:#{Rhino::Middleware::ResolveOrganizationFromRoute.new(app).call(env).last.first}"
    RUBY
  end

  it "makes the request store available, cleared between requests, so the organization scope filters" do
    lib = File.expand_path("../../lib", __dir__)
    # Rails looks for config/database.yml from the working directory's app root.
    output, status = Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "config"))
      File.write(File.join(dir, "config/database.yml"), "development:\n  adapter: sqlite3\n  database: ':memory:'\n")
      File.write(File.join(dir, "config.ru"), "")
      File.write(File.join(dir, "probe.rb"), script)
      Open3.capture2e({ "RAILS_ENV" => "development" }, RbConfig.ruby, "-I", lib, "probe.rb", chdir: dir)
    end

    expect(status).to be_success, output
    expect(output).to include('store:"constant"')
    expect(output).to include("middleware:true")
    expect(output).to match(/^visible:mine$/)
  end
end
