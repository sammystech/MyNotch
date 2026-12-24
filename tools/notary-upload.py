#!/usr/bin/env python3
"""Upload a file for notarization over a slow or laggy connection.

`notarytool submit` gives up after a fixed time (HTTPClientError.deadlineExceeded).
This does the same two steps through Apple's documented Notary API, but lets the
upload take as long as it needs, with retries. Prints the submission id; follow it
with `notarytool wait` or `info`.

    ASC_KEY_PATH=… ASC_KEY_ID=… ASC_ISSUER_ID=… tools/notary-upload.py app.zip

Standard library, curl and openssl only.
"""
import base64, hashlib, hmac, json, os, subprocess, sys, time, urllib.parse

def b64(b): return base64.urlsafe_b64encode(b).rstrip(b"=")

def token():
    head = b64(json.dumps({"alg": "ES256", "kid": os.environ["ASC_KEY_ID"], "typ": "JWT"}).encode())
    now = int(time.time())
    body = b64(json.dumps({"iss": os.environ["ASC_ISSUER_ID"], "iat": now, "exp": now + 900,
                           "aud": "appstoreconnect-v1", "scope": ["/notary/v2"]}).encode())
    msg = head + b"." + body
    der = subprocess.run(["openssl", "dgst", "-sha256", "-sign", os.environ["ASC_KEY_PATH"]],
                         input=msg, capture_output=True, check=True).stdout
    # DER SEQUENCE{INTEGER r, INTEGER s} -> the raw 64 bytes JWT wants.
    i, out = 2, b""
    for _ in range(2):
        n = der[i + 1]
        out += int.from_bytes(der[i + 2:i + 2 + n], "big").to_bytes(32, "big")
        i += 2 + n
    return (msg + b"." + b64(out)).decode()

def curl(config, *args):
    """Secrets go in through stdin, so they never show up in `ps`."""
    r = subprocess.run(["curl", "-sS", "--fail-with-body", "--retry", "4", "--retry-all-errors",
                        "--connect-timeout", "60", "-K", "-", *args],
                       input=config.encode(), capture_output=True)
    if r.returncode:
        sys.exit(f"curl failed ({r.returncode}): {(r.stdout + r.stderr).decode(errors='replace')[:600]}")
    return r.stdout

def s3_headers(host, a, digest):
    """AWS Signature v4 for one PUT."""
    now = time.gmtime()
    day, stamp = time.strftime("%Y%m%d", now), time.strftime("%Y%m%dT%H%M%SZ", now)
    h = {"host": host, "x-amz-content-sha256": digest, "x-amz-date": stamp,
         "x-amz-security-token": a["awsSessionToken"]}
    names, scope = ";".join(sorted(h)), f"{day}/us-west-2/s3/aws4_request"
    request = "\n".join(["PUT", "/" + urllib.parse.quote(a["object"]), "",
                         *[f"{k}:{h[k]}" for k in sorted(h)], "", names, digest])
    to_sign = "\n".join(["AWS4-HMAC-SHA256", stamp, scope, hashlib.sha256(request.encode()).hexdigest()])
    key = ("AWS4" + a["awsSecretAccessKey"]).encode()
    for part in (day, "us-west-2", "s3", "aws4_request"):
        key = hmac.new(key, part.encode(), hashlib.sha256).digest()
    sig = hmac.new(key, to_sign.encode(), hashlib.sha256).hexdigest()
    h["Authorization"] = f'AWS4-HMAC-SHA256 Credential={a["awsAccessKeyId"]}/{scope}, SignedHeaders={names}, Signature={sig}'
    return h

path = sys.argv[1]
digest = hashlib.sha256(open(path, "rb").read()).hexdigest()
answer = json.loads(curl(f'header = "Authorization: Bearer {token()}"\nheader = "Content-Type: application/json"\n',
                         "-d", json.dumps({"submissionName": os.path.basename(path), "sha256": digest}),
                         "https://appstoreconnect.apple.com/notary/v2/submissions"))["data"]
a = answer["attributes"]
host = f'{a["bucket"]}.s3.us-west-2.amazonaws.com'
curl("".join(f'header = "{k}: {v}"\n' for k, v in s3_headers(host, a, digest).items()),
     "-T", path, f'https://{host}/{urllib.parse.quote(a["object"])}')
print(answer["id"])
