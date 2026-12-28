# frozen_string_literal: true

require "rhino/version"
require "rhino/configuration"
require "rhino/auth_rejected"
require "rhino/scope_not_allowed_error"
require "rhino/invalid_scope_arguments_error"
require "rhino/invalid_computed_attribute_arguments_error"
require "rhino/configuration_error"
require "rhino/argument_binder"
require "rhino/scope_spec"
require "rhino/computed_attribute_spec"
require "rhino/missing_tenant_context"
require "rhino/auth_hooks"
require "rhino/group_membership"
require "rhino/resource_scope"
require "rhino/scopes_to_organization"
require "rhino/resource_request"
require "rhino/context"
require "rhino/query"
require "rhino/routing/domain_constraint"
require "rhino/routing/route_group_validator"
require "rhino/middleware/resolve_organization_from_route"
require "rails"
# Holds the current user, organization and route group for the request. A gem's
# own dependencies are not loaded by Bundler.require, and without it the
# organization scope does not filter. Must come after "rails": only then does
# request_store also load the middleware that empties the store between requests.
require "request_store"
require "request_store/railtie"
require "rhino/engine"

module Rhino
  class << self
    def configure
      yield(configuration)
    end

    def configuration
      @configuration ||= Configuration.new
    end

    alias_method :config, :configuration

    def reset_configuration!
      @configuration = Configuration.new
    end
  end
end
