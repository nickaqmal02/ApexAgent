"""share-api: the StudyNotch report-sharing API (one Lambda behind a Function URL).

Routes
  POST /register   -> {shareId, secret, url}       new link; stores only sha256(secret)
  PUT  /report     (Bearer secret, X-Share-Id)     saves data/<shareId>.json after checks
  PUT  /now        (Bearer secret, X-Share-Id)     saves data/<shareId>.now.json: what is running right now
  POST /stop       (Bearer secret, X-Share-Id)     revokes the link and deletes its JSON

People (accounts are optional; they live in a Cognito user pool, never here)
  GET  /people      (public)                       the people who chose to be shown, and what each is doing now
  GET  /people/me   (Bearer Cognito access token)  {username, show}
  PUT  /people/me   (Bearer Cognito access token)  {show: true|false}: appear in the list, or leave it
  PUT  /people/now  (Bearer Cognito access token)  what this person is doing now (only while shown);
                                                   "activity" (its name) only if their app sends it
  PUT  /people/name (Bearer Cognito access token)  {username}: a new username (DELETE: back to the first one)
  POST /people/nudge (Bearer Cognito access token) {to, kind, sound?, text?, voice?}: one of a few fixed messages,
                                                   with one of a few fixed sounds, to someone shown. "text" (own
                                                   words) and "voice" (own sound) only to someone who allows them
  PUT  /people/voice (Bearer Cognito access token) {wav: base64}: the caller's own sound (DELETE: remove it)
  GET  /people/voice (Bearer Cognito access token) {wav}: the sound of the nudge on the caller's own row
  The same routes also answer under /api/ (the web page asks through CloudFront, which adds that prefix).

Design notes (docs/architecture/share-v1-architecture.html):
- Report links need no account. The secret is the credential; the table keeps only its hash.
- People: who is asking is decided by Cognito (the access token is checked with Cognito itself), never by
  a name in the request. A person is in the People table only while they choose to be shown: leaving the
  list deletes the row. Only a username, a state, a category's label and colour, the activity's name
  (if its owner shows it) and times are stored.
- The S3 key comes from the verified share id, never from the request path.
- Only JSON with the report's top-level keys, under MAX_BYTES, is stored. Nobody can host HTML here.
- The session list is included only if the client sends it (an owner's choice), at most MAX_SESSIONS rows.
- New links are counted per internet address and per day (rows "limit#<day>#..." in the same table,
  removed by the table's expiry); the address itself is never stored, only a hash of it with the day.
"""
import base64
import hashlib
import hmac
import json
import os
import secrets
import string
import time

MAX_BYTES = 200_000
MAX_SESSIONS = 300
MIN_SECONDS_BETWEEN_UPLOADS = 10    # a tick shows on the web within seconds
# "Now" (what is running this moment): a tiny file the open page reads every few seconds
MIN_SECONDS_BETWEEN_NOW = 3
MAX_NOW_BYTES = 600
NOW_STATES = {"running", "paused", "break", "idle"}
ALLOWED_KEYS = {"subjects", "subjectCategory", "habits", "heat", "categories", "days", "bySubject",
                "totals", "sessions", "generated", "shared"}
REQUIRED_KEYS = {"habits", "heat", "categories", "totals"}
ID_ALPHABET = string.ascii_letters + string.digits
ID_LENGTH = 12   # 62^12 ≈ 3e21 possible ids
# New links per day: per internet address (a campus can share one, so not too tight) and in total.
# These bound what a script can cost; a real user registers once.
REGISTERS_PER_IP_PER_DAY = 20
REGISTERS_PER_DAY = 500

# People: the list is public, so it stays small and plain
PEOPLE_ROOM = "all"                 # one list for now (the partition key leaves room for groups later)
PEOPLE_MAX = 200
MIN_SECONDS_BETWEEN_PEOPLE_NOW = 3
STATUS_FIELDS = ("state", "updatedAt", "category", "activity", "color", "remaining", "planned")
ACTIVITY_MAX = 40                   # the activity's name, only if its owner's app sends it (their choice)
USERNAME_ALPHABET = set(string.ascii_letters + string.digits + "_")
USERNAME_MIN, USERNAME_MAX = 3, 20
# Nudges: a tap on someone in the list. The sender picks one of NUDGE_KINDS fixed messages (the apps
# hold the words). Own words and an own sound reach only someone who allowed them ("custom": off until
# they switch it on), and only they ever see or hear them.
AUDIENCES = ("anyone", "selected")   # who sees someone who is shown; "private" is simply not being shown
ALLOW_MAX = 50                      # how many people a "selected" list may name
NUDGE_KINDS = 4
NUDGE_SOUNDS = 6                    # ...and one of a few fixed sounds, also by number (the apps hold the sounds)
NUDGE_SECONDS_PER_PERSON = 30       # one person gets at most one nudge in this time, from anyone
NUDGE_SECONDS_PER_SENDER = 10       # and one sender waits this long between nudges
NUDGE_SHOWN_SECONDS = 600           # a nudge is in the list this long, then it is old news
# A new username: the account at Cognito keeps its first name for good (Cognito cannot change it), so the
# name people see is kept here, in the People table under two other "rooms" the list never reads:
#   name / <new name>       -> owner: the account that holds it (and "until" once it was given up)
#   owner / <account name>  -> name: what that account is called now
NAME_ROOM, OWNER_ROOM = "name", "owner"
NAME_HELD_SECONDS = 30 * 86400      # a name someone gave up stays theirs this long: nobody else can
                                    # take it at once and be mistaken for them (or seen by who selected them)
