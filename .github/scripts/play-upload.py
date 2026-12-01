#!/usr/bin/env python3
# Copyright (c) 2026 InfAI (CC SES)
#
# Uploads an App Bundle to a Google Play track and rolls it out there.
# Usage: play-upload.py <aab> <track> <version code> <release name>
#
# Authenticates with the service account key JSON in PLAY_SERVICE_ACCOUNT, or,
# for a local run, with an access token in PLAY_ACCESS_TOKEN. Standard library
# and the openssl CLI only, so the runner needs no packages.
# See docs/releases-and-versioning.md.
import base64
import json
import os
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request

PACKAGE = "org.infai.optimise.mobile_app"
API = f"https://androidpublisher.googleapis.com/androidpublisher/v3/applications/{PACKAGE}"
UPLOAD = f"https://androidpublisher.googleapis.com/upload/androidpublisher/v3/applications/{PACKAGE}"
SCOPE = "https://www.googleapis.com/auth/androidpublisher"
ATTEMPTS = 3


def b64url(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def service_account_token(key):
    """OAuth 2.0 JWT bearer grant (RFC 7523) as Google documents it for
    service accounts: a JWT signed with RS256 by the account's private key,
    exchanged at its token_uri for an access token valid one hour."""
    now = int(time.time())
    header = b64url(json.dumps({"alg": "RS256", "typ": "JWT"}).encode())
    claims = b64url(json.dumps({
        "iss": key["client_email"], "scope": SCOPE, "aud": key["token_uri"],
        "iat": now, "exp": now + 3600,
    }).encode())
    signing_input = f"{header}.{claims}".encode()
    with tempfile.TemporaryDirectory() as directory:
        key_file = os.path.join(directory, "key.pem")
        with open(os.open(key_file, os.O_WRONLY | os.O_CREAT, 0o600), "w") as f:
            f.write(key["private_key"])
        signature = subprocess.run(["openssl", "dgst", "-sha256", "-sign", key_file],
                                   input=signing_input, capture_output=True, check=True).stdout
    body = urllib.parse.urlencode({
        "grant_type": "urn:ietf:params:oauth:grant-type:jwt-bearer",
        "assertion": f"{header}.{claims}.{b64url(signature)}",
    }).encode()
    request = urllib.request.Request(key["token_uri"], data=body, method="POST")
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            return json.load(response)["access_token"]
    except urllib.error.HTTPError as e:
        raise SystemExit(f"token request -> {e.code} {e.read()[:300].decode(errors='replace')}") from None


def access_token():
    if os.environ.get("PLAY_ACCESS_TOKEN"):
        return os.environ["PLAY_ACCESS_TOKEN"]
    if os.environ.get("PLAY_SERVICE_ACCOUNT"):
        return service_account_token(json.loads(os.environ["PLAY_SERVICE_ACCOUNT"]))
    raise SystemExit("set PLAY_SERVICE_ACCOUNT or PLAY_ACCESS_TOKEN")


class PlayError(Exception):
    def __init__(self, message, status=None):
        super().__init__(message)
        self.status = status

    @property
    def retryable(self):
        # No status: the connection failed. 409: another edit was committed.
        return self.status is None or self.status in (409, 429) or self.status >= 500


def call(token, method, url, body=None, content_type="application/json"):
    headers = {"Authorization": "Bearer " + token}
    if body is not None:
        headers["Content-Type"] = content_type
    request = urllib.request.Request(url, data=body, method=method, headers=headers)
    try:
        with urllib.request.urlopen(request, timeout=600) as response:
            raw = response.read()
            return json.loads(raw) if raw else {}
    except urllib.error.HTTPError as e:
        raw = e.read()
        try:
            error = json.loads(raw).get("error", {})
            message = f"{error.get('status')}: {error.get('message')}"
        except ValueError:
            message = raw[:200].decode(errors="replace")
        raise PlayError(f"{method} {url.split(PACKAGE, 1)[-1]} -> {e.code} {message}", e.code) from None
    except OSError as e:
        raise PlayError(f"{method} {url.split(PACKAGE, 1)[-1]} -> {e}") from None


def publish(token, aab, track, version_code, name):
    edit = call(token, "POST", f"{API}/edits")["id"]
    committed = False
    try:
        # A re-run finds the bundle from an earlier attempt: Play accepts each
        # version code once, so it is assigned instead of uploaded again.
        bundles = call(token, "GET", f"{API}/edits/{edit}/bundles").get("bundles", [])
        if any(str(b["versionCode"]) == version_code for b in bundles):
            print(f"bundle {version_code} already uploaded")
        else:
            with open(aab, "rb") as f:
                bundle = call(token, "POST", f"{UPLOAD}/edits/{edit}/bundles?uploadType=media",
                              f.read(), "application/octet-stream")
            if str(bundle["versionCode"]) != version_code:
                raise SystemExit(f"bundle has version code {bundle['versionCode']}, expected {version_code}")
            print(f"uploaded bundle {version_code}, sha256 {bundle.get('sha256')}")

        # Track names of custom closed tests may hold a slash ("Main/Master").
        path = urllib.parse.quote(track, safe="")
        release = {"name": name, "versionCodes": [version_code], "status": "completed"}
        call(token, "PUT", f"{API}/edits/{edit}/tracks/{path}",
             json.dumps({"track": track, "releases": [release]}).encode())
        try:
            call(token, "POST", f"{API}/edits/{edit}:commit")
            print(f"released {version_code} to {track}")
        except PlayError as e:
            # Play refuses to send changes for review on its own in some
            # states, for example after a rejected update. The release is then
            # saved, and someone sends it for review in the Play Console.
            if e.status != 400 or "changesNotSentForReview" not in str(e):
                raise
            call(token, "POST", f"{API}/edits/{edit}:commit?changesNotSentForReview=true")
            print(f"::warning::{version_code} is on {track} but not sent for review: "
                  "send it in the Play Console under Publishing overview")
        committed = True
    finally:
        if not committed:
            try:
                call(token, "DELETE", f"{API}/edits/{edit}")
            except Exception:
                pass  # keep the error that ended the edit


def main():
    if len(sys.argv) != 5:
        raise SystemExit("usage: play-upload.py <aab> <track> <version code> <release name>")
    aab, track, version_code, name = sys.argv[1:]
    token = access_token()
    # Committing fails when another edit was committed in the meantime, for
    # example by a dev and a master run at once, and a connection can drop
    # during the upload. Then the whole edit is repeated; other errors, such as
    # a missing permission, end the run at once.
    for attempt in range(1, ATTEMPTS + 1):
        try:
            publish(token, aab, track, version_code, name)
            return
        except PlayError as e:
            print(f"attempt {attempt}: {e}", file=sys.stderr)
            if attempt == ATTEMPTS or not e.retryable:
                raise SystemExit(1)
            time.sleep(30)


if __name__ == "__main__":
    main()
