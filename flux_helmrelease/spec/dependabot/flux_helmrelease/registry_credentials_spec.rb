# typed: true
# frozen_string_literal: true

require "spec_helper"
require "dependabot/credential"
require "dependabot/flux_helmrelease/registry_credentials"

RSpec.describe Dependabot::FluxHelmrelease::RegistryCredentials do
  def credential(details)
    Dependabot::Credential.new({ "username" => "user", "password" => "secret" }.merge(details))
  end

  let(:helm_registry) { credential("type" => "helm_registry", "url" => "https://ghcr.io/stefanprodan") }
  let(:docker_registry) { credential("type" => "docker_registry", "registry" => "ghcr.io") }

  it "matches helm_registry credentials by URL prefix, ignoring the scheme" do
    expect(described_class.for([helm_registry], "oci://ghcr.io/stefanprodan/charts/podinfo")).to eq(helm_registry)
    expect(described_class.for([helm_registry], "https://ghcr.io/stefanprodan")).to eq(helm_registry)
    expect(described_class.for([helm_registry], "https://ghcr.io/stefanprodan-forks/charts")).to be_nil
    expect(described_class.for([helm_registry], "https://example.com/stefanprodan")).to be_nil
  end

  it "matches docker_registry credentials by host, for OCI charts only" do
    expect(described_class.for([docker_registry], "oci://ghcr.io/stefanprodan/charts/podinfo")).to eq(docker_registry)
    expect(described_class.for([docker_registry], "https://ghcr.io/charts")).to be_nil
    expect(described_class.for([docker_registry], "oci://quay.io/charts/podinfo")).to be_nil
  end

  it "ignores credentials without a username and password" do
    token_only = Dependabot::Credential.new({ "type" => "helm_registry", "url" => "https://ghcr.io", "token" => "t" })
    expect(described_class.for([token_only], "oci://ghcr.io/charts/podinfo")).to be_nil
  end
end