RENAME_SECONDS = 60                 # one account changes its name at most this often
TEXT_MAX = 60                       # a nudge's own words: one line
# A person's own sound: the app re-encodes whatever file was picked to exactly this, so nothing else is stored
VOICE_ROOM = "voice"                # People table: voice / <account> -> id (of the S3 object) and when
VOICE_RATE, VOICE_SECONDS = 16000, 5
VOICE_MAX = 44 + VOICE_RATE * 2 * VOICE_SECONDS
SECONDS_BETWEEN_VOICES = 10
TOKEN_CACHE_SECONDS = 300           # how long one warm function trusts a token it has already checked
TOKEN_CACHE_MAX = 500

_table = None
_s3 = None
_people = None
_idp = None
_tokens = {}                        # sha256(token) -> (username, checked at)


def clients():
    """boto3 clients, created on first use (tests replace them with fakes)."""
    global _table, _s3
    if _table is None:
        import boto3
        _table = boto3.resource("dynamodb").Table(os.environ["TABLE"])
        _s3 = boto3.client("s3")
    return _table, _s3


def people_clients():
    """The People table and the Cognito client, created on first use (tests replace them with fakes)."""
    global _people, _idp
    if _people is None:
        import boto3
        _people = boto3.resource("dynamodb").Table(os.environ["PEOPLE_TABLE"])
        _idp = boto3.client("cognito-idp")
    return _people, _idp


# On Lambda, get these ready while the function starts, not in the first request: starting has a full
# processor to itself, a request only the small share that comes with the function's memory (the
# first one after a quiet spell took over 3 seconds).
if os.environ.get("AWS_LAMBDA_FUNCTION_NAME"):
    if os.environ.get("TABLE"):
        clients()
    if os.environ.get("PEOPLE_TABLE"):
        people_clients()


def sha256(text):
    return hashlib.sha256(text.encode()).hexdigest()


def reply(status, body=None, cache="no-store"):
    return {"statusCode": status, "headers": {"Content-Type": "application/json", "Cache-Control": cache},
            "body": json.dumps(body if body is not None else {})}


def log(route, share_id, status, started):
    # One line per request; never the report content or the secret
    print(json.dumps({"route": route, "shareId": (share_id or "")[:4] + "…", "status": status,
                      "ms": round((time.time() - started) * 1000)}))


def handler(event, context=None):
    started = time.time()
    http = event.get("requestContext", {}).get("http", {})
    path = event.get("rawPath", "")
    if path.startswith("/api/"):          # through CloudFront
        path = path[len("/api"):]
    route = f'{http.get("method", "")} {path}'
    headers = {k.lower(): v for k, v in (event.get("headers") or {}).items()}
    share_id = headers.get("x-share-id", "")
    try:
        if route == "POST /register":
            res = register(http.get("sourceIp") or "unknown")
        elif route == "PUT /report":
            res = upload(event, headers, share_id)
        elif route == "PUT /now":
            res = now(event, headers, share_id)
        elif route == "POST /stop":
            res = stop(headers, share_id)
        elif route == "GET /people":
            res = people_for(headers)
        elif route == "GET /people/me":
            res = people_me(headers)
        elif route == "PUT /people/me":
            res = people_set(event, headers)
        elif route == "PUT /people/now":
            res = people_now(event, headers)
        elif route in ("PUT /people/name", "DELETE /people/name"):
            res = people_rename(event, headers, back=route.startswith("DELETE"))
        elif route == "PUT /people/voice":
            res = voice_set(event, headers)
        elif route == "DELETE /people/voice":
            res = voice_remove(headers)
        elif route == "GET /people/voice":
            res = voice_get(headers)
        elif route == "POST /people/nudge":
            res = people_nudge(event, headers)
        else:
            res = reply(404, {"error": "not found"})
    except Exception as e:   # never leak details to the client
        print(json.dumps({"route": route, "error": type(e).__name__}))
        res = reply(500, {"error": "internal"})
    log(route, share_id, res["statusCode"], started)
    return res


def is_conditional_failure(e):
    return type(e).__name__ == "ConditionalCheckFailedException" or "ConditionalCheckFailed" in str(e)


def allow(key, limit):
    """Counts one more against today's counter `key`; False once it has reached `limit`."""
    table, _ = clients()
    try:
        table.update_item(Key={"shareId": key},
                          UpdateExpression="SET expiresAt = :x ADD hits :one",
                          ConditionExpression="attribute_not_exists(hits) OR hits < :max",
                          ExpressionAttributeValues={":one": 1, ":max": limit, ":x": int(time.time()) + 2 * 86400})
        return True
    except Exception as e:
        if is_conditional_failure(e):
            return False
        raise


