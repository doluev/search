"""Verify an identity token issued by GitHub Actions for the single trusted test workflow."""
import re
import jwt

ISSUER = "https://token.actions.githubusercontent.com"
AUDIENCE = "https://doruwa-sintel-hls-test.onrender.com/msx/bridge"
REPO = "doluev/doruwa-netdiag"
REF = "refs/heads/experiments/tinybrowser-kz"
WORKFLOW_REF = REPO + "/.github/workflows/sintel-live-bridge.yml@" + REF
EXPECTED = {
    "repository": REPO, "repository_id": "1505443844",
    "repository_owner_id": "140840005", "ref": REF, "workflow_ref": WORKFLOW_REF,
}
REQUIRED = ["iss", "aud", "sub", "exp", "nbf", "iat", "run_id", "run_attempt", "event_name", *EXPECTED]
JWKS = jwt.PyJWKClient(ISSUER + "/.well-known/jwks", cache_jwk_set=True, lifespan=300, timeout=6)

def identity(claims):
    if any(str(claims.get(k)) != v for k,v in EXPECTED.items()):
        raise ValueError("Untrusted workflow")
    if claims.get("event_name") not in ("push", "workflow_dispatch"):
        raise ValueError("Untrusted event")
    run_id, attempt = str(claims.get("run_id")), str(claims.get("run_attempt"))
    if not re.fullmatch(r"[1-9][0-9]{0,20}", run_id) or not re.fullmatch(r"[1-9][0-9]{0,5}", attempt):
        raise ValueError("Invalid run identity")
    return run_id + "." + attempt

def authenticate(header):
    if not isinstance(header, str) or not header.startswith("Bearer ") or len(header) > 16000:
        raise ValueError("Invalid authorization")
    token = header[7:]
    # Preliminary checks avoid external key fetches for unrelated tokens.
    unverified = jwt.decode(token, options={"verify_signature": False})
    identity(unverified)
    if unverified.get("iss") != ISSUER or unverified.get("aud") != AUDIENCE:
        raise ValueError("Invalid token audience")
    h = jwt.get_unverified_header(token)
    if h.get("alg") != "RS256" or not isinstance(h.get("kid"), str):
        raise ValueError("Invalid token signing algorithm")
    key = next((k.key for k in JWKS.get_signing_keys() if k.key_id == h["kid"]),None)
    if key is None:
        raise ValueError("Unknown signing key")
    claims = jwt.decode(token,key,algorithms=["RS256"],audience=AUDIENCE,issuer=ISSUER,
                        options={"require":REQUIRED,"strict_aud":True},leeway=5)
    return identity(claims)
