"""Tests for share-api with in-memory fakes (no AWS, no network). Run: python3 -m unittest discover cloud/tests"""
import base64
import io
import json
import struct
import re
import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "lambda"))
os.environ.update({"USER_POOL_ID": "pool", "TABLE": "share_keys", "BUCKET": "studynotch-reports", "SITE_URL": "https://dexample.cloudfront.net"})
import handler as h  # noqa: E402


class ConditionalCheckFailedException(Exception):
    pass


class UserNotFoundException(Exception):
    pass


class NoSuchKey(Exception):
    pass


class FakeTable:
    def __init__(self): self.items = {}
    def put_item(self, Item, ConditionExpression=None):
        if ConditionExpression and Item["shareId"] in self.items: raise ConditionalCheckFailedException()
        self.items[Item["shareId"]] = dict(Item)
    def get_item(self, Key):
        it = self.items.get(Key["shareId"])
        return {"Item": dict(it)} if it else {}
    def update_item(self, Key, UpdateExpression, ExpressionAttributeValues, ConditionExpression=None):
        v = ExpressionAttributeValues
        if ":max" in v:   # a daily counter (handler.allow)
            row = self.items.setdefault(Key["shareId"], {"shareId": Key["shareId"]})
            if row.get("hits", 0) >= v[":max"]: raise ConditionalCheckFailedException()
            row["hits"] = row.get("hits", 0) + v[":one"]
            row["expiresAt"] = v[":x"]
            return
        field = UpdateExpression.split()[1]
        self.items[Key["shareId"]][field] = list(v.values())[0]


class FakeS3:
    def __init__(self): self.objects = {}
    def put_object(self, Bucket, Key, Body, ContentType, CacheControl): self.objects[Key] = (Body, ContentType, CacheControl)
    def delete_object(self, Bucket, Key): self.objects.pop(Key, None)
    def get_object(self, Bucket, Key):
        if Key not in self.objects: raise NoSuchKey()
        return {"Body": io.BytesIO(self.objects[Key][0])}


REPORT = {"habits": [], "heat": {}, "categories": [], "totals": {}, "sessions": [{"subject": "x"}], "generated": "now"}


def ev(method, path, body=None, secret=None, share_id=None, ip="203.0.113.7"):
    headers = {}
    if secret: headers["Authorization"] = f"Bearer {secret}"
    if share_id: headers["X-Share-Id"] = share_id
    return {"requestContext": {"http": {"method": method, "sourceIp": ip}}, "rawPath": path, "headers": headers,
            "body": json.dumps(body) if isinstance(body, dict) else body, "isBase64Encoded": False}


