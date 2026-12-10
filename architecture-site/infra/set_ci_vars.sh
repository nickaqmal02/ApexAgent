#!/bin/sh
# After `cdk deploy --outputs-file outputs.json`: tell the GitHub workflow where to upload.
# These are names and addresses, not secrets; the workflow logs in with the role, not a key.
set -eu
cd "$(dirname "$0")"
[ -f outputs.json ] || { echo "outputs.json is missing: run the deploy command in README.md first" >&2; exit 1; }
get() { python3 -c "import json,sys; print(json.load(open('outputs.json'))['KaizeNotchArchitecture'][sys.argv[1]])" "$1"; }
gh variable set ARCH_SITE_ROLE_ARN --body "$(get UploadRoleArn)"
gh variable set ARCH_SITE_BUCKET --body "$(get BucketName)"
gh variable set ARCH_SITE_DISTRIBUTION --body "$(get DistributionId)"
gh variable set ARCH_SITE_URL --body "$(get SiteUrl)"
echo "Done. The site: $(get SiteUrl)"
