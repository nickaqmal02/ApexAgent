# KaizeNotch sharing: AWS stack

Everything for "Share my report" (design: `docs/architecture/share-v1-architecture.html`):
Lambda Function URL (`lambda/handler.py`), DynamoDB `share_keys`, private S3 bucket, CloudFront with
Origin Access Control, 14-day logs, optional $20 budget alert. Region: ap-southeast-1 (Singapore).
Nothing bills while idle; `cdk destroy` removes all of it.

## Test locally (no AWS)

```
python3 -m unittest discover -s cloud/tests     # 9 API tests with in-memory fakes
cd cloud && npx -y aws-cdk@2.1148.0 synth -q     # builds the CloudFormation template only
```

## One-time: let nick-aerocare deploy (as the account admin)

`nick-aerocare` cannot create stacks or roles, on purpose. Give it the smallest power that works:

1. **Bootstrap CDK once** (creates the deploy roles CDK uses). In the AWS console, signed in as the
   admin, open **CloudShell** in **ap-southeast-1** and run:
   ```
   npx -y aws-cdk@2.1148.0 bootstrap aws://480805755761/ap-southeast-1
   ```
2. **Let nick-aerocare use those roles**: IAM → Users → nick-aerocare → Add permissions → Create inline
   policy → JSON → paste `cloud/iam/nick-aerocare-cdk-deploy.json` → name it `cdk-deploy`.
   (It only allows assuming the `cdk-hnb659fds-*` roles in this account and region. CloudFormation then
   creates the resources with the bootstrap execution role.)

## Deploy (as nick-aerocare, from this folder)

```
cd cloud
python3 -m venv .venv && .venv/bin/pip install -r requirements.txt   # first time only
npx -y aws-cdk@2.1148.0 diff
npx -y aws-cdk@2.1148.0 deploy -c alertEmail=you@example.com
```

The first deploy takes about 5-10 minutes (CloudFront). It prints:
- `ApiUrl`  → put it in `defaultShareAPI` in `Sources/KaizeNotch/main.swift`, then release KaizeNotch
- `SiteUrl` → where shared reports live, e.g. `https://dxxxx.cloudfront.net/r/<shareId>`

## Smoke test after deploying

```
API=<ApiUrl without the trailing slash>
curl -s -X POST $API/register -d '{}'                     # → shareId, secret, url
kaizenotch --report-json --shared > /tmp/r.json           # this Mac's report, without sessions
curl -s -X PUT $API/report -H "Authorization: Bearer <secret>" -H "X-Share-Id: <shareId>" \
     -H "Content-Type: application/json" --data-binary @/tmp/r.json
open "<url>"                                              # the page
curl -s -X POST $API/stop -H "Authorization: Bearer <secret>" -H "X-Share-Id: <shareId>" -d '{}'
```

Or test the app without changing the code: `KAIZENOTCH_API=<ApiUrl> kaizenotch`, then menu-bar icon →
Share My Report on the Web.

## Remove everything

```
npx -y aws-cdk@2.1148.0 destroy
```

## Accounts and the People list (optional for users)

- **Accounts** live in a Cognito user pool (`Accounts`): username, email, password. The apps talk to
  Cognito directly with the public client id (`UserPoolClientId` in the deploy output). The pool is
  kept on `cdk destroy`.
- **People**: `PUT /people/me {show}` puts a signed-in person in the list or removes them (the row is
  deleted), `PUT /people/now` saves what they are doing (state, category label and colour, time left,
  and the activity's name only if the person's app sends it: a switch in the app, one line of at most
  40 characters, always shown as text), `GET /people` is the public list. The web page is `<SiteUrl>/people`; it
  reads `/api/people` through CloudFront, which keeps each answer for 5 seconds.
- **Who sees someone** (like a messaging app's "last seen"): private (`{show: false}`: no row),
  selected (`{show: true, audience: "selected", allow: [usernames]}`, at most 50) or anyone
  (`audience: "anyone"`). The public list and the web page hold only "anyone" people. `GET /people`
  with a log in is that person's own view: it adds the people who selected them, and is never cached.
  Only someone a person is shown to can nudge them (a nudge is two numbers: which of the fixed messages
  and which of the fixed sounds); a nudge from a "selected" sender is seen by the
  one nudged, not by the public.
- **Own words and an own sound in a nudge** reach only someone who allowed them (`PUT /people/me`
  with `custom: true`; off until they say so; anyone else answers 403), and only that person sees or
  hears them: the public list never holds them. Words are one line of at most 60 characters. A sound
  is put with `PUT /people/voice {wav}` and must be exactly what the apps make (WAV, mono, 16 bit,
  16 kHz, at most 5 seconds). One per account, in `voices/<random id>.wav`; a new one or
  `DELETE /people/voice` removes the old file. `GET /people/voice` gives the one nudged the sound
  on their own row for ten minutes.
- **A new username**: `PUT /people/name {username}` (and `DELETE /people/name` to go back). Cognito
  cannot change a username, so the account keeps its first one (it still logs in with it, or with
  the email) and the name people see is kept in the `People` table: `owner / <account>` says what an
  account is called now, `name / <new name>` says who holds a name. A name is refused if an account
  or another person holds it; sign-up refuses such names too (`CheckUsername` reads the table). A
  name someone gives up stays theirs for 30 days. One change a minute. The person's row in the list
  moves to the new name. "Selected" lists that other people typed are not rewritten.
- **Removing someone** (an offensive username, for example): delete the user in the Cognito console,
  then their row in the `People` table.
- Cognito's own email sender is used: at most 50 emails a day (sign-up and password codes).