def register(ip):
    # Counter keys contain "#", which a share id never does, so they can never be used as a link
    day = time.strftime("%Y-%m-%d", time.gmtime())
    if not allow(f"limit#{day}#{sha256(day + ip)[:24]}", REGISTERS_PER_IP_PER_DAY) \
            or not allow(f"limit#{day}#all", REGISTERS_PER_DAY):
        return reply(429, {"error": "too many new links today"})
    table, _ = clients()
    secret = base64.urlsafe_b64encode(secrets.token_bytes(32)).decode().rstrip("=")
    for _ in range(3):   # a clash is astronomically unlikely; retry anyway
        share_id = "".join(secrets.choice(ID_ALPHABET) for _ in range(ID_LENGTH))
        try:
            table.put_item(Item={"shareId": share_id, "secretHash": sha256(secret), "createdAt": int(time.time()),
                                 "lastUpload": 0, "revoked": False},
                           ConditionExpression="attribute_not_exists(shareId)")
            break
        except Exception as e:
            if not is_conditional_failure(e):
                raise
    else:
        return reply(500, {"error": "try again"})
    url = f'{os.environ["SITE_URL"].rstrip("/")}/r/{share_id}'
    return reply(200, {"shareId": share_id, "secret": secret, "url": url})


def authorised(headers, share_id):
    """The share's row if the Bearer secret matches and the link is live, else (None, status)."""
    if not share_id or len(share_id) != ID_LENGTH or any(c not in ID_ALPHABET for c in share_id):
        return None, 404
    auth = headers.get("authorization", "")
    if not auth.startswith("Bearer "):
        return None, 403
    table, _ = clients()
    item = table.get_item(Key={"shareId": share_id}).get("Item")
    if not item or item.get("revoked"):
        return None, 404
    if not hmac.compare_digest(item["secretHash"], sha256(auth[len("Bearer "):])):
        return None, 403
    return item, 200


def body_bytes(event):
    body = event.get("body") or ""
    return base64.b64decode(body) if event.get("isBase64Encoded") else body.encode()


def upload(event, headers, share_id):
    item, status = authorised(headers, share_id)
    if not item:
        return reply(status)
    if time.time() - int(item.get("lastUpload", 0)) < MIN_SECONDS_BETWEEN_UPLOADS:
        return reply(429, {"error": "too soon"})
    raw = body_bytes(event)
    if len(raw) > MAX_BYTES:
        return reply(413, {"error": "too large"})
    try:
        data = json.loads(raw)
    except ValueError:
        return reply(400, {"error": "not json"})
    if not isinstance(data, dict) or set(data) - ALLOWED_KEYS or not REQUIRED_KEYS <= set(data):
        return reply(400, {"error": "not a report"})
    # The session list is the owner's choice (the app has a switch). Keep it a plain, bounded list.
    sessions = data.get("sessions")
    data["sessions"] = [x for x in sessions if isinstance(x, dict)][:MAX_SESSIONS] if isinstance(sessions, list) else []
    data["shared"] = True
    table, s3 = clients()
    s3.put_object(Bucket=os.environ["BUCKET"], Key=f"data/{share_id}.json",
                  Body=json.dumps(data, separators=(",", ":")).encode(),
                  ContentType="application/json", CacheControl="max-age=5")
    table.update_item(Key={"shareId": share_id}, UpdateExpression="SET lastUpload = :t",
                      ExpressionAttributeValues={":t": int(time.time())})
    return reply(200, {"ok": True})


def clean_now(data):
    """Only the known fields, each checked: nothing else from the request reaches the file."""
    if not isinstance(data, dict) or data.get("state") not in NOW_STATES:
        return None
    out = {"state": data["state"], "updatedAt": int(time.time())}
    if out["state"] == "idle":
        return out

    def text(key, limit):
        v = data.get(key)
        return v[:limit] if isinstance(v, str) and v else None

    def number(key, top):
        v = data.get(key)
        return max(0, min(top, v)) if isinstance(v, (int, float)) and not isinstance(v, bool) else None

    color = data.get("color")
    fields = {"name": text("name", 40), "detail": text("detail", 24),
              "color": color if isinstance(color, str) and len(color) == 7 and color[0] == "#"
              and all(c in string.hexdigits for c in color[1:]) else None,
              "remaining": number("remaining", 6 * 3600),     # seconds left when this was sent
              "planned": number("planned", 600)}               # minutes
    out.update({k: v for k, v in fields.items() if v is not None})
    return out if "remaining" in out else None


