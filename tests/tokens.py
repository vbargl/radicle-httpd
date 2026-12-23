"""Generate disposable RS256 access tokens and the matching public JWKS."""
import base64
import json
import sys
import time
from pathlib import Path

from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import padding, rsa


def encode(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def number(value):
    return encode(value.to_bytes((value.bit_length() + 7) // 8, "big"))


def key():
    return rsa.generate_private_key(public_exponent=65537, key_size=2048)


signer = key()
public = signer.public_key().public_numbers()
jwk = dict(kty="RSA", kid="test", alg="RS256", use="sig",
           n=number(public.n), e=number(public.e))
Path("jwks").write_text(json.dumps({"keys": [jwk]}))
delegate, allowed, other = sys.argv[1:]
now = int(time.time())


def issue(name, signing_key=signer, typ="at+jwt", **overrides):
    header = dict(alg="RS256", kid="test", typ=typ)
    claims = dict(iss="https://issuer.invalid", aud="radicle", sub="fixture",
                  exp=now + 600, iat=now, radicle_did=allowed)
    claims.update(overrides)
    body = ".".join(encode(json.dumps(x).encode()) for x in (header, claims))
    signature = signing_key.sign(body.encode(), padding.PKCS1v15(), hashes.SHA256())
    Path(name + ".jwt").write_text(body + "." + encode(signature))


issue("delegate", radicle_did=delegate)
issue("allowed")
issue("other", radicle_did=other)
issue("expired", exp=now - 120)
issue("later", nbf=now + 120)
issue("issuer", iss="https://untrusted.invalid")
issue("audience", aud="elsewhere")
issue("signature", signing_key=key())
issue("invalid", radicle_did="invalid")
issue("missing", radicle_did=None)
issue("id", typ="JWT")
