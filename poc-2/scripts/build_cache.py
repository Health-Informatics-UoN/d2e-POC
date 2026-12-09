#!/usr/bin/env python3
"""Full DuckDB cache build for the Demo dataset with D2E's own Prefect cache flow (create_cachedb_file_plugin).

Starts the flow through D2E's authenticated API, POST /d2e/jobplugins/cachedb/create-file {"datasetId": ...},
exactly as D2E does, then waits until the Prefect flow run reaches a terminal state.

The flow re-copies the dataset's whole CDM schema (demo_cdm, about 40 tables, including demo_cdm.cohort and
demo_cdm.cohort_definition used by PoC 1), rebuilds the concept search indexes, and copies the results schema
(demo_cdm_results, about 39 tables, including cohort and cohort_definition used by PoC 2). It takes about a minute
on the demo data. Use it for PoC 1 and as PoC 2's initial cache setup. (WebAPI's "Refresh cache" button is not
used: after the first D2E restart it fails on encrypted credentials and detaches the cache.)

Run from the repository root:   python3 -I poc-1/scripts/build_cache.py      (or poc-2/scripts/build_cache.py)
You sign in as a D2E system administrator (the /jobplugins scope) at a prompt; the password is read hidden, the
access token is held in memory only and never printed or stored. Python 3 standard library only.

Environment (optional):
  D2E_BASE_URL  public D2E URL (default https://localhost)
  DATASET_ID    portal dataset id, if more than one dataset uses schemas demo_cdm / demo_cdm_results
Assumes the default container names of this repository's docker-compose (project name "d2e").
"""
import base64
import getpass
import hashlib
import http.cookiejar
import json
import os
import re
import secrets
import ssl
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

BASE = os.environ.get("D2E_BASE_URL", "https://localhost")
CADDY_ROOT_CERT = ["docker", "exec", "d2e-caddy", "cat", "/data/caddy/pki/authorities/local/root.crt"]
CACHEDB_CREATE = f"{BASE}/d2e/jobplugins/cachedb/create-file"
ALP_PSQL = ["docker", "exec", "-i", "d2e-minerva-postgres-1", "psql", "-U", "postgres", "-d", "alp", "-v", "ON_ERROR_STOP=1",
            "-At", "-c", "SET default_transaction_read_only=on", "-c"]


def alp(sql: str) -> list:
    """Read-only query against D2E's own database (portal and Prefect metadata). Returns non-empty output lines."""
    out = subprocess.run(ALP_PSQL + [sql], check=True, capture_output=True, text=True).stdout
    return [line for line in out.splitlines() if line and line != "SET"]


def demo_dataset_id() -> str:
    if os.environ.get("DATASET_ID"):
        return os.environ["DATASET_ID"]
    ids = alp("SELECT id FROM portal.dataset WHERE schema_name = 'demo_cdm' AND result_schema_name = 'demo_cdm_results'")
    if len(ids) != 1:
        die(f"expected exactly one dataset with schemas demo_cdm / demo_cdm_results, found {len(ids)}; set DATASET_ID")
    return ids[0]


def active_cache_runs() -> int:
    return int(alp("SELECT count(*) FROM public.flow_run fr JOIN public.flow f ON f.id = fr.flow_id "
                   "WHERE f.name = 'create_cachedb_file_plugin' "
                   "AND fr.state_type IN ('SCHEDULED','PENDING','RUNNING','PAUSED','CANCELLING')")[0])


def die(msg: str, code: int = 1):
    print(f"ERROR: {msg}", file=sys.stderr)
    sys.exit(code)


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None                                                # surface 3xx to the caller


class Client:
    def __init__(self):
        try:
            cadata = subprocess.run(CADDY_ROOT_CERT, check=True, capture_output=True, text=True).stdout
        except (OSError, subprocess.CalledProcessError) as e:
            die(f"could not read Caddy's root CA certificate from d2e-caddy ({e}); refusing to continue without TLS verification")
        self.ctx = ssl.create_default_context(cadata=cadata)
        self.jar = http.cookiejar.CookieJar()
        self.opener = urllib.request.build_opener(
            urllib.request.HTTPSHandler(context=self.ctx),
            urllib.request.HTTPCookieProcessor(self.jar),
            _NoRedirect())

    def request(self, method, url, *, json_body=None, form=None, headers=None):
        data, hdrs = None, dict(headers or {})
        if json_body is not None:
            data, hdrs["Content-Type"] = json.dumps(json_body).encode(), "application/json"
        elif form is not None:
            data, hdrs["Content-Type"] = urllib.parse.urlencode(form).encode(), "application/x-www-form-urlencoded"
        req = urllib.request.Request(url, data=data, method=method, headers=hdrs)
        try:
            with self.opener.open(req, timeout=60) as r:
                return r.status, dict(r.headers), r.read()
        except urllib.error.HTTPError as e:                        # includes 3xx (no auto-redirect) and 4xx/5xx
            return e.code, dict(e.headers), e.read()


def portal_oidc_settings(c: Client) -> dict:
    status, _, body = c.request("GET", f"{BASE}/d2e/portal/env.js")
    if status != 200:
        die(f"portal env.js returned HTTP {status}")
    m = re.search(r'"REACT_APP_IDP_OIDC_CONFIG"\s*:\s*("(?:[^"\\]|\\.)*")', body.decode())
    if not m:
        die("could not find REACT_APP_IDP_OIDC_CONFIG in the portal's env.js")
    cfg = json.loads(json.loads(m.group(1)).replace("{window.location.origin}", BASE))
    ac = cfg.get("authority_configuration", {})
    return {"client_id": cfg["client_id"], "redirect_uri": cfg["redirect_uri"], "scope": cfg["scope"],
            "authorization_endpoint": ac["authorization_endpoint"], "token_endpoint": ac["token_endpoint"]}