def now(event, headers, share_id):
    item, status = authorised(headers, share_id)
    if not item:
        return reply(status)
    if time.time() - int(item.get("lastNow", 0)) < MIN_SECONDS_BETWEEN_NOW:
        return reply(429, {"error": "too soon"})
    raw = body_bytes(event)
    if len(raw) > MAX_NOW_BYTES:
        return reply(413, {"error": "too large"})
    try:
        data = clean_now(json.loads(raw))
    except ValueError:
        data = None
    if data is None:
        return reply(400, {"error": "not a status"})
    table, s3 = clients()
    s3.put_object(Bucket=os.environ["BUCKET"], Key=f"data/{share_id}.now.json",
                  Body=json.dumps(data, separators=(",", ":")).encode(),
                  ContentType="application/json", CacheControl="max-age=2")
    table.update_item(Key={"shareId": share_id}, UpdateExpression="SET lastNow = :t",
                      ExpressionAttributeValues={":t": int(time.time())})
    return reply(200, {"ok": True})


def stop(headers, share_id):
    item, status = authorised(headers, share_id)
    if not item:
        return reply(status)
    table, s3 = clients()
    table.update_item(Key={"shareId": share_id}, UpdateExpression="SET revoked = :r",
                      ExpressionAttributeValues={":r": True})
    s3.delete_object(Bucket=os.environ["BUCKET"], Key=f"data/{share_id}.json")
    s3.delete_object(Bucket=os.environ["BUCKET"], Key=f"data/{share_id}.now.json")
    return reply(200, {"stopped": True})


# ---------- People ----------

def valid_username(name):
    return isinstance(name, str) and USERNAME_MIN <= len(name) <= USERNAME_MAX and all(c in USERNAME_ALPHABET for c in name)


def pre_signup(event, context=None):
    """Cognito's pre sign-up trigger: only plain usernames (letters, digits, _; 3 to 20) get an account.
    They are shown to other people, on a public page, so nothing else may ever be in one."""
    if not valid_username(event.get("userName")):
        raise Exception("Usernames are 3 to 20 letters, digits or _")
    # ...and not a name that someone took by changing theirs (Cognito does not know about those)
    if os.environ.get("PEOPLE_TABLE"):
        people, _ = people_clients()
        if name_is_held(people.get_item(Key=name_key(event["userName"])).get("Item")):
            raise Exception("That username is taken")
    return event


def name_key(name):
    return {"room": NAME_ROOM, "user": name.lower()}


def owner_key(account):
    return {"room": OWNER_ROOM, "user": account.lower()}


def name_is_held(claim, by=None):
    """Is this name taken by a change of username (by someone other than `by`)?"""
    if not claim or (by and claim.get("owner") == by.lower()):
        return False
    return "until" not in claim or int(claim["until"]) > time.time()


def signed_in(headers):
    """The username of whoever sent the Bearer access token, or None: the one they chose if they changed
    it, else the account's own."""
    account = account_of(headers)
    if not account:
        return None
    people, _ = people_clients()
    chosen = (people.get_item(Key=owner_key(account)).get("Item") or {}).get("name")
    return chosen if valid_username(chosen) else account


def account_of(headers):
    """The account name Cognito gives for the Bearer access token, or None. The token is checked by Cognito
    itself (GetUser), so an expired, revoked or made-up token is refused."""
    auth = headers.get("authorization", "")
    if not auth.startswith("Bearer ") or not 20 < len(auth) < 5000:
        return None
    token = auth[len("Bearer "):]
    key, at = sha256(token), time.time()
    hit = _tokens.get(key)
    if hit and at - hit[1] < TOKEN_CACHE_SECONDS:
        return hit[0]
    _, idp = people_clients()
    try:
        name = idp.get_user(AccessToken=token).get("Username")
    except Exception as e:
        if type(e).__name__ in ("NotAuthorizedException", "UserNotFoundException", "UserNotConfirmedException",
                                "PasswordResetRequiredException", "InvalidParameterException", "ParamValidationError"):
            return None
        raise
    if not valid_username(name):
        return None
    if len(_tokens) >= TOKEN_CACHE_MAX:
        _tokens.clear()
    _tokens[key] = (name, at)
    return name


def person_key(name):
    return {"room": PEOPLE_ROOM, "user": name.lower()}


def may_see(item, viewer):
    """May `viewer` (a username, or None for the public) see this row? Rows from before audiences are
    for anyone. A "selected" row is for its owner and the people its owner named."""
    if item.get("audience", "anyone") != "selected":
        return True
    who = (viewer or "").lower()
    return bool(who) and (who == item.get("user") or who in (item.get("allow") or []))


