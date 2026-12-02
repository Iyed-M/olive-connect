"""Verify that a real field alert reaches an open SSE stream through Nginx."""

import http.client
import json
import secrets
import ssl
import sys
import time
from contextlib import closing
from urllib.parse import urlencode

context = ssl.create_default_context(cafile=sys.argv[1])


def request(path, expected, *, method="POST", token=None, payload=None, multipart=False):
    headers = {}
    if token is not None:
        headers["Authorization"] = f"Bearer {token}"
    if payload is not None:
        body = json.dumps(payload)
        headers["Content-Type"] = "application/json"
        if multipart:
            boundary = secrets.token_hex(16)
            headers["Content-Type"] = f"multipart/form-data; boundary={boundary}"
            body = (
                f"--{boundary}\r\nContent-Disposition: form-data; name=\"data\"\r\n"
                f"Content-Type: application/json\r\n\r\n{body}\r\n--{boundary}--\r\n"
            )
    else:
        body = None
    with closing(http.client.HTTPSConnection("localhost", context=context, timeout=10)) as connection:
        connection.request(method, path, body, headers)
        with connection.getresponse() as response:
            if response.status != expected:
                raise SystemExit(f"{method} {path} returned {response.status}; expected {expected}")
            return json.load(response)


def login(email, password):
    return request("/api/auth/login", 200, payload={"email": email, "password": password})["accessToken"]


def create_demo_user(role, profile=None):
    email = f"hosting-{role.lower()}-{secrets.token_hex(6)}@example.test"
    password = secrets.token_urlsafe(24)
    request("/api/users", 201, token=admin, payload={
        "email": email, "password": password, "firstName": "Hosting",
        "lastName": "Validation", "roles": [role], "farmerProfile": profile,
    })
    return login(email, password)


admin_email, admin_password = sys.stdin.read().splitlines()
admin = login(admin_email, admin_password)
manager = create_demo_user("COLLECTION_MANAGER")
farmer = create_demo_user("FARMER", {
    "memberNumber": f"HOSTING-{secrets.token_hex(5)}",
    "cin": f"{secrets.randbelow(100_000_000):08d}", "delegation": "SFAX_VILLE",
})
location = {"type": "Point", "coordinates": [10.7603, 34.7998]}
orchard = request("/api/orchards", 201, token=farmer, payload={
    "name": "Hosting validation orchard", "location": location,
    "plots": [{"code": "DEMO", "varietyCode": "CHEMLALI", "areaHa": 1.0,
               "treeCount": 100, "plantingYear": 2015, "irrigated": False}],
})
ticket = request("/api/events/ticket", 200, token=manager)["ticket"]
with closing(http.client.HTTPSConnection("localhost", context=context, timeout=5)) as stream:
    stream.request("GET", "/api/events?" + urlencode({"ticket": ticket}),
                   headers={"Accept": "text/event-stream"})
    # Spring sends the first response bytes with the first event. Give it time to register.
    time.sleep(1)
    request("/api/alerts", 201, token=farmer, multipart=True, payload={
        "type": "MATURITY", "orchardId": orchard["id"], "location": location,
    })
    with stream.getresponse() as response:
        if response.status != 200 or response.headers.get_content_type() != "text/event-stream":
            raise SystemExit("Nginx did not return a successful SSE response")
        if response.getheader("X-Cache-Status") is not None:
            raise SystemExit("Nginx unexpectedly reported a cache result for SSE")
        event = response.readline().strip()
        if event != b"event:alert" or b"NEW_ALERT" not in response.readline():
            raise SystemExit("The open SSE connection did not deliver the new field alert")
print("Open SSE stream — HTTP 200, event:alert received, no proxy cache result")