class ShareApiTests(unittest.TestCase):
    def setUp(self):
        h._table, h._s3 = FakeTable(), FakeS3()

    def register(self):
        r = h.handler(ev("POST", "/register", {}))
        self.assertEqual(r["statusCode"], 200)
        return json.loads(r["body"])

    def test_new_links_are_limited_per_address_and_per_day(self):
        for _ in range(h.REGISTERS_PER_IP_PER_DAY):
            self.register()
        self.assertEqual(h.handler(ev("POST", "/register", {}))["statusCode"], 429)
        # someone else is not affected, and the address itself is not kept
        self.assertEqual(h.handler(ev("POST", "/register", {}, ip="198.51.100.9"))["statusCode"], 200)
        self.assertNotIn("203.0.113.7", json.dumps(h._table.items))

    def test_new_links_are_limited_in_total_per_day(self):
        h.REGISTERS_PER_DAY, before = 3, h.REGISTERS_PER_DAY
        try:
            codes = [h.handler(ev("POST", "/register", {}, ip=f"198.51.100.{i}"))["statusCode"] for i in range(5)]
        finally:
            h.REGISTERS_PER_DAY = before
        self.assertEqual(codes, [200, 200, 200, 429, 429])

    def test_a_counter_row_cannot_be_used_as_a_link(self):
        self.register()
        key = next(k for k in h._table.items if k.startswith("limit#"))
        self.assertEqual(h.handler(ev("PUT", "/report", REPORT, secret="x", share_id=key))["statusCode"], 404)

    def test_now_keeps_only_checked_fields_and_is_removed_on_stop(self):
        b = self.register()
        body = {"state": "running", "name": "Recite Quran" + "x" * 80, "detail": "<img src=x>", "color": "red;x",
                "remaining": 900, "planned": 15, "extra": {"anything": 1}}
        r = h.handler(ev("PUT", "/now", body, secret=b["secret"], share_id=b["shareId"]))
        self.assertEqual(r["statusCode"], 200)
        saved, _, cache = h._s3.objects[f"data/{b['shareId']}.now.json"]
        saved = json.loads(saved)
        self.assertEqual(set(saved), {"state", "updatedAt", "name", "detail", "remaining", "planned"})   # no colour, no extra
        self.assertEqual(len(saved["name"]), 40)
        self.assertEqual(cache, "max-age=2")
        # at once again: too soon
        self.assertEqual(h.handler(ev("PUT", "/now", {"state": "idle"}, secret=b["secret"], share_id=b["shareId"]))["statusCode"], 429)
        h.handler(ev("POST", "/stop", {}, secret=b["secret"], share_id=b["shareId"]))
        self.assertNotIn(f"data/{b['shareId']}.now.json", h._s3.objects)

    def test_now_refuses_junk_and_strangers(self):
        b = self.register()
        for body in ({"state": "dancing"}, {"state": "running"}, "not json", ["running"], {"state": "running", "remaining": "soon"}):
            r = h.handler(ev("PUT", "/now", body if isinstance(body, str) else json.dumps(body), secret=b["secret"], share_id=b["shareId"]))
            self.assertEqual(r["statusCode"], 400, body)
            h._table.items[b["shareId"]]["lastNow"] = 0
        self.assertEqual(h.handler(ev("PUT", "/now", {"state": "idle"}, secret="wrong", share_id=b["shareId"]))["statusCode"], 403)

    def test_register_gives_link_and_stores_only_a_hash(self):
        b = self.register()
        self.assertEqual(len(b["shareId"]), 12)
        self.assertEqual(b["url"], f"https://dexample.cloudfront.net/r/{b['shareId']}")
        row = h._table.items[b["shareId"]]
        self.assertNotIn(b["secret"], json.dumps(row))
        self.assertEqual(row["secretHash"], h.sha256(b["secret"]))

    def test_upload_keeps_a_bounded_plain_session_list(self):
        b = self.register()
        many = dict(REPORT, sessions=[{"subject": "x"}] * (h.MAX_SESSIONS + 50) + ["junk", 7])
        r = h.handler(ev("PUT", "/report", many, b["secret"], b["shareId"]))
        self.assertEqual(r["statusCode"], 200)
        body, ctype, cache = h._s3.objects[f"data/{b['shareId']}.json"]
        saved = json.loads(body)
        self.assertEqual(len(saved["sessions"]), h.MAX_SESSIONS)
        self.assertTrue(all(isinstance(x, dict) for x in saved["sessions"]))
        # a client that sends none (or something that is not a list) shares none
        h._table.items[b["shareId"]]["lastUpload"] = 0
        h.handler(ev("PUT", "/report", dict(REPORT, sessions="all of them"), b["secret"], b["shareId"]))
        self.assertEqual(json.loads(h._s3.objects[f"data/{b['shareId']}.json"][0])["sessions"], [])
        self.assertTrue(saved["shared"])
        self.assertEqual((ctype, cache), ("application/json", "max-age=5"))

    def test_wrong_secret_is_refused(self):
        b = self.register()
        r = h.handler(ev("PUT", "/report", REPORT, "not-the-secret", b["shareId"]))
        self.assertEqual(r["statusCode"], 403)
        self.assertEqual(h._s3.objects, {})

    def test_cannot_write_someone_elses_link(self):
        a, b = self.register(), self.register()
        r = h.handler(ev("PUT", "/report", REPORT, a["secret"], b["shareId"]))
        self.assertEqual(r["statusCode"], 403)

    def test_bad_share_ids_are_rejected_before_any_lookup(self):
        for bad in ["../../app/index", "short", "x" * 12 + "/", ""]:
            r = h.handler(ev("PUT", "/report", REPORT, "s", bad))
            self.assertEqual(r["statusCode"], 404, bad)

    def test_only_report_json_is_accepted(self):
        b = self.register()
        for body, code in [("<html>phish</html>", 400), ({"evil": 1, **REPORT}, 400), ({"habits": []}, 400),
                           ("x" * (h.MAX_BYTES + 1), 413)]:
            h._table.items[b["shareId"]]["lastUpload"] = 0
            r = h.handler(ev("PUT", "/report", body, b["secret"], b["shareId"]))
            self.assertEqual(r["statusCode"], code, str(body)[:30])

    def test_uploads_are_rate_limited(self):
        b = self.register()
        self.assertEqual(h.handler(ev("PUT", "/report", REPORT, b["secret"], b["shareId"]))["statusCode"], 200)
        self.assertEqual(h.handler(ev("PUT", "/report", REPORT, b["secret"], b["shareId"]))["statusCode"], 429)

    def test_stop_revokes_and_deletes(self):
        b = self.register()
        h.handler(ev("PUT", "/report", REPORT, b["secret"], b["shareId"]))
        r = h.handler(ev("POST", "/stop", {}, b["secret"], b["shareId"]))
        self.assertEqual(r["statusCode"], 200)
        self.assertNotIn(f"data/{b['shareId']}.json", h._s3.objects)
        h._table.items[b["shareId"]]["lastUpload"] = 0
        self.assertEqual(h.handler(ev("PUT", "/report", REPORT, b["secret"], b["shareId"]))["statusCode"], 404)

    def test_unknown_route_and_errors_leak_nothing(self):
        self.assertEqual(h.handler(ev("GET", "/admin"))["statusCode"], 404)
        h._table = None   # forces clients() to import boto3 against a missing table → handled as 500
        os.environ.pop("TABLE")
        try:
            r = h.handler(ev("POST", "/register", {}))
            self.assertEqual(r["statusCode"], 500)
            self.assertEqual(json.loads(r["body"]), {"error": "internal"})
        finally:
            os.environ["TABLE"] = "share_keys"



class NotAuthorizedException(Exception):
    pass