def public_person(item, viewer=None):
    """What one viewer may see of one row they may see: nothing but these fields."""
    out = {"username": item.get("username", ""), "state": item.get("state", "idle"),
           "updatedAt": int(item.get("updatedAt", 0))}
    if out["state"] != "idle":
        for k in ("category", "activity", "color"):
            if item.get(k):
                out[k] = item[k]
        for k in ("remaining", "planned"):
            if item.get(k) is not None:
                out[k] = int(item[k])
    # The newest nudge, while it is fresh: who tapped them, when, and which of the fixed messages.
    # The one nudged always sees it. Others only if the sender is shown to anyone: a nudge must not
    # show a "selected" sender's name to people the sender did not choose.
    at = int(item.get("nudgeAt", 0))
    mine = bool(viewer) and viewer.lower() == item.get("user")
    if item.get("nudgeFrom") and time.time() - at < NUDGE_SHOWN_SECONDS and (mine or item.get("nudgePublic", True)):
        out["nudge"] = {"from": item["nudgeFrom"], "at": at, "kind": int(item.get("nudgeKind", 0)),
                        "sound": int(item.get("nudgeSound", 0))}
        if mine and item.get("nudgeText"):
            out["nudge"]["text"] = item["nudgeText"]
        if mine and item.get("nudgeVoice"):
            out["nudge"]["voice"] = True
    if viewer and item.get("custom"):   # they take own words and sounds: the app offers them
        out["custom"] = True
    return out


def people_list(viewer=None):
    people, _ = people_clients()
    res = people.query(KeyConditionExpression="room = :r", ExpressionAttributeValues={":r": PEOPLE_ROOM},
                       Limit=PEOPLE_MAX)
    rows = [public_person(i, viewer) for i in res.get("Items", []) if may_see(i, viewer)]
    if viewer:   # one person's own view: never kept by anything in between
        return reply(200, {"people": rows, "now": int(time.time())})
    # a few seconds in CloudFront and browsers: many viewers cost one read
    return reply(200, {"people": rows, "now": int(time.time())}, cache="public, max-age=5")


def people_for(headers):
    """The list as the caller may see it: with a log in, also the people who selected them."""
    if not headers.get("authorization"):
        return people_list()
    name = signed_in(headers)
    return people_list(name) if name else reply(401, {"error": "sign in again"})


def people_public(event, context=None):
    """The whole of the PeopleList function (behind CloudFront at /api/people): the public list, nothing else."""
    started = time.time()
    http = event.get("requestContext", {}).get("http", {})
    try:
        ok = http.get("method") in ("GET", "HEAD") and event.get("rawPath", "") in ("/api/people", "/people")
        res = people_list() if ok else reply(404, {"error": "not found"})
    except Exception as e:
        print(json.dumps({"route": "people list", "error": type(e).__name__}))
        res = reply(500, {"error": "internal"})
    log("GET /api/people", "", res["statusCode"], started)
    return res


def audience_of(item):
    """What the owner chose, for the owner: who sees them, and the names they selected (kept while
    they are shown to anyone, so switching back needs no retyping)."""
    if not item:
        return {"show": False, "audience": "private", "allow": [], "custom": False}
    return {"show": True, "audience": item.get("audience", "anyone"), "allow": list(item.get("allowNames") or []),
            "custom": bool(item.get("custom"))}


def people_me(headers):
    name = signed_in(headers)
    if not name:
        return reply(401, {"error": "sign in again"})
    people, _ = people_clients()
    has_voice = bool(people.get_item(Key=voice_key(account_of(headers) or name)).get("Item"))
    return reply(200, {"username": name, "voice": has_voice,
                       **audience_of(people.get_item(Key=person_key(name)).get("Item"))})


# ---- a person's own nudge sound ----

def voice_key(account):
    return {"room": VOICE_ROOM, "user": account.lower()}


def is_voice(wav):
    """Exactly what the apps make: a plain 44-byte header, then PCM, mono, 16 bit, VOICE_RATE, at most
    VOICE_SECONDS long. Nothing else is stored, so this cannot be used to host files."""
    if not 44 < len(wav) <= VOICE_MAX or len(wav) % 2:
        return False
    head = (b"RIFF" + (len(wav) - 8).to_bytes(4, "little") + b"WAVEfmt " + (16).to_bytes(4, "little")
            + (1).to_bytes(2, "little") + (1).to_bytes(2, "little") + VOICE_RATE.to_bytes(4, "little")
            + (VOICE_RATE * 2).to_bytes(4, "little") + (2).to_bytes(2, "little") + (16).to_bytes(2, "little")
            + b"data" + (len(wav) - 44).to_bytes(4, "little"))
    return wav[:44] == head


def voice_object(voice_id):
    return f"voices/{voice_id}.wav"


def voice_set(event, headers):
    account = account_of(headers)
    if not account:
        return reply(401, {"error": "sign in again"})
    raw = body_bytes(event)
    if len(raw) > VOICE_MAX * 4 // 3 + 100:
        return reply(413, {"error": "too large"})
    try:
        wav = base64.b64decode(json.loads(raw)["wav"], validate=True)
    except (ValueError, KeyError, TypeError):
        wav = b""
    if not is_voice(wav):
        return reply(400, {"error": "not a sound"})
    people, _ = people_clients()
    _, s3 = clients()
    old, at = people.get_item(Key=voice_key(account)).get("Item"), int(time.time())
    if old and at - int(old.get("at", 0)) < SECONDS_BETWEEN_VOICES:
        return reply(429, {"error": "too soon"})
    # a new unguessable name each time: the only way to it is the nudge it was sent with
    voice_id = "".join(secrets.choice(ID_ALPHABET) for _ in range(32))
    s3.put_object(Bucket=os.environ["BUCKET"], Key=voice_object(voice_id), Body=wav,
                  ContentType="audio/wav", CacheControl="no-store")
    people.put_item(Item={**voice_key(account), "id": voice_id, "at": at})
    if old:
        s3.delete_object(Bucket=os.environ["BUCKET"], Key=voice_object(old["id"]))
    return reply(200, {"voice": True})


