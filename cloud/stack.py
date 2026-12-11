"""All AWS parts of StudyNotch report sharing, in one stack (docs/architecture/share-v1-architecture.html).

Nothing here bills while idle: no servers, NAT, EKS or provisioned capacity.
`cdk destroy` removes everything, including the bucket's files, except the accounts (the user pool is
kept: people's logins must not vanish with a mistaken command).
"""
from pathlib import Path

from aws_cdk import (CfnOutput, Duration, RemovalPolicy, Stack, aws_budgets as budgets,
                     aws_cloudfront as cf, aws_cloudfront_origins as origins, aws_cognito as cognito,
                     aws_dynamodb as ddb,
                     aws_iam as iam, aws_lambda as lambda_, aws_logs as logs, aws_s3 as s3, aws_s3_deployment as s3deploy)
from constructs import Construct

HERE = Path(__file__).resolve().parent

# /r/<id>  -> the one report page; /people -> the people page; everything else unchanged.
# Runs at the edge, costs ~nothing.
REWRITE_JS = """
function handler(event) {
  var r = event.request;
  if (r.uri.indexOf('/r/') === 0) { r.uri = '/app/index.html'; }
  else if (r.uri === '/people' || r.uri === '/people/') { r.uri = '/app/people.html'; }
  return r;
}
"""