def start_interaction(c: Client, oidc: dict):
    verifier = secrets.token_urlsafe(64)
    challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
    state = secrets.token_urlsafe(16)
    q = urllib.parse.urlencode({"client_id": oidc["client_id"], "redirect_uri": oidc["redirect_uri"],
                                "response_type": "code", "scope": oidc["scope"], "state": state,
                                "code_challenge": challenge, "code_challenge_method": "S256", "prompt": "login"})
    status, headers, _ = c.request("GET", f"{oidc['authorization_endpoint']}?{q}")
    location = headers.get("Location", "")
    if status not in (302, 303) or "/sign-in" not in location:
        die(f"authorization request did not lead to the sign-in page (HTTP {status})")
    status, _, _ = c.request("PUT", f"{BASE}/api/experience", json_body={"interactionEvent": "SignIn"},
                             headers={"Origin": BASE, "Referer": f"{BASE}/sign-in"})
    if status not in (200, 204):
        die(f"Logto did not open a sign-in interaction (HTTP {status})")
    return verifier, state


def sign_in_and_get_token(c: Client, oidc: dict) -> str:
    verifier, state = start_interaction(c, oidc)
    user = input("D2E username or email: ").strip()
    password = getpass.getpass("D2E password (hidden): ")
    if not user or not password:
        die("username and password are required")
    ident_type = "email" if "@" in user else "username"
    hdr = {"Origin": BASE, "Referer": f"{BASE}/sign-in"}
    status, _, body = c.request("POST", f"{BASE}/api/experience/verification/password", headers=hdr,
                                json_body={"identifier": {"type": ident_type, "value": user}, "password": password})
    password = None                                                 # drop the reference as soon as it is used
    if status != 200:
        die(f"sign-in rejected (HTTP {status}). Wrong credentials, or the account needs MFA/SSO")
    verification_id = json.loads(body).get("verificationId")
    status, _, _ = c.request("POST", f"{BASE}/api/experience/identification", headers=hdr,
                             json_body={"verificationId": verification_id})
    if status not in (200, 204):
        die(f"identification step failed (HTTP {status})")
    status, _, body = c.request("POST", f"{BASE}/api/experience/submit", headers=hdr)   # no body, as in Logto's own client
    if status != 200:
        die(f"sign-in submit failed (HTTP {status})")
    url = json.loads(body).get("redirectTo", "")
    for _ in range(10):                                             # follow Logto's redirects to the portal redirect_uri
        if url.startswith(oidc["redirect_uri"]):
            break
        status, headers, _ = c.request("GET", url, headers={"Referer": f"{BASE}/sign-in"})
        nxt = headers.get("Location")
        if status not in (302, 303) or not nxt:
            die(f"unexpected response while completing sign-in (HTTP {status})")
        url = urllib.parse.urljoin(url, nxt)
    else:
        die("too many redirects while completing sign-in")
    params = urllib.parse.parse_qs(urllib.parse.urlsplit(url).query)
    if params.get("state", [""])[0] != state:
        die("state mismatch in the authorization response; aborting")
    code = params.get("code", [""])[0] or die("no authorization code in the redirect")
    status, _, body = c.request("POST", oidc["token_endpoint"], form={
        "grant_type": "authorization_code", "client_id": oidc["client_id"],
        "redirect_uri": oidc["redirect_uri"], "code": code, "code_verifier": verifier})
    token = json.loads(body).get("access_token") if status == 200 else None
    if not token:
        die(f"token exchange failed (HTTP {status})")
    print("Signed in; access token obtained (held in memory only).")
    return token


def main():
    dataset_id = demo_dataset_id()
    if active_cache_runs():
        die("a create_cachedb_file_plugin flow run is already active; wait for it to finish", 2)
    c = Client()
    oidc = portal_oidc_settings(c)
    print(f"TLS verified against Caddy's local root CA; portal OIDC settings loaded (scope: {oidc['scope']}).")
    print(f"About to POST {CACHEDB_CREATE} with {json.dumps({'datasetId': dataset_id})}")
    print("This rebuilds the Demo dataset's DuckDB cache (CDM schema, search indexes and results schema).")
    if input("Type RUN CACHEDB to continue: ").strip() != "RUN CACHEDB":
        die("not confirmed; nothing sent", 3)

    token = sign_in_and_get_token(c, oidc)
    status, _, body = c.request("POST", CACHEDB_CREATE, json_body={"datasetId": dataset_id},
                                headers={"Authorization": f"Bearer {token}"})
    token = None
    try:
        run_id = json.loads(body.decode(errors="replace")).get("flowRunId", "")
    except ValueError:
        run_id = ""
    if status in (401, 403):
        die(f"HTTP {status}: the account is not authorised for /jobplugins (needs a D2E system administrator)", 2)
    if status != 200 or not re.fullmatch(r"[0-9a-f-]{36}", run_id or ""):
        die(f"the flow run was not created (HTTP {status}); nothing to wait for", 2)
    print(f"Prefect flow run {run_id} created; waiting for it to finish ...")

    state, waited = "", 0
    while waited <= 3600:
        rows = alp(f"SELECT state_type FROM public.flow_run WHERE id = '{run_id}'")
        state = rows[0] if rows else ""
        if state in ("COMPLETED", "FAILED", "CRASHED", "CANCELLED"):
            break
        time.sleep(10)
        waited += 10
    print(f"flow run {run_id}: {state or 'unknown'} after about {waited} s")
    sys.exit(0 if state == "COMPLETED" else 1)


if __name__ == "__main__":
    main()