def voice_remove(headers):
    account = account_of(headers)
    if not account:
        return reply(401, {"error": "sign in again"})
    people, _ = people_clients()
    old = people.get_item(Key=voice_key(account)).get("Item")
    if old:
        _, s3 = clients()
        s3.delete_object(Bucket=os.environ["BUCKET"], Key=voice_object(old["id"]))
        people.delete_item(Key=voice_key(account))
    return reply(200, {"voice": False})


def voice_get(headers):
    """The sound of the newest nudge on the caller's own row, while it is fresh: nobody else can ask for it."""
    name = signed_in(headers)
    if not name:
        return reply(401, {"error": "sign in again"})
    people, _ = people_clients()
    row = people.get_item(Key=person_key(name)).get("Item") or {}
    if not row.get("nudgeVoice") or time.time() - int(row.get("nudgeAt", 0)) >= NUDGE_SHOWN_SECONDS:
        return reply(404, {"error": "no sound"})
    _, s3 = clients()
    try:
        wav = s3.get_object(Bucket=os.environ["BUCKET"], Key=voice_object(row["nudgeVoice"]))["Body"].read()
    except Exception as e:
        # removed by its owner in the meantime (without ListBucket, S3 says AccessDenied for a missing object)
        if type(e).__name__ in ("NoSuchKey", "ClientError"):
            return reply(404, {"error": "no sound"})
        raise
    return reply(200, {"wav": base64.b64encode(wav).decode()})


def clean_allow(names, me):
    """The selected names: real-looking usernames, each once, never the owner. None if it is not that."""
    if not isinstance(names, list) or len(names) > ALLOW_MAX:
        return None
    out, seen = [], {me.lower()}
    for n in names:
        if not valid_username(n):
            return None
        if n.lower() not in seen:
            seen.add(n.lower())
            out.append(n)
    return out


def people_set(event, headers):
    """Who sees me: {"show": false} is private (no row at all); {"show": true} with "audience"
    "anyone" or "selected" (and "allow": the usernames selected). Without "audience" (older apps)
    a new row is for anyone and an existing one keeps its choice."""
    name = signed_in(headers)
    if not name:
        return reply(401, {"error": "sign in again"})
    try:
        data = json.loads(body_bytes(event)[:4000])
    except ValueError:
        data = None
    if not isinstance(data, dict) or not isinstance(data.get("show"), bool):
        return reply(400, {"error": "show must be true or false"})
    people, _ = people_clients()
    if not data["show"]:
        people.delete_item(Key=person_key(name))
        return reply(200, {"username": name, **audience_of(None)})
    audience = data.get("audience")
    allow = clean_allow(data["allow"], name) if "allow" in data else None
    if audience is not None and audience not in AUDIENCES or "allow" in data and allow is None:
        return reply(400, {"error": "not an audience"})
    chosen = {}
    if "custom" in data:
        if not isinstance(data["custom"], bool):
            return reply(400, {"error": "custom must be true or false"})
        chosen["custom"] = data["custom"]
    if audience:
        chosen["audience"] = audience
    if allow is not None:
        chosen["allow"], chosen["allowNames"] = [n.lower() for n in allow], allow
    try:   # a new row; if they are already shown, keep what is there
        people.put_item(Item={**person_key(name), "username": name, "state": "idle",
                              "updatedAt": int(time.time()), "lastNow": 0, "audience": "anyone", **chosen},
                        ConditionExpression="attribute_not_exists(#u)", ExpressionAttributeNames={"#u": "user"})
    except Exception as e:
        if not is_conditional_failure(e):
            raise
        if chosen:   # ...and only change who sees it
            try:
                people.update_item(Key=person_key(name),
                                   UpdateExpression="SET " + ", ".join(f"#{k} = :{k}" for k in chosen),
                                   ConditionExpression="attribute_exists(#u)",
                                   ExpressionAttributeNames={"#u": "user", **{f"#{k}": k for k in chosen}},
                                   ExpressionAttributeValues={f":{k}": v for k, v in chosen.items()})
            except Exception as e2:   # removed on another computer in between: nothing to change
                if not is_conditional_failure(e2):
                    raise
    return reply(200, {"username": name, **audience_of(people.get_item(Key=person_key(name)).get("Item"))})


