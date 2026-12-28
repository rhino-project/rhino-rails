# frozen_string_literal: true

require "spec_helper"
require "rails/command"
require "rhino/commands/install_command"

RSpec.describe Rhino::Commands::InstallCommand do
  let(:tmp_dir) { Dir.mktmpdir("rhino_install_test") }
  let(:tmp_root) { Pathname.new(tmp_dir) }
  let(:command) { described_class.new }

  before do
    Rails.define_singleton_method(:root) { tmp_root } unless Rails.respond_to?(:root)
    allow(Rails).to receive(:root).and_return(tmp_root)
    allow(command).to receive(:say)
  end

  after do
    FileUtils.remove_entry(tmp_dir)
    Rhino.reset_configuration!
  end

  # Run the generated initializer and return the configuration it produces.
  def load_generated_config
    Rhino.reset_configuration!
    eval(File.read(File.join(tmp_dir, "config/initializers/rhino.rb"), encoding: "UTF-8"))
    Rhino.config
  end

  # ------------------------------------------------------------------
  # publish_config
  # ------------------------------------------------------------------

  describe "#publish_config" do
    it "creates config/initializers/rhino.rb" do
      command.send(:publish_config, "rspec")

      path = File.join(tmp_dir, "config/initializers/rhino.rb")
      expect(File.exist?(path)).to be true

      content = File.read(path)
      expect(content).to include("Rhino.configure")
      expect(content).to include("Models")
      expect(content).to include("Multi-tenant")
    end

    it "writes the chosen test framework" do
      command.send(:publish_config, "minitest")

      expect(load_generated_config.test_framework).to eq("minitest")
    end

    it "creates parent directories if they don't exist" do
      command.send(:publish_config, "rspec")

      expect(Dir.exist?(File.join(tmp_dir, "config/initializers"))).to be true
    end

    it "uses fully qualified middleware constant in comments" do
      command.send(:publish_config, "rspec")

      path = File.join(tmp_dir, "config/initializers/rhino.rb")
      content = File.read(path)
      expect(content).to include("Rhino::Middleware::ResolveOrganizationFromRoute")
      expect(content).not_to match(/\b(?<!:)ResolveOrganizationFromRoute/)
    end

    it "publishes a config that can be evaluated without NameError" do
      command.send(:publish_config, "rspec")

      path = File.join(tmp_dir, "config/initializers/rhino.rb")
      content = File.read(path)

      Rhino.reset_configuration!
      expect { eval(content) }.not_to raise_error
    end
  end

  # ------------------------------------------------------------------
  # publish_routes
  # ------------------------------------------------------------------

  describe "#publish_routes" do
    it "copies routes template to config/routes/rhino.rb" do
      command.send(:publish_routes)

      path = File.join(tmp_dir, "config/routes/rhino.rb")
      expect(File.exist?(path)).to be true

      content = File.read(path)
      expect(content).to include("Rhino routes")
    end
  end

  # ------------------------------------------------------------------
  # create_multi_tenant_migrations
  # ------------------------------------------------------------------

  describe "#create_multi_tenant_migrations" do
    it "creates one migration for each table" do
      command.send(:create_multi_tenant_migrations)

      user_files = Dir.glob(File.join(tmp_dir, "db/migrate/*_create_users.rb"))
      org_files = Dir.glob(File.join(tmp_dir, "db/migrate/*_create_organizations.rb"))
      role_files = Dir.glob(File.join(tmp_dir, "db/migrate/*_create_roles.rb"))
      user_role_files = Dir.glob(File.join(tmp_dir, "db/migrate/*_create_user_roles.rb"))
      org_role_perm_files = Dir.glob(File.join(tmp_dir, "db/migrate/*_create_org_role_permissions.rb"))

      expect(user_files.length).to eq(1)
      expect(org_files.length).to eq(1)
      expect(role_files.length).to eq(1)
      expect(user_role_files.length).to eq(1)
      expect(org_role_perm_files.length).to eq(1)
    end

    it "adds grant/deny delta columns to the user_roles migration" do
      command.send(:create_multi_tenant_migrations)

      user_role_file = Dir.glob(File.join(tmp_dir, "db/migrate/*_create_user_roles.rb")).first
      content = File.read(user_role_file)
      expect(content).to include("granted_permissions")
      expect(content).to include("denied_permissions")
    end

    it "generates non-empty migration content" do
      command.send(:create_multi_tenant_migrations)

      Dir.glob(File.join(tmp_dir, "db/migrate/*.rb")).each do |f|
        content = File.read(f)
        expect(content).not_to be_empty
        expect(content).to include("create_table")
      end
    end

    it "generates distinct 14-digit versions, the only format Rails accepts, in dependency order" do
      command.send(:create_multi_tenant_migrations)
      command.send(:create_audit_trail_migration)

      files = Dir.glob(File.join(tmp_dir, "db/migrate/*.rb")).map { |f| File.basename(f, ".rb") }.sort
      expect(files).to all(match(/\A\d{14}_[a-z]/))

      versions = files.map { |f| f[/\A\d+/] }
      expect(versions.uniq).to eq(versions)
      # Real points in time, not digits that merely look like one.
      versions.each { |v| expect(Time.strptime("#{v} UTC", "%Y%m%d%H%M%S %Z").utc.strftime("%Y%m%d%H%M%S")).to eq(v) }

      expect(files.map { |f| f.sub(/\A\d+_/, "") }).to eq(
        %w[create_users create_organizations create_roles create_user_roles create_org_role_permissions create_organization_invitations create_audit_logs]
      )
    end

    it "creates the invitations table with every column the invitation model writes" do
      command.send(:create_multi_tenant_migrations)

      content = File.read(Dir.glob(File.join(tmp_dir, "db/migrate/*_create_organization_invitations.rb")).first)
      columns = ActiveRecord::Base.connection.columns(:organization_invitations).map(&:name)
      (columns - %w[id created_at updated_at organization_id role_id]).each { |column| expect(content).to include(":#{column}") }
      expect(content).to include("t.references :organization", "t.references :role", "t.timestamps")
      expect(content).to include("add_index :organization_invitations, :token, unique: true")
    end

    it "gives users the columns the auth endpoints read and write" do
      command.send(:create_multi_tenant_migrations)

      content = File.read(Dir.glob(File.join(tmp_dir, "db/migrate/*_create_users.rb")).first)
      expect(content).to include("t.string :api_token")
      expect(content).to include("t.string :reset_password_token")
      expect(content).to include("t.datetime :reset_password_sent_at")
      expect(content).to include("add_index :users, :api_token, unique: true")
    end
  end

  # ------------------------------------------------------------------
  # create_multi_tenant_models
  # ------------------------------------------------------------------

  describe "#create_multi_tenant_models" do
    it "creates User, Organization, Role, UserRole, and OrgRolePermission models" do
      command.send(:create_multi_tenant_models, %w[admin editor viewer])

      %w[user organization role user_role org_role_permission].each do |model|
        path = File.join(tmp_dir, "app/models/#{model}.rb")
        expect(File.exist?(path)).to be true
        expect(File.read(path)).not_to be_empty
      end
    end

    it "generates User model with HasPermissions and has_secure_password" do
      command.send(:create_multi_tenant_models, %w[admin])

      user_content = File.read(File.join(tmp_dir, "app/models/user.rb"))
      expect(user_content).to include("Rhino::HasPermissions")
      expect(user_content).to include("has_secure_password")
      expect(user_content).to include("has_many :user_roles")
    end

    it "generates an Organization the update endpoint can validate" do
      command.send(:create_multi_tenant_models, %w[admin])

      stub_const("ApplicationRecord", ActiveRecord::Base)
      sandbox = Module.new
      stub_const("GeneratedOrganization", sandbox)
      sandbox.module_eval(File.read(File.join(tmp_dir, "app/models/organization.rb")))
      sandbox::Organization.table_name = "organizations"

      result = sandbox::Organization.new.validate_for_action({ "name" => "Acme" }, permitted_fields: ["*"])
      expect(result[:validated]).to include("name" => "Acme")
    end

    it "generates a User that issues login tokens and never serializes its secrets" do
      command.send(:create_multi_tenant_models, %w[admin])

      # Evaluate the generated class under another name, on the spec's users table.
      code = File.read(File.join(tmp_dir, "app/models/user.rb"))
      stub_const("ApplicationRecord", ActiveRecord::Base)
      sandbox = Module.new
      stub_const("GeneratedScaffold", sandbox)
      sandbox.module_eval(code)
      user_class = sandbox::User
      user_class.table_name = "users"

      user = user_class.create!(name: "Ann", email: "ann-#{SecureRandom.hex(4)}@example.com", password: "secret-123")
      expect(user.api_token).to be_present
      expect { user.regenerate_api_token }.to(change { user.reload.api_token })

      user.reset_password_token = "reset"
      expect(user.as_json.keys).to include("name", "email")
      expect(user.as_json.keys).not_to include("password_digest", "api_token", "reset_password_token", "reset_password_sent_at")
      expect(user.as_json(only: %w[name api_token])).to eq("name" => "Ann")
    ensure
      user_class&.where(name: "Ann")&.delete_all
    end

    it "passes roles to the Role model template" do
      command.send(:create_multi_tenant_models, %w[admin editor])

      role_content = File.read(File.join(tmp_dir, "app/models/role.rb"))
      expect(role_content).not_to be_empty
    end
  end

  # ------------------------------------------------------------------
  # create_factories
  # ------------------------------------------------------------------

  describe "#create_factories" do
    it "creates 4 factory files in spec/factories" do
      command.send(:create_factories)

      %w[users organizations roles user_roles].each do |factory|
        path = File.join(tmp_dir, "spec/factories/#{factory}.rb")
        expect(File.exist?(path)).to be true
        expect(File.read(path)).not_to be_empty
      end
    end
  end

  # ------------------------------------------------------------------
  # create_policies
  # ------------------------------------------------------------------

  describe "#create_policies" do
    it "creates OrganizationPolicy, RolePolicy, and UserPolicy" do
      command.send(:create_policies)

      %w[organization_policy role_policy user_policy].each do |policy|
        path = File.join(tmp_dir, "app/policies/#{policy}.rb")
        expect(File.exist?(path)).to be true
        expect(File.read(path)).not_to be_empty
      end
    end

    it "RolePolicy keeps reads on the permission checks and denies every write, even to '*'" do
      command.send(:create_policies)
      sandbox = Module.new
      stub_const("GeneratedPolicies", sandbox)
      sandbox.module_eval(File.read(File.join(tmp_dir, "app/policies/role_policy.rb")))
      policy_class = sandbox::RolePolicy
      policy_class.resource_slug = "roles"

      holder = lambda do |*granted|
        Struct.new(:granted) do
          def has_permission?(permission, _organization = nil)
            granted.include?("*") || granted.include?(permission)
          end
        end.new(granted)
      end

      expect(policy_class.new(holder.call, nil).index?).to be false
      expect(policy_class.new(holder.call("roles.index"), nil).index?).to be true
      expect(policy_class.new(holder.call("roles.show"), nil).show?).to be true

      admin = policy_class.new(holder.call("*"), nil)
      %i[create? update? destroy? delete? restore? force_delete?].each do |action|
        expect(admin.public_send(action)).to be(false), action.to_s
      end
    end

    it "UserPolicy inherits from Rhino::ResourcePolicy so include-auth on " \
       "User-typed relations resolves to the 'users.*' permission family" do
      command.send(:create_policies)
      content = File.read(File.join(tmp_dir, "app/policies/user_policy.rb"))
      expect(content).to include("class UserPolicy < Rhino::ResourcePolicy")
    end
  end

  # ------------------------------------------------------------------
  # create_seeders
  # ------------------------------------------------------------------

  describe "#create_seeders" do
    it "creates role seeder with correct content" do
      roles = %w[admin editor viewer]
      command.send(:create_seeders, roles)

      seeder_path = File.join(tmp_dir, "db/seeds/role_seeder.rb")
      expect(File.exist?(seeder_path)).to be true

      content = File.read(seeder_path)
      roles.each do |role|
        expect(content).to include(role)
      end
      expect(content).to include("find_or_create_by!")
    end

    it "creates organization seeder" do
      command.send(:create_seeders, %w[admin])

      seeder_path = File.join(tmp_dir, "db/seeds/organization_seeder.rb")
      expect(File.exist?(seeder_path)).to be true
      expect(File.read(seeder_path)).not_to be_empty
    end

    it "includes descriptions for standard roles" do
      command.send(:create_seeders, %w[admin editor viewer])

      content = File.read(File.join(tmp_dir, "db/seeds/role_seeder.rb"))
      expect(content).to include("Administrator role with full access")
      expect(content).to include("Editor role with create, read, and update access")
      expect(content).to include("Viewer role with read-only access")
    end
  end

  describe "#update_seeds_file" do
    let(:seeds_path) { File.join(tmp_dir, "db/seeds.rb") }

    before { FileUtils.mkdir_p(File.join(tmp_dir, "db")) }

    it "loads the generated seeders, roles first, and keeps what is there" do
      File.write(seeds_path, "puts 'mine'")

      command.send(:update_seeds_file)

      content = File.read(seeds_path)
      expect(content).to start_with("puts 'mine'\n")
      expect(content.index("seeds/role_seeder.rb")).to be < content.index("seeds/organization_seeder.rb")
      expect { RubyVM::InstructionSequence.compile(content) }.not_to raise_error
    end

    it "creates the file when missing and does not repeat itself" do
      2.times { command.send(:update_seeds_file) }

      expect(File.read(seeds_path).scan("load Rails.root").length).to eq(2)
    end
  end

  # ------------------------------------------------------------------
  # run_post_install_steps
  # ------------------------------------------------------------------

  describe "#run_post_install_steps" do
    before { allow(command).to receive(:yes?).and_return(true) }

    it "reports a failed migration as failed and does not go on to seed" do
      allow(command).to receive(:system).with("bin/rails", "db:migrate", any_args).and_return(false)

      expect(command).to receive(:say).with(/✗ Running migrations failed/, :red)
      expect(command).not_to receive(:say).with(/✓/, anything)
      expect(command).not_to receive(:system).with("bin/rails", "db:seed", any_args)

      expect(command.send(:run_post_install_steps, %w[multi_tenant])).to be false
    end

    it "treats a command that could not start as failed" do
      allow(command).to receive(:system).and_return(nil)

      expect(command.send(:run_post_install_steps, %w[audit_trail])).to be false
    end

    it "migrates, seeds and reports success" do
      expect(command).to receive(:system).with("bin/rails", "db:migrate", any_args).ordered.and_return(true)
      expect(command).to receive(:system).with("bin/rails", "db:seed", any_args).ordered.and_return(true)
      expect(command).to receive(:say).with(/✓ Running migrations/, :green)
      expect(command).to receive(:say).with(/✓ Seeding database/, :green)

      expect(command.send(:run_post_install_steps, %w[multi_tenant])).to be true
    end

    it "is fine when the user answers no" do
      allow(command).to receive(:yes?).and_return(false)
      expect(command).not_to receive(:system)

      expect(command.send(:run_post_install_steps, %w[multi_tenant])).to be true
    end
  end

  # ------------------------------------------------------------------
  # create_audit_trail_migration
  # ------------------------------------------------------------------

  describe "#create_audit_trail_migration" do
    it "creates an audit_logs migration" do
      command.send(:create_audit_trail_migration)

      files = Dir.glob(File.join(tmp_dir, "db/migrate/*_create_audit_logs.rb"))
      expect(files.length).to eq(1)

      content = File.read(files.first)
      expect(content).to include("create_table")
      expect(content).to include("audit_logs")
    end

    it "skips if audit_logs migration already exists" do
      # Create an existing migration
      migrate_dir = File.join(tmp_dir, "db/migrate")
      FileUtils.mkdir_p(migrate_dir)
      File.write(File.join(migrate_dir, "20240101000000_create_audit_logs.rb"), "existing")

      command.send(:create_audit_trail_migration)

      files = Dir.glob(File.join(tmp_dir, "db/migrate/*_create_audit_logs.rb"))
      expect(files.length).to eq(1)
      expect(File.read(files.first)).to eq("existing")
    end
  end

  # ------------------------------------------------------------------
  # update_config
  # ------------------------------------------------------------------

  describe "#update_config" do
    before do
      command.send(:publish_config, "rspec")
    end

    it "updates organization_identifier_column in config" do
      config_path = File.join(tmp_dir, "config/initializers/rhino.rb")
      content = File.read(config_path, encoding: "UTF-8")
      content += "\n  c.multi_tenant = {\n    organization_identifier_column: \"id\"\n  }\n"
      File.write(config_path, content)

      command.send(:update_config, "slug")

      updated = File.read(config_path, encoding: "UTF-8")
      expect(updated).to include('organization_identifier_column: "slug"')
    end

    it "does nothing if config file does not exist" do
      FileUtils.rm_f(File.join(tmp_dir, "config/initializers/rhino.rb"))
      expect { command.send(:update_config, "id") }.not_to raise_error
    end

    it "adds organization and role models to config" do
      command.send(:update_config, "slug")

      config_path = File.join(tmp_dir, "config/initializers/rhino.rb")
      updated = File.read(config_path, encoding: "UTF-8")
      expect(updated).to include("config.model :organizations, 'Organization'")
      expect(updated).to include("config.model :roles, 'Role'")
    end

    it "adds tenant route group to config with fully qualified middleware" do
      command.send(:update_config, "slug")

      config_path = File.join(tmp_dir, "config/initializers/rhino.rb")
      content = File.read(config_path, encoding: "UTF-8")
      expect(content).to include("config.route_group :tenant")
      expect(content).to include("Rhino::Middleware::ResolveOrganizationFromRoute")
    end

    it "really configures the tenant group and the chosen column" do
      command.send(:update_config, "slug")

      config = load_generated_config
      expect(config.route_groups.keys).to eq([:tenant])
      expect(config.route_groups[:tenant]).to include(
        prefix: ":organization", middleware: [Rhino::Middleware::ResolveOrganizationFromRoute]
      )
      expect(config.multi_tenant).to eq(organization_identifier_column: "slug")
    end

    it "keeps the groups an app already has, and can change the column again" do
      command.send(:update_config, "slug")
      command.send(:update_config, "uuid")

      content = File.read(File.join(tmp_dir, "config/initializers/rhino.rb"), encoding: "UTF-8")
      expect(content.scan(/^\s*config\.route_group :tenant/).length).to eq(1)
      expect(load_generated_config.multi_tenant).to eq(organization_identifier_column: "uuid")
    end

    it "uses the config block variable, not a different name" do
      command.send(:update_config, "slug")

      config_path = File.join(tmp_dir, "config/initializers/rhino.rb")
      content = File.read(config_path, encoding: "UTF-8")
      # All non-comment lines using model/route_group must use "config.", not "c."
      active_lines = content.lines.reject { |l| l.strip.start_with?("#") }
      active_lines.each do |line|
        next unless line.match?(/\.(model|route_group)\s+:/)

        expect(line).to include("config."), "Expected 'config.' but found: #{line.strip}"
      end
    end

    it "does not duplicate organizations model if already present" do
      command.send(:update_config, "slug")
      command.send(:update_config, "slug")

      config_path = File.join(tmp_dir, "config/initializers/rhino.rb")
      content = File.read(config_path, encoding: "UTF-8")
      expect(content.scan("config.model :organizations").length).to eq(1)
    end

    it "generates config that can be evaluated without NameError" do
      command.send(:update_config, "slug")

      config_path = File.join(tmp_dir, "config/initializers/rhino.rb")
      content = File.read(config_path, encoding: "UTF-8")

      # The middleware constant must be resolvable at eval time
      expect(defined?(Rhino::Middleware::ResolveOrganizationFromRoute)).to be_truthy

      # The generated config must eval without raising NameError
      Rhino.reset_configuration!
      expect { eval(content) }.not_to raise_error
    end
  end

  describe "#enable_default_route_group" do
    it "serves every model from one group when there are no organizations" do
      command.send(:publish_config, "rspec")
      2.times { command.send(:enable_default_route_group) }

      config = load_generated_config
      expect(config.route_groups.keys).to eq([:default])
      expect(config.route_groups[:default]).to include(prefix: "", models: :all)
    end
  end

  # ------------------------------------------------------------------
  # create_blueprint_directory
  # ------------------------------------------------------------------

  describe "#create_blueprint_directory" do
    it "creates .rhino/blueprints directory" do
      command.send(:create_blueprint_directory)

      expect(Dir.exist?(File.join(tmp_dir, ".rhino/blueprints"))).to be true
    end

    it "creates BLUEPRINT.md guide file" do
      command.send(:create_blueprint_directory)

      guide_path = File.join(tmp_dir, ".rhino/BLUEPRINT.md")
      expect(File.exist?(guide_path)).to be true
      expect(File.read(guide_path)).to include("Rhino Blueprint")
    end

    it "does not overwrite existing BLUEPRINT.md" do
      FileUtils.mkdir_p(File.join(tmp_dir, ".rhino"))
      File.write(File.join(tmp_dir, ".rhino/BLUEPRINT.md"), "custom content")

      command.send(:create_blueprint_directory)

      content = File.read(File.join(tmp_dir, ".rhino/BLUEPRINT.md"))
      expect(content).to eq("custom content")
    end
  end

  # ------------------------------------------------------------------
  # print_next_steps
  # ------------------------------------------------------------------

  describe "#print_next_steps" do
    it "prints audit trail step when included" do
      expect(command).to receive(:say).with(/HasAuditTrail/).at_least(:once)
      command.send(:print_next_steps, ["audit_trail"])
    end

    it "prints multi_tenant step when included" do
      expect(command).to receive(:say).with(/HasPermissions/).at_least(:once)
      command.send(:print_next_steps, ["multi_tenant"])
    end

    it "prints both steps when both features included" do
      expect(command).to receive(:say).with(/HasAuditTrail/).at_least(:once)
      expect(command).to receive(:say).with(/HasPermissions/).at_least(:once)
      command.send(:print_next_steps, ["audit_trail", "multi_tenant"])
    end
  end

  # ------------------------------------------------------------------
  # blueprint_guide_content
  # ------------------------------------------------------------------

  describe "#blueprint_guide_content" do
    it "returns markdown content" do
      content = command.send(:blueprint_guide_content)
      expect(content).to include("Rhino Blueprint")
      expect(content).to include("Quick Start")
      expect(content).to include("Valid Column Types")
    end
  end

  # ------------------------------------------------------------------
  # install_ai_skill
  # ------------------------------------------------------------------

  describe "#install_ai_skill" do
    let(:installer) { instance_double(Rhino::Commands::SkillInstaller) }

    before { allow(Rhino::Commands::SkillInstaller).to receive(:new).and_return(installer) }

    it "installs the skill for the chosen tools" do
      allow(command).to receive(:multi_select).and_return(["claude"])
      expect(installer).to receive(:install).with(tmp_root, ["claude"]).and_return([".claude/skills/rhino"])

      command.send(:install_ai_skill)

      expect(command).to have_received(:say).with(/installed in \.claude\/skills\/rhino/, :green)
    end

    it "downloads nothing when no tool is chosen" do
      allow(command).to receive(:multi_select).and_return([])
      expect(installer).not_to receive(:install)

      command.send(:install_ai_skill)
    end

    it "does not fail the wizard when the download fails" do
      allow(command).to receive(:multi_select).and_return(["claude"])
      allow(installer).to receive(:install).and_raise(SocketError, "no network")

      expect { command.send(:install_ai_skill) }.not_to raise_error
      expect(command).to have_received(:say).with(/Could not download the Rhino skill: no network/, :yellow)
    end
  end
end
