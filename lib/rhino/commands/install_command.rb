# frozen_string_literal: true

require "rhino/commands/base_command"
require "rhino/commands/skill_installer"

module Rhino
  module Commands
    # Interactive setup wizard — mirrors Laravel `php artisan rhino:install` exactly.
    #
    # Usage: rails rhino:install
    class InstallCommand < BaseCommand
      def perform
        say ""
        say "+ Rhino :: Install :: Let's build something great +", :cyan
        say ""

        features = multi_select("Which features would you like to configure?") do |menu|
          menu.default 1
          menu.choice "Publish config & routes", "publish"
          menu.choice "Multi-tenant support (Organizations, Roles)", "multi_tenant"
          menu.choice "Audit trail (change logging)", "audit_trail"
        end

        test_framework = select("Which test framework do you use?") do |menu|
          menu.default 1
          menu.choice "RSpec", "rspec"
          menu.choice "Minitest", "minitest"
        end

        identifier_column = "id"
        roles = ["admin"]

        if features.include?("multi_tenant")
          identifier_column = ask("What column should be used to identify organizations?", default: "id")

          roles_input = ask("What roles should your app have?", default: "admin, editor, viewer")
          roles = (["admin"] + roles_input.split(",").map(&:strip)).uniq
        end

        say ""

        if features.include?("publish")
          task("Publishing config") { publish_config(test_framework) }
          task("Publishing routes") { publish_routes }
          task("Creating blueprint directory") { create_blueprint_directory }
        end

        if features.include?("publish") && !features.include?("multi_tenant")
          task("Enabling the default route group") { enable_default_route_group }
        end

        if features.include?("multi_tenant")
          task("Creating migrations") { create_multi_tenant_migrations }
          task("Creating models") { create_multi_tenant_models(roles) }
          task("Creating factories") { create_factories }
          task("Creating policies") { create_policies }
          task("Updating config") { update_config(identifier_column) }
          task("Creating seeders") do
            create_seeders(roles)
            update_seeds_file
          end
        end

        if features.include?("audit_trail")
          task("Creating audit trail migration") { create_audit_trail_migration }
        end

        say ""
        database_ready = run_post_install_steps(features)

        install_ai_skill

        say ""
        if database_ready
          say "Rhino installed successfully!", :green
        else
          say "The files are installed, but the database is not ready.", :red
          say "Fix the error above, then run: bin/rails db:migrate db:seed"
        end
        say ""

        print_next_steps(features)
      end

      private

      # ----------------------------------------------------------------
      # Publish
      # ----------------------------------------------------------------

      def publish_config(test_framework)
        template_path = File.expand_path("../../templates/rhino.rb", __FILE__)
        dest_path = Rails.root.join("config/initializers/rhino.rb")

        FileUtils.mkdir_p(File.dirname(dest_path))

        content = File.read(template_path)
        content = content.sub("# config.test_framework = 'rspec'", "config.test_framework = '#{test_framework}'")
        File.write(dest_path, content)
      end

      def publish_routes
        template_path = File.expand_path("../../templates/routes.rb", __FILE__)
        dest_path = Rails.root.join("config/routes/rhino.rb")

        FileUtils.mkdir_p(File.dirname(dest_path))
        FileUtils.cp(template_path, dest_path)
      end

      # ----------------------------------------------------------------
      # Multi-tenant
      # ----------------------------------------------------------------

      def create_multi_tenant_migrations
        migrations_path = Rails.root.join("db/migrate")
        FileUtils.mkdir_p(migrations_path)

        templates_dir = File.expand_path("../../templates/multi_tenant/migrations", __FILE__)

        # In dependency order: each one gets a later version than the previous.
        %w[create_users create_organizations create_roles create_user_roles create_org_role_permissions create_organization_invitations].each do |name|
          template = File.join(templates_dir, "#{name}.rb.erb")
          next unless File.exist?(template)

          content = ERB.new(File.read(template), trim_mode: "-").result(binding)
          File.write(migrations_path.join("#{next_migration_version}_#{name}.rb"), content)
        end
      end

      # A free 14-digit version, the only format Rails accepts. Several
      # migrations are written within one second, so it moves forward past the
      # versions already taken.
      def next_migration_version
        taken = Dir.glob(Rails.root.join("db/migrate/*.rb")).map { |file| File.basename(file)[/\A\d+/] }
        time = Time.now.utc
        time += 1 while taken.include?(time.strftime("%Y%m%d%H%M%S"))
        time.strftime("%Y%m%d%H%M%S")
      end

      def create_multi_tenant_models(roles)
        models_path = Rails.root.join("app/models")
        FileUtils.mkdir_p(models_path)

        templates_dir = File.expand_path("../../templates/multi_tenant/models", __FILE__)

        %w[user organization role user_role org_role_permission].each do |model|
          template = File.join(templates_dir, "#{model}.rb.erb")
          next unless File.exist?(template)

          content = ERB.new(File.read(template), trim_mode: "-").result_with_hash(roles: roles)
          File.write(models_path.join("#{model}.rb"), content)
        end
      end

      def create_factories
        factories_path = Rails.root.join("spec/factories")
        FileUtils.mkdir_p(factories_path)

        templates_dir = File.expand_path("../../templates/multi_tenant/factories", __FILE__)

        %w[users organizations roles user_roles].each do |factory|
          template = File.join(templates_dir, "#{factory}.rb.erb")
          next unless File.exist?(template)

          content = ERB.new(File.read(template), trim_mode: "-").result(binding)
          File.write(factories_path.join("#{factory}.rb"), content)
        end
      end

      def create_policies
        policies_path = Rails.root.join("app/policies")
        FileUtils.mkdir_p(policies_path)

        templates_dir = File.expand_path("../../templates/multi_tenant/policies", __FILE__)

        %w[organization_policy role_policy user_policy].each do |policy|
          template = File.join(templates_dir, "#{policy}.rb.erb")
          next unless File.exist?(template)

          content = ERB.new(File.read(template), trim_mode: "-").result(binding)
          File.write(policies_path.join("#{policy}.rb"), content)
        end
      end

      def update_config(identifier_column)
        config_path = Rails.root.join("config/initializers/rhino.rb")
        return unless File.exist?(config_path)

        content = File.read(config_path)

        # Set the organization identifier column, replacing the commented
        # example of a new config or the value of an existing one.
        content = content.sub(
          /^  # config\.multi_tenant = \{\n.*?^  # \}\n/m,
          "  config.multi_tenant = {\n    organization_identifier_column: \"id\"\n  }\n"
        )
        content = content.gsub(
          /^(?!\s*#)(.*organization_identifier_column: )["'][^"']*["']/,
          "\\1\"#{identifier_column}\""
        )

        # Add organization and role models
        unless content.include?("config.model :organizations")
          content = content.gsub(
            "# config.model :posts, 'Post'",
            "config.model :organizations, 'Organization'\n  config.model :roles, 'Role'\n  # config.model :posts, 'Post'"
          )
        end

        content = enable_route_group(
          content, :tenant,
          'config.route_group :tenant, prefix: ":organization", ' \
          "middleware: [Rhino::Middleware::ResolveOrganizationFromRoute], models: :all"
        )

        File.write(config_path, content)
      end

      # Without organizations, one group serves every registered model.
      def enable_default_route_group
        config_path = Rails.root.join("config/initializers/rhino.rb")
        return unless File.exist?(config_path)

        content = File.read(config_path)
        return if content.match?(/^\s*config\.route_group :/)

        File.write(
          config_path,
          enable_route_group(content, :default, "config.route_group :default, prefix: '', middleware: [], models: :all")
        )
      end

      # Put +line+ in place of the commented default group that closes the route
      # groups section. The same text also appears earlier, among the examples,
      # so only the last one counts. A group that is already active is kept.
      def enable_route_group(content, name, line)
        return content if content.match?(/^\s*config\.route_group :#{name}\b/)

        placeholder = "# config.route_group :default, prefix: '', middleware: [], models: :all"
        position = content.rindex(placeholder)
        return content.sub(/^end\s*\z/, "  #{line}\nend\n") unless position

        content.dup.tap { |updated| updated[position, placeholder.length] = line }
      end

      def create_seeders(roles)
        seeders_path = Rails.root.join("db/seeds")
        FileUtils.mkdir_p(seeders_path)

        templates_dir = File.expand_path("../../templates/multi_tenant/seeders", __FILE__)

        template = File.join(templates_dir, "role_seeder.rb.erb")
        if File.exist?(template)
          content = ERB.new(File.read(template), trim_mode: "-").result_with_hash(roles: roles)
          File.write(seeders_path.join("role_seeder.rb"), content)
        end

        template = File.join(templates_dir, "organization_seeder.rb.erb")
        if File.exist?(template)
          content = ERB.new(File.read(template), trim_mode: "-").result(binding)
          File.write(seeders_path.join("organization_seeder.rb"), content)
        end
      end

      # `rails db:seed` only runs db/seeds.rb, so it has to load the seeders.
      def update_seeds_file
        seeds_path = Rails.root.join("db/seeds.rb")
        content = File.exist?(seeds_path) ? File.read(seeds_path) : ""

        missing = %w[role_seeder organization_seeder].reject { |name| content.include?("seeds/#{name}") }
        return if missing.empty?

        content += "\n" unless content.empty? || content.end_with?("\n")
        content += "\n# Rhino: roles and the first organization\n"
        content += missing.map { |name| "load Rails.root.join(\"db/seeds/#{name}.rb\")\n" }.join

        File.write(seeds_path, content)
      end

      # ----------------------------------------------------------------
      # Audit trail
      # ----------------------------------------------------------------

      def create_audit_trail_migration
        migrations_path = Rails.root.join("db/migrate")
        FileUtils.mkdir_p(migrations_path)

        # Check for existing
        existing = Dir.glob(migrations_path.join("*_create_audit_logs.rb"))
        return unless existing.empty?

        template = File.expand_path("../../templates/audit_trail/create_audit_logs.rb.erb", __FILE__)
        if File.exist?(template)
          content = ERB.new(File.read(template), trim_mode: "-").result(binding)
          File.write(migrations_path.join("#{next_migration_version}_create_audit_logs.rb"), content)
        end
      end

      # ----------------------------------------------------------------
      # Post-install
      # ----------------------------------------------------------------

      # Returns false when a database step was asked for and failed.
      def run_post_install_steps(features)
        has_migrations = features.include?("multi_tenant") || features.include?("audit_trail")

        if has_migrations && yes?("Would you like to run migrations now?")
          return false unless run_rails("Running migrations", "db:migrate")
        end

        if features.include?("multi_tenant") && yes?("Would you like to seed the database?")
          return false unless run_rails("Seeding database", "db:seed")
        end

        true
      end

      # Run a rails command and report how it really ended.
      def run_rails(description, command)
        say "  → #{description}...", :cyan
        succeeded = system("bin/rails", command, chdir: Rails.root.to_s) == true
        say(succeeded ? "  ✓ #{description}" : "  ✗ #{description} failed", succeeded ? :green : :red)
        succeeded
      end

      def print_next_steps(features)
        say "Remaining steps:", :yellow
        say ""

        step = 1

        if features.include?("audit_trail")
          say "  #{step}. Add Rhino::HasAuditTrail concern to your models:"
          say "     include Rhino::HasAuditTrail"
          step += 1
        end

        if features.include?("multi_tenant")
          say "  #{step}. Create your first user, with a role in an organization (UserRole)"
          say "     and what that role may do there (OrgRolePermission)."
          say "     The generated User model already includes Rhino::HasPermissions."
          step += 1
        end

        say ""
      end

      # ----------------------------------------------------------------
      # Blueprint directory
      # ----------------------------------------------------------------

      def create_blueprint_directory
        bp_dir = Rails.root.join(".rhino", "blueprints")
        FileUtils.mkdir_p(bp_dir)

        guide_path = bp_dir.join("..", "BLUEPRINT.md")
        unless File.exist?(guide_path)
          File.write(guide_path, blueprint_guide_content)
        end
      end

      def blueprint_guide_content
        <<~MD
          # Rhino Blueprint — AI Guide

          Use this file to teach AI assistants how to generate valid YAML blueprint files.

          ## Quick Start

          1. Create `_roles.yaml` in `.rhino/blueprints/` with your role definitions
          2. Create `{model_slug}.yaml` for each model
          3. Run `rails rhino:blueprint` to generate all files

          ## Roles Format

          ```yaml
          roles:
            owner:
              name: Owner
              description: "Full access"
            viewer:
              name: Viewer
              description: "Read-only"
          ```

          ## Model Format

          ```yaml
          model: Contract
          slug: contracts

          options:
            belongs_to_organization: true
            soft_deletes: true

          columns:
            title:
              type: string
              filterable: true

          permissions:
            owner:
              actions: [index, show, store, update, destroy]
              show_fields: "*"
              create_fields: "*"
              update_fields: "*"
          ```

          ## Valid Column Types
          string, text, integer, bigInteger, boolean, date, datetime, timestamp, decimal, float, json, uuid, foreignId

          ## Valid Actions
          index, show, store, update, destroy, trashed, restore, forceDelete
        MD
      end

      # ----------------------------------------------------------------
      # AI Skill
      # ----------------------------------------------------------------

      def install_ai_skill
        say ""

        tools = multi_select("Install the Rhino AI skill for which tools? (select none to skip)") do |menu|
          menu.default 1
          menu.choice "Claude Code (.claude/skills/rhino)", "claude"
          menu.choice "Cursor, Codex and others (.agents/skills/rhino)", "agents"
        end

        return if tools.empty?

        directories = SkillInstaller.new.install(Rails.root, tools)

        say "  Rhino skill installed in #{directories.join(' and ')}.", :green
        say "  Open your AI assistant here and type /rhino (in Codex, $rhino)."
      rescue StandardError => e
        say "  Could not download the Rhino skill: #{e.message}", :yellow
        say "  Everything else is installed. Get the skill at https://rhino-project.org"
      end
    end
  end
end