def people_rename(event, headers, back=False):
    """A new username for the caller ({"username": ...}), or, with `back`, the account's first one again.
    Everything that is theirs follows: their row in the list moves to the new name. The account still
    logs in with its email or its first username. Names other people typed before (a "selected" list)
    are not rewritten: they named the old name."""
    account = account_of(headers)
    if not account:
        return reply(401, {"error": "sign in again"})
    new = account
    if not back:
        try:
            data = json.loads(body_bytes(event)[:300])
        except ValueError:
            data = None
        new = data.get("username") if isinstance(data, dict) else None
        if not valid_username(new):
            return reply(400, {"error": "not a username"})
        if new.lower() == account.lower():
            new = account
    people, idp = people_clients()
    me, at = account.lower(), int(time.time())
    pointer = people.get_item(Key=owner_key(account)).get("Item") or {}
    old = pointer["name"] if valid_username(pointer.get("name")) else account
    if new != old:
        if at - int(pointer.get("at", 0)) < RENAME_SECONDS:
            return reply(429, {"error": "too soon"})
        if new.lower() not in (old.lower(), me):
            # take the name: free, mine already, or given up long enough ago...
            try:
                people.put_item(Item={**name_key(new), "owner": me, "at": at},
                                ConditionExpression="attribute_not_exists(#u) OR #owner = :me OR #until <= :now",
                                ExpressionAttributeNames={"#u": "user", "#owner": "owner", "#until": "until"},
                                ExpressionAttributeValues={":me": me, ":now": at})
            except Exception as e:
                if not is_conditional_failure(e):
                    raise
                return reply(409, {"error": "taken"})
            # ...and no account's own name
            try:
                idp.admin_get_user(UserPoolId=os.environ["USER_POOL_ID"], Username=new)
                taken = True
            except Exception as e:
                taken = False
                if type(e).__name__ != "UserNotFoundException":
                    people.delete_item(Key=name_key(new))
                    raise
            if taken:
                people.delete_item(Key=name_key(new))
                return reply(409, {"error": "taken"})
        if new == account:
            people.delete_item(Key=owner_key(account))
        else:
            people.put_item(Item={**owner_key(account), "name": new, "at": at})
        if old.lower() not in (new.lower(), me):   # the name given up: kept from others for a while
            people.put_item(Item={**name_key(old), "owner": me, "at": at, "until": at + NAME_HELD_SECONDS})
        row = people.get_item(Key=person_key(old)).get("Item")
        if row:   # shown: the row moves, with its status and who sees it
            people.put_item(Item={**row, **person_key(new), "username": new})
            if old.lower() != new.lower():
                people.delete_item(Key=person_key(old))
    return reply(200, {"username": new, **audience_of(people.get_item(Key=person_key(new)).get("Item"))})


def clean_person_now(data):
    """Only the known fields, each checked. The activity's name ("activity") is plain text the owner's app
    sends only if they chose to show it: one short line, shown as text by every page."""
    if not isinstance(data, dict) or data.get("state") not in NOW_STATES:
        return None
    out = {"state": data["state"], "updatedAt": int(time.time())}
    if out["state"] == "idle":
        return out

    def number(key, top):
        v = data.get(key)
        return int(max(0, min(top, v))) if isinstance(v, (int, float)) and not isinstance(v, bool) else None

    category, color, activity = data.get("category"), data.get("color"), data.get("activity")
    activity = " ".join("".join(c if c.isprintable() else " " for c in activity).split())[:ACTIVITY_MAX] \
        if isinstance(activity, str) else ""
    fields = {"category": category[:24] if isinstance(category, str) and category else None,
              "activity": activity or None,
              "color": color if isinstance(color, str) and len(color) == 7 and color[0] == "#"
              and all(c in string.hexdigits for c in color[1:]) else None,
              "remaining": number("remaining", 6 * 3600), "planned": number("planned", 600)}
    out.update({k: v for k, v in fields.items() if v is not None})
    return out if "remaining" in out else None


def people_now(event, headers):
    name = signed_in(headers)
    if not name:
        return reply(401, {"error": "sign in again"})
    raw = body_bytes(event)
    if len(raw) > MAX_NOW_BYTES:
        return reply(413, {"error": "too large"})
    try:
        data = clean_person_now(json.loads(raw))
    except ValueError:
        data = None
    if data is None:
        return reply(400, {"error": "not a status"})
    people, _ = people_clients()
    at = data["updatedAt"]
    # The status fields are replaced as a whole, in place (anything else on the row, like a nudge,
    # stays). It only lands on a row that exists (the person is shown), not more often than every few seconds.
    sets = {"username": name, "lastNow": at, **data}
    gone = [k for k in STATUS_FIELDS if k not in data]
    names = {"#u": "user", **{f"#{k}": k for k in list(sets) + gone}}
    update = "SET " + ", ".join(f"#{k} = :{k}" for k in sets) + (" REMOVE " + ", ".join(f"#{k}" for k in gone) if gone else "")
    try:
        people.update_item(Key=person_key(name), UpdateExpression=update,
                           ConditionExpression="attribute_exists(#u) AND #lastNow <= :before",
                           ExpressionAttributeNames=names,
                           ExpressionAttributeValues={":before": at - MIN_SECONDS_BETWEEN_PEOPLE_NOW,
                                                      **{f":{k}": v for k, v in sets.items()}})
    except Exception as e:
        if not is_conditional_failure(e):
            raise
        shown = bool(people.get_item(Key=person_key(name)).get("Item"))
        return reply(429, {"error": "too soon"}) if shown else reply(409, {"error": "not shown"})
    return reply(200, {"ok": True})


