# frozen_string_literal: true

module Rhino
  # Invitation management controller — mirrors Laravel InvitationController exactly.
  #
  # Endpoints:
  #   GET    /api/{org}/invitations
  #   POST   /api/{org}/invitations
  #   POST   /api/{org}/invitations/:id/resend
  #   DELETE /api/{org}/invitations/:id
  #   POST   /api/invitations/accept   (public)
  class InvitationsController < ActionController::API
    include Pundit::Authorization

    # What a response shows of the person who sent the invitation. An allow
    # list, so that no password digest or token of theirs is ever included.
    INVITER_ATTRIBUTES = %w[id name email].freeze

    rescue_from Pundit::NotAuthorizedError do |_exception|
      render json: { message: "This action is unauthorized." }, status: :forbidden
    end

    before_action :authenticate_user!, except: [:accept]
    before_action :set_organization, except: [:accept]

    # GET /api/{org}/invitations
    def index
      authorize organization_invitation, :index?, policy_class: InvitationPolicy

      status = params[:status] || "all"

      query = OrganizationInvitation
                .where(organization_id: current_organization.id)
                .includes(:organization, :role, :inviter)

      case status
      when "pending"
        query = query.pending
      when "expired"
        query = query.expired
      when "all"
        # no filter
      else
        query = query.where(status: status)
      end

      render json: query.order(created_at: :desc)
    end

    # POST /api/{org}/invitations
    def create
      authorize organization_invitation, :create?, policy_class: InvitationPolicy

      errors = {}
      errors[:email] = ["The email field is required."] if params[:email].blank?
      if params[:role_id].blank?
        errors[:role_id] = ["The role_id field is required."]
      elsif (role_class = "Role".safe_constantize) && !role_class.exists?(id: params[:role_id])
        errors[:role_id] = ["The selected role_id is invalid."]
      end

      unless errors.empty?
        return render json: { errors: errors }, status: :unprocessable_entity
      end

      email = params[:email].to_s.strip
      role_id = params[:role_id]
      route_group = params[:route_group].presence

      # The public group is never auth-enabled — it cannot be invited into.
      if route_group.to_s == "public"
        return render json: { message: "Cannot invite into the public group" }, status: :unprocessable_entity
      end

      # When group-membership enforcement is on, the inviter must themselves be
      # a member of the target group (GROUP_AUTH_DESIGN.md §8).
      if route_group.present? && membership_enforced?
        unless Rhino::GroupMembership.member?(current_user, route_group, current_organization)
          return render json: { message: "You are not a member of this group" }, status: :forbidden
        end
      end

      # Check if user already exists and is in organization
      user_class = "User".safe_constantize
      if user_class
        existing_user = user_class.find_by(email: email)
        if existing_user&.respond_to?(:organizations)
          if existing_user.organizations.exists?(id: current_organization.id)
            return render json: { message: "User is already a member of this organization" }, status: :unprocessable_entity
          end
        end
      end

      # Check for existing pending invitation
      existing_invitation = OrganizationInvitation
                              .where(email: email, organization_id: current_organization.id, status: "pending")
                              .where("expires_at IS NULL OR expires_at > ?", Time.current)
                              .first

      if existing_invitation
        return render json: { message: "A pending invitation already exists for this email" }, status: :unprocessable_entity
      end

      # Create invitation. Non-tenant groups (e.g. :admin, :driver) have no
      # organization, so a non-tenant invite must store organization_id = nil —
      # matching the nullable membership row that accept! will create. Only the
      # tenant group (and the legacy no-group invite) carries the current org.
      invitation_org_id =
        if route_group.present? && !Rhino.config.group_is_tenant?(route_group)
          nil
        else
          current_organization.id
        end

      invitation_attrs = {
        organization_id: invitation_org_id,
        email: email,
        role_id: role_id,
        invited_by: current_user.id
      }
      if route_group.present? && OrganizationInvitation.column_names.include?("route_group")
        invitation_attrs[:route_group] = route_group
      end

      invitation = OrganizationInvitation.create!(invitation_attrs)

      # Send notification email
      send_invitation_email(invitation)

      render json: invitation.as_json(include: { organization: {}, role: {}, inviter: { only: inviter_attributes } }), status: :created
    end

    # POST /api/{org}/invitations/:id/resend
    def resend
      invitation = OrganizationInvitation
                     .where(id: params[:id], organization_id: current_organization.id)
                     .first!

      authorize invitation, :update?, policy_class: InvitationPolicy

      unless invitation.status == "pending"
        return render json: { message: "Only pending invitations can be resent" }, status: :unprocessable_entity
      end

      # Update expiration
      days = Rhino.config.invitations[:expires_days] || 7
      invitation.update!(expires_at: days.days.from_now)

      # Resend notification email
      send_invitation_email(invitation)

      render json: {
        message: "Invitation resent successfully",
        invitation: invitation.as_json(include: { organization: {}, role: {}, inviter: { only: inviter_attributes } })
      }
    end

    # DELETE /api/{org}/invitations/:id
    def cancel
      invitation = OrganizationInvitation
                     .where(id: params[:id], organization_id: current_organization.id)
                     .first!

      authorize invitation, :destroy?, policy_class: InvitationPolicy

      unless invitation.status == "pending"
        return render json: { message: "Only pending invitations can be cancelled" }, status: :unprocessable_entity
      end

      invitation.update!(status: "cancelled")

      render json: { message: "Invitation cancelled successfully" }
    end

    # POST /api/invitations/accept (public route)
    def accept
      if params[:token].blank?
        return render json: { errors: { token: ["The token field is required."] } }, status: :unprocessable_entity
      end

      invitation = OrganizationInvitation.find_by(token: params[:token], status: "pending")

      unless invitation
        return render json: { message: "Invalid or expired invitation token" }, status: :not_found
      end

      if invitation.expired?
        invitation.update!(status: "expired")
        return render json: { message: "This invitation has expired" }, status: :unprocessable_entity
      end

      # Check if user is authenticated
      user = resolve_current_user

      unless user
        return render json: {
          invitation: invitation.as_json(include: { organization: {}, role: {} }),
          requires_registration: true,
          message: "Please register or login to accept this invitation"
        }, status: :ok
      end

      # User is authenticated, accept invitation
      if invitation.accept!(user)
        render json: {
          message: "Invitation accepted successfully",
          invitation: invitation.as_json(include: { organization: {}, role: {} }),
          organization: invitation.organization
        }, status: :ok
      else
        render json: { message: "Failed to accept invitation" }, status: :internal_server_error
      end
    end

    private

    # The policy decides by organization, so it needs a record that has one.
    def organization_invitation
      OrganizationInvitation.new(organization_id: current_organization.id)
    end

    def inviter_attributes
      INVITER_ATTRIBUTES & "User".safe_constantize.column_names
    end

    def authenticate_user!
      unless current_user
        render json: { message: "Unauthenticated." }, status: :unauthorized
      end
    end

    def current_user
      @current_user ||= resolve_current_user
    end

    def resolve_current_user
      token = request.headers["Authorization"]&.sub(/\ABearer /, "")
      return nil unless token

      user_class = "User".safe_constantize
      return nil unless user_class

      if user_class.respond_to?(:find_by_api_token)
        user_class.find_by_api_token(token)
      elsif user_class.column_names.include?("api_token")
        user_class.find_by(api_token: token)
      end
    end

    def set_organization
      # Try from middleware first, then resolve from route params
      @organization = request.env["rhino.organization"]
      return if @organization

      org_class = "Organization".safe_constantize
      column = Rhino.config.multi_tenant[:organization_identifier_column] || "id"
      organization = org_class&.find_by(column => params[:organization]) if params[:organization].present?

      # The same answer whether it does not exist or the user is not in it, as
      # on the resource endpoints.
      unless organization && belongs_to_organization?(organization)
        return render json: { message: "Organization not found" }, status: :not_found
      end

      @organization = organization
      request.env["rhino.organization"] = organization
      RequestStore.store[:rhino_organization] = organization if defined?(RequestStore)
    end

    def belongs_to_organization?(organization)
      return true unless current_user.respond_to?(:user_roles)

      current_user.user_roles.exists?(organization_id: organization.id)
    end

    def current_organization
      @organization
    end

    def membership_enforced?
      Rhino.config.respond_to?(:enforce_group_membership?) && Rhino.config.enforce_group_membership?
    end

    def send_invitation_email(invitation)
      mailer_class = "Rhino::InvitationMailer".safe_constantize
      mailer_class&.invite(invitation)&.deliver_later
    rescue StandardError => e
      Rails.logger.warn("Failed to send invitation email: #{e.message}")
    end
  end
end