class FakePeople:
    """The People table. `rows` is the list itself (room "all"), by user; `other` holds the other rooms."""
    def __init__(self): self.rows, self.other = {}, {}
    def _in(self, key):
        return (self.rows, key["user"]) if key["room"] == h.PEOPLE_ROOM else (self.other, (key["room"], key["user"]))
    @staticmethod
    def _check(expression, names, vals, have):
        """Enough of DynamoDB's conditions for the handler: attribute_exists / attribute_not_exists /
        contains / "<=" / "=" with AND, OR, ( )."""
        if not expression:
            return
        have, py = have or {}, expression
        py = re.sub(r"attribute_not_exists\((#\w+)\)", lambda m: f"({names[m[1]]!r} not in have)", py)
        py = re.sub(r"attribute_exists\((#\w+)\)", lambda m: f"({names[m[1]]!r} in have)", py)
        py = re.sub(r"contains\((#\w+), (:\w+)\)", lambda m: f"(vals[{m[2]!r}] in (have.get({names[m[1]]!r}) or []))", py)
        py = re.sub(r"(#\w+) <= (:\w+)", lambda m: f"({names[m[1]]!r} in have and have[{names[m[1]]!r}] <= vals[{m[2]!r}])", py)
        py = re.sub(r"(#\w+) = (:\w+)", lambda m: f"(have.get({names[m[1]]!r}) == vals[{m[2]!r}])", py)
        py = py.replace(" AND ", " and ").replace(" OR ", " or ")
        if not eval(py, {"have": have, "vals": vals}):
            raise ConditionalCheckFailedException()
    def get_item(self, Key):
        store, k = self._in(Key)
        return {"Item": dict(store[k])} if k in store else {}
    def put_item(self, Item, ConditionExpression=None, ExpressionAttributeNames=None, ExpressionAttributeValues=None):
        store, k = self._in(Item)
        self._check(ConditionExpression, ExpressionAttributeNames, ExpressionAttributeValues, store.get(k))
        store[k] = dict(Item)
    def delete_item(self, Key):
        store, k = self._in(Key)
        store.pop(k, None)
    def update_item(self, Key, UpdateExpression, ConditionExpression, ExpressionAttributeNames, ExpressionAttributeValues,
                    ReturnValues=None):
        """"SET #a = :a, ... [REMOVE #b, ...]" on a row that exists."""
        names, vals, row = ExpressionAttributeNames, ExpressionAttributeValues, self.rows.get(Key["user"])
        assert ConditionExpression.startswith("attribute_exists(#u)")
        self._check(ConditionExpression, names, vals, row)
        sets, _, removes = UpdateExpression[len("SET "):].partition(" REMOVE ")
        for part in sets.split(", "):
            k, v = part.split(" = ")
            row[names[k]] = vals[v]
        for k in filter(None, removes.split(", ")):
            row.pop(names[k], None)
        return {"Attributes": dict(row)} if ReturnValues == "ALL_NEW" else {}
    def query(self, KeyConditionExpression, ExpressionAttributeValues, Limit):
        return {"Items": [dict(v) for v in self.rows.values()][:Limit]}


class FakeIdp:
    """Cognito: a token is good only if it is in this map."""
    def __init__(self): self.tokens, self.calls = {}, 0
    def get_user(self, AccessToken):
        self.calls += 1
        if AccessToken not in self.tokens: raise NotAuthorizedException()
        return {"Username": self.tokens[AccessToken]}
    def admin_get_user(self, UserPoolId, Username):
        if Username.lower() not in {n.lower() for n in self.tokens.values()}: raise UserNotFoundException()
        return {"Username": Username}


def tok(name):
    return "token-for-" + name + "-" + "x" * 30