def people_nudge(event, headers):
    """A tap on someone in the list: "study, study!". Both must be shown (the one tapped sees who it was),
    and the sender must be someone the one tapped is shown to. The message is one of a few fixed ones,
    by number; or the sender's own words and sound, if the one tapped allows those."""
    name = signed_in(headers)
    if not name:
        return reply(401, {"error": "sign in again"})
    try:
        data = json.loads(body_bytes(event)[:2000])
    except ValueError:
        data = None
    to, kind, sound = (data.get("to"), data.get("kind", 0), data.get("sound", 0)) if isinstance(data, dict) else (None, None, None)

    def one_of(n, top):
        return isinstance(n, int) and not isinstance(n, bool) and 0 <= n < top
    if not valid_username(to) or not one_of(kind, NUDGE_KINDS) or not one_of(sound, NUDGE_SOUNDS):
        return reply(400, {"error": "not a nudge"})
    if to.lower() == name.lower():
        return reply(400, {"error": "that is you"})
    text, own_voice = data.get("text", ""), data.get("voice", False)
    if not isinstance(text, str) or not isinstance(own_voice, bool):
        return reply(400, {"error": "not a nudge"})
    text = " ".join("".join(c if c.isprintable() else " " for c in text).split())[:TEXT_MAX]
    people, _ = people_clients()
    at = int(time.time())
    own = {}
    if text:
        own["nudgeText"] = text
    if own_voice:
        voice = people.get_item(Key=voice_key(account_of(headers) or name)).get("Item")
        if voice:   # removed on another computer: the fixed sound instead
            own["nudgeVoice"] = voice["id"]
    if text or own_voice:
        # said before the sender's turn is used up; the write below checks it again
        row = people.get_item(Key=person_key(to)).get("Item")
        if not row or not may_see(row, name):
            return reply(404, {"error": "not in the list"})
        if not row.get("custom"):
            return reply(403, {"error": "they take only the fixed messages"})
    # the sender: must be shown, and not too often
    try:
        sender = people.update_item(Key=person_key(name), UpdateExpression="SET #lastNudge = :at",
                                    ConditionExpression="attribute_exists(#u) AND (attribute_not_exists(#lastNudge) OR #lastNudge <= :before)",
                                    ExpressionAttributeNames={"#u": "user", "#lastNudge": "lastNudge"},
                                    ExpressionAttributeValues={":at": at, ":before": at - NUDGE_SECONDS_PER_SENDER},
                                    ReturnValues="ALL_NEW").get("Attributes") or {}
    except Exception as e:
        if not is_conditional_failure(e):
            raise
        shown = bool(people.get_item(Key=person_key(name)).get("Item"))
        return reply(429, {"error": "too soon"}) if shown else reply(409, {"error": "not shown"})
    # the one tapped: must be shown to the sender, and is left alone for a while after each nudge.
    # Others see the nudge in the list only if the sender is shown to anyone.
    sets = {"nudgeFrom": name, "nudgeAt": at, "nudgeKind": kind, "nudgeSound": sound,
            # own words stay between the two: others would only see the wrong fixed message
            "nudgePublic": sender.get("audience", "anyone") == "anyone" and not text, **own}
    gone = [k for k in ("nudgeText", "nudgeVoice") if k not in own]   # nothing left over from the last one
    names = {"#u": "user", "#audience": "audience", "#allow": "allow", **{f"#{k}": k for k in list(sets) + gone}}
    values = {":before": at - NUDGE_SECONDS_PER_PERSON, ":anyone": "anyone", ":me": name.lower(),
              **{f":{k}": v for k, v in sets.items()}}
    may = ("attribute_exists(#u) AND (attribute_not_exists(#nudgeAt) OR #nudgeAt <= :before)"
           " AND (attribute_not_exists(#audience) OR #audience = :anyone OR contains(#allow, :me))")
    if own:
        may += " AND #custom = :yes"
        names["#custom"], values[":yes"] = "custom", True
    try:
        people.update_item(Key=person_key(to),
                           UpdateExpression="SET " + ", ".join(f"#{k} = :{k}" for k in sets)
                                            + (" REMOVE " + ", ".join(f"#{k}" for k in gone) if gone else ""),
                           ConditionExpression=may, ExpressionAttributeNames=names, ExpressionAttributeValues=values)
    except Exception as e:
        if not is_conditional_failure(e):
            raise
        # someone who is not shown to the sender is, for the sender, not in the list at all
        row = people.get_item(Key=person_key(to)).get("Item")
        seen = bool(row) and may_see(row, name)
        return reply(429, {"error": "they were just nudged"}) if seen else reply(404, {"error": "not in the list"})
    return reply(200, {"ok": True})
