# frozen_string_literal: true

require "spec_helper"
require "action_mailer"

RSpec.describe "Rhino::InvitationMailer" do
  # Loaded for this file only: the invitation controller sends email whenever the
  # class exists, and the other specs run without a Rails logger or job queue.
  before(:all) { load File.expand_path("../../lib/rhino/mailers/invitation_mailer.rb", __dir__) }
  after(:all) { Rhino.send(:remove_const, :InvitationMailer) }

  it "renders the email that ships with the gem" do
    org = Organization.create!(name: "Acme", slug: "acme-mail")
    role = Role.create!(name: "Editor", slug: "editor-mail", permissions: [])
    user = User.create!(name: "Ana", email: "ana@example.com")
    invitation = Rhino::OrganizationInvitation.create!(organization: org, role: role, invited_by: user.id, email: "new@example.com")

    mail = Rhino::InvitationMailer.invite(invitation)

    expect(mail.to).to eq(["new@example.com"])
    expect(mail.subject).to eq("You've been invited to join Acme")
    expect(mail.body.to_s).to include("Ana", "Editor", "/accept-invitation?token=#{invitation.token}")
  end
end