class PeopleTests(unittest.TestCase):
    def setUp(self):
        h._table, h._s3 = FakeTable(), FakeS3()
        h._people, h._idp = FakePeople(), FakeIdp()
        h._tokens.clear()
        for name in ("Aqmal", "sara_99"):
            h._idp.tokens[tok(name)] = name

    def call(self, method, path, body=None, name=None, token=None):
        r = h.handler(ev(method, path, body, secret=token or (tok(name) if name else None)))
        return r["statusCode"], json.loads(r["body"]), r["headers"]

    def test_nobody_is_listed_until_they_choose_to_be(self):
        self.assertEqual(self.call("GET", "/people")[1]["people"], [])
        self.assertEqual(self.call("GET", "/people/me", name="Aqmal")[1],
                         {"username": "Aqmal", "voice": False, "show": False, "audience": "private", "allow": [], "custom": False})
        self.assertEqual(self.call("PUT", "/people/me", {"show": True}, name="Aqmal")[0], 200)
        self.assertEqual([p["username"] for p in self.call("GET", "/people")[1]["people"]], ["Aqmal"])
        self.assertTrue(self.call("GET", "/people/me", name="Aqmal")[1]["show"])

    def test_leaving_the_list_removes_the_row(self):
        self.call("PUT", "/people/me", {"show": True}, name="Aqmal")
        self.call("PUT", "/people/me", {"show": False}, name="Aqmal")
        self.assertEqual(self.call("GET", "/people")[1]["people"], [])
        self.assertEqual(h._people.rows, {})

    # ---- who sees me: private (not shown), selected (the people I name), anyone ----

    def names(self, viewer=None):
        return sorted(p["username"] for p in self.call("GET", "/people", name=viewer)[1]["people"])

    def test_selected_people_see_me_and_nobody_else_does(self):
        for name in ("Hakim", "lina"):
            h._idp.tokens[tok(name)] = name
        code, me, _ = self.call("PUT", "/people/me", {"show": True, "audience": "selected", "allow": ["Sara_99", "hakim"]}, name="Aqmal")
        self.assertEqual((code, me), (200, {"username": "Aqmal", "show": True, "audience": "selected", "allow": ["Sara_99", "hakim"], "custom": False}))
        self.assertEqual(self.names(), [])                       # the public list (and the web page)
        self.assertEqual(self.names("sara_99"), ["Aqmal"])       # selected, whatever the capitals
        self.assertEqual(self.names("Hakim"), ["Aqmal"])
        self.assertEqual(self.names("lina"), [])                 # logged in, but not selected
        self.assertEqual(self.names("Aqmal"), ["Aqmal"])         # I see myself
        # the reader function behind CloudFront gives only the public list
        r = h.people_public(ev("GET", "/api/people"))
        self.assertEqual(json.loads(r["body"])["people"], [])

    def test_a_personal_list_is_never_kept_and_needs_a_real_token(self):
        self.call("PUT", "/people/me", {"show": True}, name="Aqmal")
        self.assertIn("max-age=5", self.call("GET", "/people")[2]["Cache-Control"])
        self.assertEqual(self.call("GET", "/people", name="sara_99")[2]["Cache-Control"], "no-store")
        self.assertEqual(self.call("GET", "/people", token="made-up-token-" + "y" * 30)[0], 401)

    def test_switching_between_anyone_selected_and_private(self):
        self.call("PUT", "/people/me", {"show": True, "audience": "selected", "allow": ["sara_99"]}, name="Aqmal")
        self.call("PUT", "/people/now", {"state": "running", "category": "Academic", "remaining": 600, "planned": 25}, name="Aqmal")
        # to anyone: the status stays, and the selected names are remembered
        me = self.call("PUT", "/people/me", {"show": True, "audience": "anyone"}, name="Aqmal")[1]
        self.assertEqual((me["audience"], me["allow"]), ("anyone", ["sara_99"]))
        self.assertEqual(self.names(), ["Aqmal"])
        self.assertEqual(self.call("GET", "/people")[1]["people"][0]["state"], "running")
        # back to selected without sending the names again
        self.call("PUT", "/people/me", {"show": True, "audience": "selected"}, name="Aqmal")
        self.assertEqual((self.names(), self.names("sara_99")), ([], ["Aqmal"]))
        # an older app that only says "show": the choice stays as it is
        self.call("PUT", "/people/me", {"show": True}, name="Aqmal")
        self.assertEqual(self.names(), [])
        # private: the row is gone
        me = self.call("PUT", "/people/me", {"show": False}, name="Aqmal")[1]
        self.assertEqual((me["show"], me["audience"]), (False, "private"))
        self.assertEqual(h._people.rows, {})

    def test_a_selected_list_is_checked(self):
        put = lambda body: self.call("PUT", "/people/me", {"show": True, **body}, name="Aqmal")
        self.assertEqual(put({"audience": "friends"})[0], 400)
        self.assertEqual(put({"audience": "selected", "allow": "sara_99"})[0], 400)
        self.assertEqual(put({"audience": "selected", "allow": ["not a name!"]})[0], 400)
        self.assertEqual(put({"audience": "selected", "allow": [f"user_{i}" for i in range(h.ALLOW_MAX + 1)]})[0], 400)
        self.assertEqual(h._people.rows, {})
        # each name once, and never myself
        me = put({"audience": "selected", "allow": ["sara_99", "SARA_99", "aqmal", "Hakim"]})[1]
        self.assertEqual(me["allow"], ["sara_99", "Hakim"])
        self.assertEqual(h._people.rows["aqmal"]["allow"], ["sara_99", "hakim"])

    def test_only_someone_i_am_shown_to_can_nudge_me(self):
        h._idp.tokens[tok("lina")] = "lina"
        self.call("PUT", "/people/me", {"show": True, "audience": "selected", "allow": ["sara_99"]}, name="Aqmal")
        self.call("PUT", "/people/me", {"show": True}, name="sara_99")
        self.call("PUT", "/people/me", {"show": True}, name="lina")
        # lina cannot see Aqmal: for her, Aqmal is not in the list at all
        self.assertEqual(self.call("POST", "/people/nudge", {"to": "Aqmal", "kind": 0}, name="lina")[:2],
                         (404, {"error": "not in the list"}))
        self.assertNotIn("nudgeFrom", h._people.rows["aqmal"])
        self.assertEqual(self.call("POST", "/people/nudge", {"to": "Aqmal", "kind": 1}, name="sara_99")[0], 200)
        mine = [p for p in self.call("GET", "/people", name="Aqmal")[1]["people"] if p["username"] == "Aqmal"][0]
        self.assertEqual((mine["nudge"]["from"], mine["nudge"]["kind"]), ("sara_99", 1))

    def test_a_nudge_does_not_show_a_selected_sender_to_the_public(self):
        self.call("PUT", "/people/me", {"show": True, "audience": "selected", "allow": []}, name="Aqmal")
        self.call("PUT", "/people/me", {"show": True}, name="sara_99")
        self.assertEqual(self.call("POST", "/people/nudge", {"to": "sara_99", "kind": 2}, name="Aqmal")[0], 200)
        public = self.call("GET", "/people")[1]["people"]
        self.assertEqual([p["username"] for p in public], ["sara_99"])
        self.assertNotIn("nudge", public[0])                    # anyone looking: no sender's name
        hers = self.call("GET", "/people", name="sara_99")[1]["people"][0]
        self.assertEqual(hers["nudge"]["from"], "Aqmal")         # the one nudged still sees who it was

    def test_changes_need_a_token_cognito_accepts(self):
        for method, path, body in (("GET", "/people/me", None), ("PUT", "/people/me", {"show": True}),
                                   ("PUT", "/people/now", {"state": "idle"})):
            self.assertEqual(self.call(method, path, body)[0], 401)
            self.assertEqual(self.call(method, path, body, token="made-up-token-" + "y" * 30)[0], 401)
        self.assertEqual(h._people.rows, {})

    def test_the_name_comes_from_cognito_never_from_the_request(self):
        code, body, _ = self.call("PUT", "/people/me", {"show": True, "username": "sara_99"}, name="Aqmal")
        self.assertEqual((code, body["username"]), (200, "Aqmal"))
        self.assertEqual(list(h._people.rows), ["aqmal"])

    def test_status_is_only_kept_for_someone_who_is_shown(self):
        now = {"state": "running", "category": "Academic", "color": "#3987e5", "remaining": 900, "planned": 25}
        self.assertEqual(self.call("PUT", "/people/now", now, name="Aqmal")[0], 409)
        self.assertEqual(h._people.rows, {})
        self.call("PUT", "/people/me", {"show": True}, name="Aqmal")
        self.assertEqual(self.call("PUT", "/people/now", now, name="Aqmal")[0], 200)
        p = self.call("GET", "/people")[1]["people"][0]
        self.assertEqual((p["state"], p["category"], p["color"], p["remaining"], p["planned"]),
                         ("running", "Academic", "#3987e5", 900, 25))

    def test_status_keeps_only_known_checked_fields(self):
        self.call("PUT", "/people/me", {"show": True}, name="Aqmal")
        sent = {"state": "running", "category": "A" * 90, "color": "red; background:url(x)", "remaining": 10 ** 9,
                "name": "Secret thesis", "detail": "chapter 4", "html": "<script>alert(1)</script>"}
        self.assertEqual(self.call("PUT", "/people/now", sent, name="Aqmal")[0], 200)
        p = self.call("GET", "/people")[1]["people"][0]
        self.assertEqual(set(p), {"username", "state", "updatedAt", "category", "remaining"})
        self.assertEqual((len(p["category"]), p["remaining"]), (24, 6 * 3600))
        self.assertNotIn("Secret thesis", json.dumps(h._people.rows))
        self.assertEqual(self.call("PUT", "/people/now", {"state": "dancing"}, name="sara_99")[0], 400)

    def test_the_activitys_name_is_shown_only_when_it_is_sent(self):
        self.both_shown()
        status = {"state": "running", "category": "Personal", "color": "#59a6ff", "remaining": 600, "planned": 25}
        self.call("PUT", "/people/now", {**status, "activity": "  Eat\n<b>lunch</b>\u0007 " + "x" * 90}, name="Aqmal")
        shown = self.person("Aqmal")["activity"]
        self.assertTrue(shown.startswith("Eat <b>lunch</b> x"))          # one line of plain text (pages show it as text)
        self.assertEqual(len(shown), h.ACTIVITY_MAX)
        h._people.rows["aqmal"]["lastNow"] -= 10
        self.call("PUT", "/people/now", status, name="Aqmal")             # switched off: the next status drops it
        self.assertNotIn("activity", self.person("Aqmal"))
        self.call("PUT", "/people/now", {**status, "activity": 7}, name="sara_99")
        self.assertNotIn("activity", self.person("sara_99"))

    def test_status_is_not_taken_too_often(self):
        self.call("PUT", "/people/me", {"show": True}, name="Aqmal")
        now = {"state": "running", "remaining": 60}
        self.assertEqual(self.call("PUT", "/people/now", now, name="Aqmal")[0], 200)
        self.assertEqual(self.call("PUT", "/people/now", now, name="Aqmal")[0], 429)

    def test_choosing_to_be_shown_again_keeps_the_status(self):
        self.call("PUT", "/people/me", {"show": True}, name="Aqmal")
        self.call("PUT", "/people/now", {"state": "break", "remaining": 120}, name="Aqmal")
        self.call("PUT", "/people/me", {"show": True}, name="Aqmal")
        self.assertEqual(self.call("GET", "/people")[1]["people"][0]["state"], "break")

    def test_the_list_may_be_cached_briefly_and_also_answers_under_api(self):
        code, body, headers = self.call("GET", "/api/people")
        self.assertEqual((code, body["people"]), (200, []))
        self.assertEqual(headers["Cache-Control"], "public, max-age=5")
        self.assertEqual(self.call("GET", "/people/me", name="Aqmal")[2]["Cache-Control"], "no-store")

    def test_the_list_function_answers_only_the_list(self):
        self.call("PUT", "/people/me", {"show": True}, name="Aqmal")
        r = h.people_public(ev("GET", "/api/people"))
        self.assertEqual([p["username"] for p in json.loads(r["body"])["people"]], ["Aqmal"])
        for method, path in (("PUT", "/api/people"), ("GET", "/people/me"), ("POST", "/register"), ("PUT", "/people/me")):
            self.assertEqual(h.people_public(ev(method, path, {"show": False}, secret=tok("Aqmal")))["statusCode"], 404)
        self.assertEqual(list(h._people.rows), ["aqmal"])

    def test_a_checked_token_is_not_asked_about_again_at_once(self):
        for _ in range(4):
            self.call("GET", "/people/me", name="Aqmal")
        self.assertEqual(h._idp.calls, 1)

    def both_shown(self):
        for name in ("Aqmal", "sara_99"):
            self.call("PUT", "/people/me", {"show": True}, name=name)

    def person(self, name):
        return next(p for p in self.call("GET", "/people")[1]["people"] if p["username"] == name)

    def test_a_nudge_reaches_the_one_tapped_with_who_sent_it(self):
        self.both_shown()
        self.assertEqual(self.call("POST", "/people/nudge", {"to": "sara_99", "kind": 2}, name="Aqmal")[0], 200)
        n = self.person("sara_99")["nudge"]
        self.assertEqual((n["from"], n["kind"]), ("Aqmal", 2))
        self.assertNotIn("nudge", self.person("Aqmal"))

    def test_a_nudge_carries_the_sound_its_sender_chose(self):
        self.both_shown()
        self.assertEqual(self.call("POST", "/people/nudge", {"to": "sara_99", "kind": 1, "sound": 4}, name="Aqmal")[0], 200)
        self.assertEqual(self.person("sara_99")["nudge"]["sound"], 4)
        for bad in (h.NUDGE_SOUNDS, -1, "tada.wav", True, 1.5):
            self.assertEqual(self.call("POST", "/people/nudge", {"to": "Aqmal", "kind": 1, "sound": bad}, name="sara_99")[0], 400)
        self.assertEqual(self.call("POST", "/people/nudge", {"to": "Aqmal", "kind": 1}, name="sara_99")[0], 200)   # an older app
        self.assertEqual(self.person("Aqmal")["nudge"]["sound"], 0)

    def test_a_nudge_is_a_number_never_words(self):
        self.both_shown()
        for body in ({"to": "sara_99", "kind": 99}, {"to": "sara_99", "kind": "you are bad"}, {"to": "sara_99", "kind": True},
                     {"to": "sara_99", "kind": 0.5}, {"to": "<b>", "kind": 0}, {"kind": 0}, {"to": "Aqmal", "kind": 0}):
            self.assertEqual(self.call("POST", "/people/nudge", body, name="Aqmal")[0], 400, body)
        self.call("POST", "/people/nudge", {"to": "sara_99", "kind": 1, "text": "you are bad"}, name="Aqmal")
        self.assertNotIn("you are bad", json.dumps(h._people.rows))

    def test_only_shown_people_nudge_and_are_nudged(self):
        self.assertEqual(self.call("POST", "/people/nudge", {"to": "sara_99", "kind": 0})[0], 401)
        self.call("PUT", "/people/me", {"show": True}, name="sara_99")
        self.assertEqual(self.call("POST", "/people/nudge", {"to": "sara_99", "kind": 0}, name="Aqmal")[0], 409)   # sender hidden
        self.assertNotIn("nudge", self.person("sara_99"))
        self.call("PUT", "/people/me", {"show": True}, name="Aqmal")
        self.call("PUT", "/people/me", {"show": False}, name="sara_99")
        self.assertEqual(self.call("POST", "/people/nudge", {"to": "sara_99", "kind": 0}, name="Aqmal")[0], 404)   # nobody there
        self.assertEqual(list(h._people.rows), ["aqmal"])

    def test_nudges_are_not_taken_too_often(self):
        self.both_shown()
        self.assertEqual(self.call("POST", "/people/nudge", {"to": "sara_99", "kind": 0}, name="Aqmal")[0], 200)
        self.assertEqual(self.call("POST", "/people/nudge", {"to": "sara_99", "kind": 0}, name="Aqmal")[0], 429)   # the sender waits
        h._people.rows["aqmal"]["lastNudge"] -= h.NUDGE_SECONDS_PER_SENDER + 1
        self.assertEqual(self.call("POST", "/people/nudge", {"to": "sara_99", "kind": 1}, name="Aqmal")[0], 429)   # she was just nudged
        self.assertEqual(self.person("sara_99")["nudge"]["kind"], 0)
        h._people.rows["sara_99"]["nudgeAt"] -= h.NUDGE_SECONDS_PER_PERSON + 1
        h._people.rows["aqmal"]["lastNudge"] -= h.NUDGE_SECONDS_PER_SENDER + 1
        self.assertEqual(self.call("POST", "/people/nudge", {"to": "sara_99", "kind": 1}, name="Aqmal")[0], 200)

    def test_a_status_change_keeps_the_nudge_and_an_old_nudge_leaves_the_list(self):
        self.both_shown()
        self.call("POST", "/people/nudge", {"to": "sara_99", "kind": 3}, name="Aqmal")
        self.assertEqual(self.call("PUT", "/people/now", {"state": "running", "category": "Soul", "remaining": 60}, name="sara_99")[0], 200)
        p = self.person("sara_99")
        self.assertEqual((p["state"], p["category"], p["nudge"]["kind"]), ("running", "Soul", 3))
        # going idle drops the old status fields but not the nudge
        h._people.rows["sara_99"]["lastNow"] -= 10
        self.call("PUT", "/people/now", {"state": "idle"}, name="sara_99")
        self.assertNotIn("category", h._people.rows["sara_99"])
        self.assertEqual(self.person("sara_99")["nudge"]["kind"], 3)
        h._people.rows["sara_99"]["nudgeAt"] -= h.NUDGE_SHOWN_SECONDS + 1
        self.assertNotIn("nudge", self.person("sara_99"))

    # ---- own words and an own sound ----

    @staticmethod
    def wav(seconds=1.0, rate=16000):
        pcm = b"\x01\x00" * int(seconds * rate)
        return (b"RIFF" + struct.pack("<I", 36 + len(pcm)) + b"WAVEfmt " +
                struct.pack("<IHHIIHH", 16, 1, 1, rate, rate * 2, 2, 16) + b"data" + struct.pack("<I", len(pcm)) + pcm)

    def put_voice(self, name, wav=None):
        return self.call("PUT", "/people/voice", {"wav": base64.b64encode(wav or self.wav()).decode()}, name=name)

    def allow_custom(self, name):
        return self.call("PUT", "/people/me", {"show": True, "custom": True}, name=name)

    def mine(self, name):
        rows = self.call("GET", "/people", name=name)[1]["people"]
        return next(p for p in rows if p["username"] == name)

    def test_own_words_reach_only_someone_who_allows_them_and_only_they_see_them(self):
        self.both_shown()
        nudge = {"to": "sara_99", "kind": 0, "text": " Jom\nstudy  <b>now</b> " + "x" * 90}
        self.assertEqual(self.call("POST", "/people/nudge", nudge, name="Aqmal")[0], 403)
        self.assertNotIn("nudgeFrom", h._people.rows["sara_99"])
        self.assertTrue(self.allow_custom("sara_99")[1]["custom"])
        self.assertTrue(next(p for p in self.call("GET", "/people", name="Aqmal")[1]["people"] if p["username"] == "sara_99")["custom"])
        self.assertNotIn("custom", self.person("sara_99"))
        self.assertEqual(self.call("POST", "/people/nudge", nudge, name="Aqmal")[0], 200)   # the refusal did not use the turn up
        text = self.mine("sara_99")["nudge"]["text"]
        self.assertTrue(text.startswith("Jom study <b>now</b> x"))
        self.assertEqual(len(text), h.TEXT_MAX)
        self.assertNotIn("nudge", self.person("sara_99"))                # not the public
        self.assertNotIn("Jom", json.dumps(self.call("GET", "/people", name="Aqmal")[1]))
        # the next, plain nudge leaves nothing behind
        h._people.rows["sara_99"]["nudgeAt"] -= 60
        h._people.rows["aqmal"]["lastNudge"] -= 60
        self.call("POST", "/people/nudge", {"to": "sara_99", "kind": 2}, name="Aqmal")
        self.assertEqual(set(self.mine("sara_99")["nudge"]), {"from", "at", "kind", "sound"})

    def test_custom_is_a_choice_that_can_be_taken_back_and_is_checked(self):
        self.both_shown()
        self.allow_custom("sara_99")
        self.call("PUT", "/people/me", {"show": True, "audience": "anyone"}, name="sara_99")   # kept by other changes
        self.assertTrue(self.call("GET", "/people/me", name="sara_99")[1]["custom"])
        self.call("PUT", "/people/me", {"show": True, "custom": False}, name="sara_99")
        self.assertEqual(self.call("POST", "/people/nudge", {"to": "sara_99", "kind": 0, "text": "hi"}, name="Aqmal")[0], 403)
        self.assertEqual(self.call("PUT", "/people/me", {"show": True, "custom": "yes"}, name="sara_99")[0], 400)
        for bad in (7, ["x"], None):
            self.assertEqual(self.call("POST", "/people/nudge", {"to": "sara_99", "kind": 0, "text": bad}, name="Aqmal")[0], 400)
        # own words to someone who cannot be seen say no more than "not in the list"
        self.call("PUT", "/people/me", {"show": True, "audience": "selected", "allow": ["hakim"]}, name="sara_99")
        self.assertEqual(self.call("POST", "/people/nudge", {"to": "sara_99", "kind": 0, "text": "hi"}, name="Aqmal")[0], 404)

    def test_an_own_sound_is_heard_by_the_one_nudged_only(self):
        self.both_shown()
        self.allow_custom("sara_99")
        self.assertEqual(self.put_voice("Aqmal")[0], 200)
        self.assertTrue(self.call("GET", "/people/me", name="Aqmal")[1]["voice"])
        self.assertEqual(self.call("GET", "/people/voice", name="sara_99")[0], 404)      # nothing sent yet
        self.assertEqual(self.call("POST", "/people/nudge", {"to": "sara_99", "kind": 1, "voice": True}, name="Aqmal")[0], 200)
        self.assertTrue(self.mine("sara_99")["nudge"]["voice"])
        self.assertNotIn("voice", self.person("sara_99")["nudge"])
        self.assertEqual(base64.b64decode(self.call("GET", "/people/voice", name="sara_99")[1]["wav"]), self.wav())
        self.assertEqual(self.call("GET", "/people/voice", name="Aqmal")[0], 404)
        self.assertEqual(self.call("GET", "/people/voice")[0], 401)
        self.call("DELETE", "/people/voice", name="Aqmal")                                # taken back: gone for good
        self.assertEqual(h._s3.objects, {})
        self.assertEqual(self.call("GET", "/people/voice", name="sara_99")[0], 404)
        self.assertFalse(self.call("GET", "/people/me", name="Aqmal")[1]["voice"])

    def test_a_new_sound_replaces_the_old_one(self):
        self.put_voice("Aqmal")
        self.assertEqual(self.put_voice("Aqmal")[0], 429)
        h._people.other[("voice", "aqmal")]["at"] -= 60
        self.assertEqual(self.put_voice("Aqmal", self.wav(2))[0], 200)
        self.assertEqual(len(h._s3.objects), 1)

    def test_only_the_apps_own_kind_of_sound_is_stored(self):
        good = self.wav(5)
        self.assertEqual(len(good), h.VOICE_MAX)
        for bad in (b"<script>", good + b"xx", self.wav(5.1), self.wav(1, 44100), self.wav()[:-2], self.wav(0), b"RIFF" + b"x" * 500):
            self.assertNotEqual(self.put_voice("Aqmal", bad)[0], 200)
        self.assertEqual(self.call("PUT", "/people/voice", {"wav": "!!"}, name="Aqmal")[0], 400)
        self.assertEqual(self.call("PUT", "/people/voice", '["x"]', name="Aqmal")[0], 400)
        self.assertEqual(h._s3.objects, {})
        self.assertEqual(self.put_voice("Aqmal", good)[0], 200)
        self.assertEqual(self.call("PUT", "/people/voice", {"wav": base64.b64encode(good).decode()})[0], 401)

    # ---- a new username ----

    def later(self, account, seconds=None):
        """Time passes for this account's last change of name."""
        h._people.other[("owner", account.lower())]["at"] -= seconds or h.RENAME_SECONDS + 1

    def test_a_new_username_is_who_i_am_everywhere(self):
        self.both_shown()
        self.call("PUT", "/people/now", {"state": "running", "category": "Study", "color": "#59a6ff", "remaining": 900, "planned": 25}, name="Aqmal")
        code, body, _ = self.call("PUT", "/people/name", {"username": "Nik_02"}, name="Aqmal")
        self.assertEqual((code, body["username"], body["show"]), (200, "Nik_02", True))
        self.assertEqual(self.call("GET", "/people/me", name="Aqmal")[1]["username"], "Nik_02")   # same account, new name
        self.assertEqual(sorted(self.names()), ["Nik_02", "sara_99"])
        self.assertEqual(self.person("Nik_02")["category"], "Study")                               # the status came along
        self.assertEqual(self.call("POST", "/people/nudge", {"to": "Nik_02", "kind": 1}, name="sara_99")[0], 200)
        self.assertEqual(self.person("Nik_02")["nudge"]["from"], "sara_99")
        h._people.rows["nik_02"]["lastNow"] -= 10
        self.assertEqual(self.call("PUT", "/people/now", {"state": "idle"}, name="Aqmal")[0], 200)
        self.assertEqual(self.call("POST", "/people/nudge", {"to": "sara_99", "kind": 0}, name="Aqmal")[0], 200)
        self.assertEqual(self.person("sara_99")["nudge"]["from"], "Nik_02")

    def test_someone_who_is_not_shown_can_change_their_name_too(self):
        self.assertEqual(self.call("PUT", "/people/name", {"username": "Nik_02"}, name="Aqmal")[1],
                         {"username": "Nik_02", "show": False, "audience": "private", "allow": [], "custom": False})
        self.assertEqual(h._people.rows, {})
        self.call("PUT", "/people/me", {"show": True}, name="Aqmal")
        self.assertEqual(self.names(), ["Nik_02"])

    def test_a_name_in_use_cannot_be_taken(self):
        h._idp.tokens[tok("lina")] = "lina"
        self.assertEqual(self.call("PUT", "/people/name", {"username": "SARA_99"}, name="Aqmal")[0], 409)   # an account's own
        self.assertNotIn(("name", "sara_99"), h._people.other)
        self.assertEqual(self.call("PUT", "/people/name", {"username": "Nik_02"}, name="Aqmal")[0], 200)
        self.assertEqual(self.call("PUT", "/people/name", {"username": "nik_02"}, name="lina")[0], 409)      # someone's new one
        self.assertEqual(self.call("PUT", "/people/name", {"username": "aqmal"}, name="lina")[0], 409)       # their first one: still theirs
        self.assertEqual(self.call("GET", "/people/me", name="lina")[1]["username"], "lina")
        os.environ["PEOPLE_TABLE"] = "people"
        try:
            with self.assertRaises(Exception):
                h.pre_signup({"userName": "NIK_02"})                                                         # nor by signing up
            self.assertEqual(h.pre_signup({"userName": "hakim"})["userName"], "hakim")
        finally:
            del os.environ["PEOPLE_TABLE"]

    def test_a_name_given_up_is_kept_from_others_for_a_while(self):
        h._idp.tokens[tok("lina")] = "lina"
        self.call("PUT", "/people/name", {"username": "Nik_02"}, name="Aqmal")
        self.later("Aqmal")
        self.assertEqual(self.call("PUT", "/people/name", {"username": "Nik_03"}, name="Aqmal")[0], 200)
        self.assertEqual(self.call("PUT", "/people/name", {"username": "Nik_02"}, name="lina")[0], 409)
        h._people.other[("name", "nik_02")]["until"] -= h.NAME_HELD_SECONDS + 1
        self.assertEqual(self.call("PUT", "/people/name", {"username": "Nik_02"}, name="lina")[0], 200)
        self.later("Aqmal")
        self.assertEqual(self.call("PUT", "/people/name", {"username": "Nik_02"}, name="Aqmal")[0], 409)     # now it is lina's

    def test_going_back_to_the_first_name(self):
        self.both_shown()
        self.call("PUT", "/people/name", {"username": "Nik_02"}, name="Aqmal")
        self.assertEqual(self.call("PUT", "/people/name", {"username": "Nik_03"}, name="Aqmal")[0], 429)     # not twice in a minute
        self.later("Aqmal")
        self.assertEqual(self.call("DELETE", "/people/name", name="Aqmal")[1]["username"], "Aqmal")
        self.assertEqual(sorted(self.names()), ["Aqmal", "sara_99"])
        self.assertNotIn(("owner", "aqmal"), h._people.other)
        self.assertIn("until", h._people.other[("name", "nik_02")])
        self.assertEqual(self.call("PUT", "/people/name", {"username": "Nik_02"}, name="Aqmal")[0], 200)     # and theirs to take again

    def test_only_capitals_changed(self):
        self.both_shown()
        self.assertEqual(self.call("PUT", "/people/name", {"username": "AQMAL"}, name="Aqmal")[1]["username"], "Aqmal")
        self.call("PUT", "/people/name", {"username": "nik_02"}, name="Aqmal")
        self.later("Aqmal")
        self.assertEqual(self.call("PUT", "/people/name", {"username": "Nik_02"}, name="Aqmal")[1]["username"], "Nik_02")
        self.assertEqual(sorted(self.names()), ["Nik_02", "sara_99"])
        self.assertNotIn("until", h._people.other[("name", "nik_02")])

    def test_a_new_name_is_checked_and_needs_a_real_token(self):
        for bad in ("ab", "a b", "<b>x</b>", "x" * 21, 7, None):
            self.assertEqual(self.call("PUT", "/people/name", {"username": bad}, name="Aqmal")[0], 400)
        self.assertEqual(self.call("PUT", "/people/name", {"username": "Nik_02"}, token="made-up-" + "x" * 30)[0], 401)
        self.assertEqual(h._people.other, {})

    def test_only_plain_usernames_can_sign_up(self):
        for good in ("Aqmal", "sara_99", "abc", "A" * 20):
            self.assertEqual(h.pre_signup({"userName": good})["userName"], good)
        for bad in ("ab", "A" * 21, "a b", "<b>x</b>", "nik@mail.com", "名前名前", "", None):
            with self.assertRaises(Exception):
                h.pre_signup({"userName": bad})

if __name__ == "__main__":
    unittest.main()
