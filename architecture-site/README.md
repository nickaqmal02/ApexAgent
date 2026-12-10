# KaizeNotch architecture site

One public page that shows how KaizeNotch works: the Mac and Windows apps, the AWS stack behind
sharing, accounts and People (with the AWS service icons), and how it all ships. Choose a flow
("Send a nudge") to follow it step by step, or select a part to read what it does.

```
architecture-site/
  site/        the page: index.html, style.css, app.js, data.js (everything the diagrams show), icons/
  check.js     checks the page before it is uploaded
  infra/       the AWS parts (CDK): a private S3 bucket, CloudFront, and the role GitHub uploads with
```

## Look at it on this Mac

```
open architecture-site/site/index.html
```

## Change it

Everything the diagrams show is in `site/data.js`: the parts, the arrows, the flows and their words.
Then:

```
node architecture-site/check.js
```

## Put it on AWS (once)

It uses the Python environment of `cloud/` (`cloud/.venv`), and the account must already be
bootstrapped for CDK (it is, for the share stack).

```
cd architecture-site/infra
npx -y aws-cdk@2.1148.0 deploy --outputs-file outputs.json
./set_ci_vars.sh
```

The first command creates the bucket, CloudFront and the upload role, uploads the page, and prints
`SiteUrl`: the address to open from anywhere. The second tells the GitHub workflow where to upload
(four repository variables; they are names and addresses, not secrets).

If the deploy fails with "Provider with url https://token.actions.githubusercontent.com already
exists", the account already trusts GitHub. Find that provider's ARN (IAM → Identity providers) and
deploy with it:

```
npx -y aws-cdk@2.1148.0 deploy --outputs-file outputs.json -c githubOidcProviderArn=<the ARN>
```

`githubSubject` in `infra/cdk.json` is how GitHub names this repository when it logs in (with the
owner's and repository's permanent ids, so a renamed or re-created repository cannot pass for it).
It is what this command prints as `sub_claim_prefix`:

```
gh api repos/nickaqmal02/ApexAgent/actions/oidc/customization/sub
```

A known provider ARN can be kept in `infra/cdk.context.json` (not committed) as
`{"githubOidcProviderArn": "<the ARN>"}`, so later deploys need no `-c`.

## After that: every change uploads itself

`.github/workflows/architecture-site.yml`:

- **Every pull request and push** that touches this folder: the scripts are parsed and `check.js` runs.
- **On main:** the files are synced to the bucket, CloudFront is refreshed, and the workflow checks
  that the page answers with its security headers.

GitHub logs in with a short-lived role. Only the main branch of this repository may use it, and it
can only change this bucket's files and refresh this distribution. No AWS key is stored in GitHub.

## Security

- The bucket is private; only CloudFront reads it. HTTPS only.
- The page loads only its own files (Content-Security-Policy: no inline script or style, nothing from
  other sites), and `check.js` refuses anything that would break that.
- `check.js` also refuses account ids, email addresses and private addresses in the page.

## Remove it

```
cd architecture-site/infra
npx -y aws-cdk@2.1148.0 destroy
```

## Icons

The AWS icons are from the [AWS Architecture Icons](https://aws.amazon.com/architecture/icons/) set
(see `site/icons/NOTICE.txt`). AWS and its service names are trademarks of Amazon Web Services; this
site is not affiliated with or endorsed by AWS.
