#!/usr/bin/env python3
"""CDK app for the KaizeNotch architecture site. See architecture-site/README.md for the commands."""
import aws_cdk as cdk

from stack import ArchitectureSiteStack

app = cdk.App()
ArchitectureSiteStack(app, "KaizeNotchArchitecture",
                      env=cdk.Environment(region=app.node.try_get_context("region") or "ap-southeast-1"),
                      github_subject=app.node.try_get_context("githubSubject"),
                      github_oidc_provider_arn=app.node.try_get_context("githubOidcProviderArn"),
                      description="KaizeNotch architecture site: private S3 bucket, CloudFront, and a role GitHub uploads with")
app.synth()