class ShareStack(Stack):
    def __init__(self, scope: Construct, cid: str, *, alert_email=None, reserve_concurrency=0, **kw):
        super().__init__(scope, cid, **kw)

        # Private bucket: app/index.html (the page) and data/<shareId>.json (one per user)
        bucket = s3.Bucket(self, "Reports",
                           block_public_access=s3.BlockPublicAccess.BLOCK_ALL,
                           encryption=s3.BucketEncryption.S3_MANAGED,
                           enforce_ssl=True,
                           versioned=False,
                           lifecycle_rules=[s3.LifecycleRule(prefix="data/", expiration=Duration.days(90))],
                           removal_policy=RemovalPolicy.DESTROY, auto_delete_objects=True)

        # One small row per link: shareId -> sha256(secret), createdAt, lastUpload, revoked.
        # The daily counters for new links live here too and carry expiresAt, so they clean themselves up.
        table = ddb.Table(self, "ShareKeys",
                          partition_key=ddb.Attribute(name="shareId", type=ddb.AttributeType.STRING),
                          billing_mode=ddb.BillingMode.PAY_PER_REQUEST,
                          time_to_live_attribute="expiresAt",
                          removal_policy=RemovalPolicy.DESTROY)

        # Accounts (optional for users): Cognito keeps the emails and passwords, never this stack's code.
        # Sign in with the username or the email; the email is confirmed with a code and resets a password.
        presignup = lambda_.Function(self, "CheckUsername",
                                     runtime=lambda_.Runtime.PYTHON_3_12, architecture=lambda_.Architecture.ARM_64,
                                     handler="handler.pre_signup", code=lambda_.Code.from_asset(str(HERE / "lambda")),
                                     memory_size=128, timeout=Duration.seconds(5),
                                     log_retention=logs.RetentionDays.TWO_WEEKS)
        pool = cognito.UserPool(self, "Accounts",
                                self_sign_up_enabled=True,
                                sign_in_aliases=cognito.SignInAliases(username=True, email=True),
                                sign_in_case_sensitive=False,
                                auto_verify=cognito.AutoVerifiedAttrs(email=True),
                                standard_attributes=cognito.StandardAttributes(
                                    email=cognito.StandardAttribute(required=True, mutable=True)),
                                password_policy=cognito.PasswordPolicy(min_length=8, require_lowercase=True,
                                                                       require_digits=True, require_uppercase=False,
                                                                       require_symbols=False),
                                account_recovery=cognito.AccountRecovery.EMAIL_ONLY,
                                user_verification=cognito.UserVerificationConfig(
                                    email_subject="Your KaizeNotch code",
                                    email_body="Your KaizeNotch code is {####}. Type it into KaizeNotch to finish.",
                                    email_style=cognito.VerificationEmailStyle.CODE),
                                lambda_triggers=cognito.UserPoolTriggers(pre_sign_up=presignup),
                                removal_policy=RemovalPolicy.RETAIN)
        # The apps talk to Cognito directly (public client, no secret). A wrong name and a wrong password
        # get the same answer, so nobody can test which usernames exist.
        client = pool.add_client("Apps",
                                 generate_secret=False,
                                 disable_o_auth=True,   # no hosted login page: the apps have their own form
                                 auth_flows=cognito.AuthFlow(user_password=True, user_srp=True),
                                 prevent_user_existence_errors=True,
                                 enable_token_revocation=True,
                                 access_token_validity=Duration.hours(1), id_token_validity=Duration.hours(1),
                                 refresh_token_validity=Duration.days(365))

        # Who chose to be shown, and what each is doing now. A row exists only while its owner wants it.
        people = ddb.Table(self, "People",
                           partition_key=ddb.Attribute(name="room", type=ddb.AttributeType.STRING),
                           sort_key=ddb.Attribute(name="user", type=ddb.AttributeType.STRING),
                           billing_mode=ddb.BillingMode.PAY_PER_REQUEST,
                           removal_policy=RemovalPolicy.DESTROY)

        # Public front door; reads the bucket through Origin Access Control (bucket stays private)
        rewrite = cf.Function(self, "RewriteShareLinks", code=cf.FunctionCode.from_inline(REWRITE_JS),
                              runtime=cf.FunctionRuntime.JS_2_0)
        dist = cf.Distribution(self, "Site",
                               default_behavior=cf.BehaviorOptions(
                                   origin=origins.S3BucketOrigin.with_origin_access_control(bucket),
                                   viewer_protocol_policy=cf.ViewerProtocolPolicy.REDIRECT_TO_HTTPS,
                                   cache_policy=cf.CachePolicy.CACHING_OPTIMIZED,   # follows each object's Cache-Control
                                   function_associations=[cf.FunctionAssociation(
                                       function=rewrite, event_type=cf.FunctionEventType.VIEWER_REQUEST)]),
                               price_class=cf.PriceClass.PRICE_CLASS_200,   # includes Asia
                               comment="StudyNotch shared reports")
        site_url = f"https://{dist.distribution_domain_name}"

        # The page itself: a day at the edge (new deploys invalidate it), but only a minute in browsers,
        # so people who opened a link before get a new version of the page without a hard refresh
        s3deploy.BucketDeployment(self, "Page", sources=[s3deploy.Source.asset(str(HERE / "site"))],
                                  destination_bucket=bucket, distribution=dist, distribution_paths=["/app/*"],
                                  cache_control=[s3deploy.CacheControl.from_string("public, max-age=60, s-maxage=86400")],
                                  prune=False)   # never delete users' data/ files

        # The API: one function, a few routes, behind a Function URL (no API Gateway)
        log_group = logs.LogGroup(self, "ApiLogs", retention=logs.RetentionDays.TWO_WEEKS,
                                  removal_policy=RemovalPolicy.DESTROY)
        fn = lambda_.Function(self, "ShareApi",
                              runtime=lambda_.Runtime.PYTHON_3_12, architecture=lambda_.Architecture.ARM_64,
                              handler="handler.handler", code=lambda_.Code.from_asset(str(HERE / "lambda")),
                              memory_size=256, timeout=Duration.seconds(15), log_group=log_group,
                              reserved_concurrent_executions=reserve_concurrency or None,
                              environment={"TABLE": table.table_name, "BUCKET": bucket.bucket_name, "SITE_URL": site_url,
                                           "PEOPLE_TABLE": people.table_name})
        # Least privilege: only these actions, only here
        table.grant(fn, "dynamodb:GetItem", "dynamodb:PutItem", "dynamodb:UpdateItem")
        people.grant(fn, "dynamodb:GetItem", "dynamodb:PutItem", "dynamodb:UpdateItem", "dynamodb:DeleteItem", "dynamodb:Query")
        # A change of username: is the new name some account's own? (reading one user, nothing else)
        fn.add_environment("USER_POOL_ID", pool.user_pool_id)
        pool.grant(fn, "cognito-idp:AdminGetUser")
        # ...and sign-up refuses a name that someone took by changing theirs
        presignup.add_environment("PEOPLE_TABLE", people.table_name)
        people.grant(presignup, "dynamodb:GetItem")
        bucket.grant_put(fn, "data/*")
        bucket.grant_delete(fn, "data/*")
        # people's own nudge sounds: written, handed only to the one nudged, removed
        bucket.grant_put(fn, "voices/*")
        bucket.grant_delete(fn, "voices/*")
        fn.add_to_role_policy(iam.PolicyStatement(actions=["s3:GetObject"],
                                                  resources=[bucket.arn_for_objects("voices/*")]))
        url = fn.add_function_url(auth_type=lambda_.FunctionUrlAuthType.NONE)   # the secret is checked in code
        # Since Oct 2025 a public Function URL also needs lambda:InvokeFunction for "*"; this aws-cdk-lib
        # version only adds InvokeFunctionUrl. The condition limits it to calls that come through the URL.
        invoke = lambda_.CfnPermission(self, "InvokeViaUrl", action="lambda:InvokeFunction",
                                       function_name=fn.function_arn, principal="*")
        invoke.add_property_override("InvokedViaFunctionUrl", True)

        # The people page asks for the list through CloudFront (same address as the page, so the browser
        # needs no special permission), and CloudFront keeps each answer for 5 seconds: a thousand open
        # pages cost one function call every 5 seconds, not a thousand. Reading only (GET).
        # It is a second, tiny function that can only read that table: the main one needs the site's
        # address (for new links), so putting the main one behind the site would be a circle.
        reader = lambda_.Function(self, "PeopleList",
                                  runtime=lambda_.Runtime.PYTHON_3_12, architecture=lambda_.Architecture.ARM_64,
                                  handler="handler.people_public", code=lambda_.Code.from_asset(str(HERE / "lambda")),
                                  memory_size=256, timeout=Duration.seconds(10), log_group=log_group,
                                  reserved_concurrent_executions=reserve_concurrency or None,
                                  environment={"PEOPLE_TABLE": people.table_name})
        people.grant(reader, "dynamodb:Query")
        reader_url = reader.add_function_url(auth_type=lambda_.FunctionUrlAuthType.NONE)
        reader_invoke = lambda_.CfnPermission(self, "InvokePeopleListViaUrl", action="lambda:InvokeFunction",
                                              function_name=reader.function_arn, principal="*")
        reader_invoke.add_property_override("InvokedViaFunctionUrl", True)
        dist.add_behavior("/api/people", origins.FunctionUrlOrigin(reader_url),
                          viewer_protocol_policy=cf.ViewerProtocolPolicy.HTTPS_ONLY,
                          allowed_methods=cf.AllowedMethods.ALLOW_GET_HEAD,
                          cache_policy=cf.CachePolicy(self, "PeopleCache", min_ttl=Duration.seconds(0),
                                                      default_ttl=Duration.seconds(5), max_ttl=Duration.seconds(5),
                                                      comment="KaizeNotch people list: 5 seconds"),
                          origin_request_policy=cf.OriginRequestPolicy.ALL_VIEWER_EXCEPT_HOST_HEADER)

        # Email at 25% and 100% of $20 a month (only when an address is given at deploy time)
        if alert_email:
            budgets.CfnBudget(self, "Budget",
                              budget=budgets.CfnBudget.BudgetDataProperty(
                                  budget_type="COST", time_unit="MONTHLY",
                                  budget_limit=budgets.CfnBudget.SpendProperty(amount=20, unit="USD")),
                              notifications_with_subscribers=[
                                  budgets.CfnBudget.NotificationWithSubscribersProperty(
                                      notification=budgets.CfnBudget.NotificationProperty(
                                          comparison_operator="GREATER_THAN", notification_type="ACTUAL",
                                          threshold=pct, threshold_type="PERCENTAGE"),
                                      subscribers=[budgets.CfnBudget.SubscriberProperty(
                                          subscription_type="EMAIL", address=alert_email)])
                                  for pct in (25, 100)])

        CfnOutput(self, "ApiUrl", value=url.url, description="Put this in defaultShareAPI (Sources/KaizeNotch/main.swift)")
        CfnOutput(self, "SiteUrl", value=site_url)
        CfnOutput(self, "BucketName", value=bucket.bucket_name)
        CfnOutput(self, "PeopleUrl", value=f"{site_url}/people", description="The public page of people who chose to be shown")
        CfnOutput(self, "UserPoolId", value=pool.user_pool_id)
        CfnOutput(self, "UserPoolClientId", value=client.user_pool_client_id,
                  description="The apps sign people in with this (it is not a secret)")
