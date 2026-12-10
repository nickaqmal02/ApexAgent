"""The AWS parts of the architecture site, in one stack.

A private bucket, CloudFront in front of it, and a role that a GitHub workflow of one repository's
main branch may borrow to upload the files (no AWS key is stored in GitHub).
Nothing here bills while idle. `cdk destroy` removes all of it.
"""
from pathlib import Path

from aws_cdk import (CfnOutput, Duration, RemovalPolicy, Stack, aws_cloudfront as cf,
                     aws_cloudfront_origins as origins, aws_iam as iam, aws_s3 as s3,
                     aws_s3_deployment as s3deploy)
from constructs import Construct

SITE = Path(__file__).resolve().parent.parent / "site"
GITHUB = "token.actions.githubusercontent.com"
# The page loads only its own files: no inline script or style, nothing from elsewhere.
CSP = ("default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self'; "
       "base-uri 'none'; form-action 'none'; frame-ancestors 'none'")
# A minute in browsers, a day at the edge (every upload refreshes the edge)
CACHE = "public, max-age=60, s-maxage=86400"


class ArchitectureSiteStack(Stack):
    def __init__(self, scope: Construct, cid: str, *, github_subject, github_oidc_provider_arn=None, **kw):
        super().__init__(scope, cid, **kw)

        bucket = s3.Bucket(self, "Files",
                           block_public_access=s3.BlockPublicAccess.BLOCK_ALL,
                           encryption=s3.BucketEncryption.S3_MANAGED,
                           enforce_ssl=True,
                           removal_policy=RemovalPolicy.DESTROY, auto_delete_objects=True)

        headers = cf.ResponseHeadersPolicy(
            self, "Headers", comment="KaizeNotch architecture site: security headers",
            security_headers_behavior=cf.ResponseSecurityHeadersBehavior(
                content_security_policy=cf.ResponseHeadersContentSecurityPolicy(
                    content_security_policy=CSP, override=True),
                content_type_options=cf.ResponseHeadersContentTypeOptions(override=True),
                frame_options=cf.ResponseHeadersFrameOptions(
                    frame_option=cf.HeadersFrameOption.DENY, override=True),
                referrer_policy=cf.ResponseHeadersReferrerPolicy(
                    referrer_policy=cf.HeadersReferrerPolicy.NO_REFERRER, override=True),
                strict_transport_security=cf.ResponseHeadersStrictTransportSecurity(
                    access_control_max_age=Duration.days(365), include_subdomains=True, override=True)))

        # Public front door; reads the bucket through Origin Access Control (the bucket stays private)
        dist = cf.Distribution(self, "Site",
                               default_root_object="index.html",
                               default_behavior=cf.BehaviorOptions(
                                   origin=origins.S3BucketOrigin.with_origin_access_control(bucket),
                                   viewer_protocol_policy=cf.ViewerProtocolPolicy.REDIRECT_TO_HTTPS,
                                   allowed_methods=cf.AllowedMethods.ALLOW_GET_HEAD,
                                   cache_policy=cf.CachePolicy.CACHING_OPTIMIZED,   # follows each file's Cache-Control
                                   response_headers_policy=headers),
                               # a missing file is "forbidden" from a private bucket: show the 404 page
                               error_responses=[cf.ErrorResponse(http_status=403, response_http_status=404,
                                                                 response_page_path="/404.html", ttl=Duration.minutes(5))],
                               price_class=cf.PriceClass.PRICE_CLASS_200,   # includes Asia
                               comment="KaizeNotch architecture site")

        # The first upload, so the page is there as soon as the stack is. After that the workflow uploads.
        s3deploy.BucketDeployment(self, "FirstUpload", sources=[s3deploy.Source.asset(str(SITE))],
                                  destination_bucket=bucket, distribution=dist, distribution_paths=["/*"],
                                  cache_control=[s3deploy.CacheControl.from_string(CACHE)])

        # GitHub proves which repository and branch a workflow runs from; AWS lends it this role for an
        # hour at most. An account has one such provider for GitHub: pass its ARN if there already is one.
        if github_oidc_provider_arn:
            provider_arn = github_oidc_provider_arn
        else:
            provider_arn = iam.CfnOIDCProvider(self, "GitHub", url=f"https://{GITHUB}",
                                               client_id_list=["sts.amazonaws.com"]).attr_arn
        role = iam.Role(self, "Upload",
                        assumed_by=iam.FederatedPrincipal(
                            provider_arn,
                            conditions={"StringEquals": {f"{GITHUB}:aud": "sts.amazonaws.com",
                                                         f"{GITHUB}:sub": f"{github_subject}:ref:refs/heads/main"}},
                            assume_role_action="sts:AssumeRoleWithWebIdentity"),
                        max_session_duration=Duration.hours(1),
                        description="GitHub workflow of the main branch: upload the architecture site")
        # Least privilege: this bucket's files and this distribution's cache, nothing else
        bucket.grant_read_write(role)
        role.add_to_policy(iam.PolicyStatement(
            actions=["cloudfront:CreateInvalidation", "cloudfront:GetInvalidation"],   # refresh, and wait for it
            resources=[f"arn:aws:cloudfront::{self.account}:distribution/{dist.distribution_id}"]))

        CfnOutput(self, "SiteUrl", value=f"https://{dist.distribution_domain_name}")
        CfnOutput(self, "BucketName", value=bucket.bucket_name)
        CfnOutput(self, "DistributionId", value=dist.distribution_id)
        CfnOutput(self, "UploadRoleArn", value=role.role_arn)
