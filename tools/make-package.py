#!/usr/bin/env python3
"""Build, sign, and verify a home-os package using RFC 8032 Ed25519.

Format:
    magic       8 bytes  "HPKG0001"
    file_count  u32      little-endian (1..64)
    payload_len u32      bytes of the entries section
    entries     payload_len bytes
                  per entry: u32 name_len, name, u32 data_len, data
                  each of name and data padded to a 4-byte boundary
    sig_len     u32      64 (Ed25519 signature length)
    signature   64 bytes, RFC 8032 Ed25519 over everything before sig_len

Usage:
  make-package.py --genkey DIR                 write signing.key (0600), signing.pub, default.pub
  make-package.py --key DIR -o PKG NAME=PATH...
  make-package.py --verify DIR PKG
"""
import hashlib
import hmac
import json
import os
import secrets
import struct
import sys

try:
    from cryptography.hazmat.primitives.asymmetric.ed25519 import (
        Ed25519PrivateKey as _CryptoEd25519PrivateKey,
        Ed25519PublicKey as _CryptoEd25519PublicKey,
    )
    from cryptography.hazmat.primitives import serialization as _crypto_ser
    _HAS_CRYPTOGRAPHY = True
except Exception:
    _HAS_CRYPTOGRAPHY = False

MAGIC = b"HPKG0001"
PKG_MAX_FILES = 64
PKG_MAX_BYTES = 65536
PKG_MAX_NAME = 64
ED25519_KEY_BYTES = 32
ED25519_SIG_BYTES = 64

# ---------------------------------------------------------------------------
# Pure-Python RFC 8032 Ed25519 (zero external dependencies)
# ---------------------------------------------------------------------------
_P = 2**255 - 19
_L = 2**252 + 27742317777372353535851937790883648493
_D = (-121665 * pow(121666, _P - 2, _P)) % _P
_I = pow(2, (_P - 1) // 4, _P)


def _xrecover(y):
    xx = (y * y - 1) * pow(_D * y * y + 1, _P - 2, _P) % _P
    x = pow(xx, (_P + 3) // 8, _P)
    if (x * x - xx) % _P != 0:
        x = (x * _I) % _P
    if x % 2 != 0:
        x = _P - x
    return x


_BY = (4 * pow(5, _P - 2, _P)) % _P
_BX = _xrecover(_BY)
_B = (_BX, _BY, 1, (_BX * _BY) % _P)
_ID = (0, 1, 1, 0)


def _point_add(p1, p2):
    x1, y1, z1, t1 = p1
    x2, y2, z2, t2 = p2
    a = ((y1 - x1) * (y2 - x2)) % _P
    b = ((y1 + x1) * (y2 + x2)) % _P
    c = (2 * _D * t1 * t2) % _P
    d = (2 * z1 * z2) % _P
    e = (b - a) % _P
    f = (d - c) % _P
    g = (d + c) % _P
    h = (b + a) % _P
    return ((e * f) % _P, (g * h) % _P, (f * g) % _P, (e * h) % _P)


def _cswap(bit, p1, p2):
    mask = -bit
    return (
        tuple(a ^ ((a ^ b) & mask) for a, b in zip(p1, p2)),
        tuple(b ^ ((a ^ b) & mask) for a, b in zip(p1, p2)),
    )


def _point_mul(s, p):
    """Constant-time 256-bit Montgomery ladder scalar multiplication."""
    s = s % _L
    r0 = _ID
    r1 = p
    for i in range(255, -1, -1):
        bit = (s >> i) & 1
        r0, r1 = _cswap(bit, r0, r1)
        r1 = _point_add(r0, r1)
        r0 = _point_add(r0, r0)
        r0, r1 = _cswap(bit, r0, r1)
    return r0


def _is_small_order(p):
    """Return True if p is in the small-order (torsion) subgroup (8 * p == ID)."""
    p2 = _point_add(p, p)
    p4 = _point_add(p2, p2)
    p8 = _point_add(p4, p4)
    return (p8[0] % _P == 0) and ((p8[1] - p8[2]) % _P == 0)


def _encode_point(p):
    x, y, z, _ = p
    zi = pow(z, _P - 2, _P)
    x = (x * zi) % _P
    y = (y * zi) % _P
    bits = y | ((x & 1) << 255)
    return bits.to_bytes(32, "little")


def _decode_point(b):
    if len(b) != 32:
        return None
    bits = int.from_bytes(b, "little")
    sign = (bits >> 255) & 1
    y = bits & ((1 << 255) - 1)
    if y >= _P:
        return None
    u = (y * y - 1) % _P
    v = (_D * y * y + 1) % _P
    xx = (u * pow(v, _P - 2, _P)) % _P
    x = pow(xx, (_P + 3) // 8, _P)
    if (x * x - xx) % _P != 0:
        x = (x * _I) % _P
    if (x * x - xx) % _P != 0:
        return None
    if x == 0 and sign == 1:
        return None
    if (x & 1) != sign:
        x = _P - x
    return (x, y, 1, (x * y) % _P)


def _clamp_seed(seed):
    h = hashlib.sha512(seed).digest()
    a_bytes = bytearray(h[:32])
    a_bytes[0] &= 248
    a_bytes[31] &= 127
    a_bytes[31] |= 64
    return int.from_bytes(a_bytes, "little"), h[32:]


def ed25519_public_key(seed):
    if _HAS_CRYPTOGRAPHY:
        priv = _CryptoEd25519PrivateKey.from_private_bytes(seed)
        return priv.public_key().public_bytes(
            encoding=_crypto_ser.Encoding.Raw,
            format=_crypto_ser.PublicFormat.Raw,
        )
    a, _ = _clamp_seed(seed)
    return _encode_point(_point_mul(a, _B))


def ed25519_sign(seed, message):
    if _HAS_CRYPTOGRAPHY:
        priv = _CryptoEd25519PrivateKey.from_private_bytes(seed)
        return priv.sign(message)
    a, prefix = _clamp_seed(seed)
    pub = _encode_point(_point_mul(a, _B))
    r = int.from_bytes(hashlib.sha512(prefix + message).digest(), "little") % _L
    r_enc = _encode_point(_point_mul(r, _B))
    k = int.from_bytes(hashlib.sha512(r_enc + pub + message).digest(), "little") % _L
    s = (r + k * a) % _L
    return r_enc + s.to_bytes(32, "little")


def ed25519_verify(pub, message, sig):
    if len(pub) != 32 or len(sig) != 64:
        return False
    a_pt = _decode_point(pub)
    r_pt = _decode_point(sig[:32])
    if a_pt is None or r_pt is None:
        return False
    # Reject small-order (torsion) public keys to prevent signature malleability/forgery.
    if _is_small_order(a_pt):
        return False
    s = int.from_bytes(sig[32:], "little")
    if s >= _L:
        return False
    if _HAS_CRYPTOGRAPHY:
        try:
            _CryptoEd25519PublicKey.from_public_bytes(pub).verify(sig, message)
            return True
        except Exception:
            return False
    k = int.from_bytes(hashlib.sha512(sig[:32] + pub + message).digest(), "little") % _L
    lhs = _point_mul(s, _B)
    rhs = _point_add(r_pt, _point_mul(k, a_pt))
    # Cofactored comparison (8*lhs == 8*rhs) per RFC 8032 §5.1.7.
    diff_lhs = _point_add(_point_add(_point_add(lhs, lhs), _point_add(lhs, lhs)),
                          _point_add(_point_add(lhs, lhs), _point_add(lhs, lhs)))
    diff_rhs = _point_add(_point_add(_point_add(rhs, rhs), _point_add(rhs, rhs)),
                          _point_add(_point_add(rhs, rhs), _point_add(rhs, rhs)))
    return hmac.compare_digest(_encode_point(diff_lhs), _encode_point(diff_rhs))


# ---------------------------------------------------------------------------
# Package Keygen, Build, and Verification
# ---------------------------------------------------------------------------

def _atomic_write(path, data, mode, binary=False):
    dirpath = os.path.dirname(path) or "."
    tmp_path = os.path.join(dirpath, f".{os.path.basename(path)}.{secrets.token_hex(8)}.tmp")
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0)
    fd = os.open(tmp_path, flags, mode)
    try:
        os.fchmod(fd, mode)
        with os.fdopen(fd, "wb" if binary else "w") as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp_path, path)
    except Exception:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise


def genkey(dirpath):
    seed = secrets.token_bytes(ED25519_KEY_BYTES)
    pub = ed25519_public_key(seed)
    os.makedirs(dirpath, exist_ok=True)
    key_path = os.path.join(dirpath, "signing.key")
    _atomic_write(
        key_path,
        json.dumps({"alg": "ed25519", "seed": seed.hex(), "pub": pub.hex()}),
        0o600,
    )
    _atomic_write(
        os.path.join(dirpath, "signing.pub"),
        json.dumps({"alg": "ed25519", "pub": pub.hex()}),
        0o644,
    )
    _atomic_write(os.path.join(dirpath, "default.pub"), pub, 0o644, binary=True)
    print(f"wrote {dirpath}/signing.key (0600), signing.pub, and default.pub (Ed25519)")


def pad4(b):
    return b + b"\0" * (-len(b) % 4)


def validate_member_name(name):
    # Restrict member names to safe printable ASCII without path separators or traversal.
    if len(name) == 0 or len(name) > PKG_MAX_NAME:
        raise SystemExit(f"member name length out of range 1..{PKG_MAX_NAME}: {name!r}")
    if name in (".", "..") or "/" in name or "\\" in name or "\x00" in name:
        raise SystemExit(f"unsafe member name: {name!r}")
    for ch in name:
        code = ord(ch)
        if code < 0x21 or code > 0x7E:
            raise SystemExit(f"non-ASCII or control character in member name: {name!r}")
    return name.encode("ascii")


def build(keydir, out, members):
    if len(members) == 0 or len(members) > PKG_MAX_FILES:
        raise SystemExit(f"member count out of range 1..{PKG_MAX_FILES}: {len(members)}")
    with open(os.path.join(keydir, "signing.key")) as f:
        key = json.load(f)
    if key.get("alg") != "ed25519":
        raise SystemExit("signing.key must be an Ed25519 key (regenerate with --genkey)")
    seed = bytes.fromhex(key["seed"])
    if len(seed) != ED25519_KEY_BYTES:
        raise SystemExit(f"invalid Ed25519 signing key seed length: {len(seed)}")
    entries = b""
    seen_names = set()
    for spec in members:
        name, _, path = spec.partition("=")
        if not path:
            raise SystemExit(f"expected NAME=PATH, got {spec!r}")
        nb = validate_member_name(name)
        if name in seen_names:
            raise SystemExit(f"duplicate member name: {name!r}")
        seen_names.add(name)
        with open(path, "rb") as f:
            data = f.read(PKG_MAX_BYTES + 1)
        if len(data) > PKG_MAX_BYTES:
            raise SystemExit(f"member {name!r} ({path}) exceeds {PKG_MAX_BYTES} bytes")
        entries += struct.pack("<I", len(nb)) + pad4(nb)
        entries += struct.pack("<I", len(data)) + pad4(data)
        if 16 + len(entries) + 4 + ED25519_SIG_BYTES > PKG_MAX_BYTES:
            raise SystemExit(f"package exceeds {PKG_MAX_BYTES} bytes while adding {name!r}")

    body = MAGIC + struct.pack("<II", len(members), len(entries)) + entries
    sig = ed25519_sign(seed, body)
    blob = body + struct.pack("<I", len(sig)) + sig
    if len(blob) > PKG_MAX_BYTES:
        raise SystemExit(f"package exceeds {PKG_MAX_BYTES} bytes ({len(blob)})")
    with open(out, "wb") as f:
        f.write(blob)
    print(f"wrote {out}: {len(members)} file(s), {len(body)} bytes signed, "
          f"{len(sig)}-byte Ed25519 signature")


def load_pubkey(keydir):
    raw_path = os.path.join(keydir, "default.pub")
    if os.path.isfile(raw_path):
        with open(raw_path, "rb") as f:
            pub = f.read(ED25519_KEY_BYTES + 1)
        if len(pub) == ED25519_KEY_BYTES:
            return pub
    with open(os.path.join(keydir, "signing.pub")) as f:
        key = json.load(f)
    if key.get("alg") != "ed25519":
        raise SystemExit("signing.pub must be an Ed25519 key")
    pub = bytes.fromhex(key["pub"])
    if len(pub) != ED25519_KEY_BYTES:
        raise SystemExit("invalid Ed25519 public key length")
    return pub


def verify(keydir, pkg_path):
    pub = load_pubkey(keydir)
    with open(pkg_path, "rb") as f:
        blob = f.read(PKG_MAX_BYTES + 1)
    if len(blob) < 16 or len(blob) > PKG_MAX_BYTES:
        raise SystemExit(f"FAIL: invalid package size {len(blob)}")
    if blob[:8] != MAGIC:
        raise SystemExit("FAIL: bad HPKG0001 magic")
    count, payload_len = struct.unpack_from("<II", blob, 8)
    if count == 0 or count > PKG_MAX_FILES:
        raise SystemExit(f"FAIL: member count {count} out of range 1..{PKG_MAX_FILES}")
    body_len = 16 + payload_len
    if body_len + 4 > len(blob):
        raise SystemExit("FAIL: truncated before signature length")
    sig_len = struct.unpack_from("<I", blob, body_len)[0]
    if sig_len != ED25519_SIG_BYTES:
        raise SystemExit(f"FAIL: expected {ED25519_SIG_BYTES}-byte Ed25519 signature, got {sig_len}")
    if body_len + 4 + sig_len != len(blob):
        raise SystemExit("FAIL: truncated signature or trailing unauthenticated bytes")

    # Verify cryptographic signature over raw bytes BEFORE parsing untrusted entries
    body = blob[:body_len]
    sig = blob[body_len + 4:body_len + 4 + sig_len]
    if not ed25519_verify(pub, body, sig):
        raise SystemExit("FAIL: Ed25519 signature verification failed")

    # Validate every member entry after authenticating the payload
    at = 16
    seen_names = set()
    for _ in range(count):
        if body_len - at < 4:
            raise SystemExit("FAIL: truncated member name length")
        nlen = struct.unpack_from("<I", blob, at)[0]
        at += 4
        npad = (nlen + 3) & ~3
        if nlen == 0 or npad > body_len - at:
            raise SystemExit("FAIL: invalid member name length")
        try:
            name = blob[at:at + nlen].decode("ascii", errors="strict")
        except UnicodeDecodeError:
            raise SystemExit("FAIL: non-ASCII bytes in member name")
        if blob[at + nlen:at + npad] != b"\x00" * (npad - nlen):
            raise SystemExit("FAIL: non-zero padding bytes after member name")
        validate_member_name(name)
        if name in seen_names:
            raise SystemExit(f"FAIL: duplicate member name: {name!r}")
        seen_names.add(name)
        at += npad
        if body_len - at < 4:
            raise SystemExit("FAIL: truncated member data length")
        dlen = struct.unpack_from("<I", blob, at)[0]
        at += 4
        dpad = (dlen + 3) & ~3
        if dlen > body_len - at or dpad > body_len - at:
            raise SystemExit("FAIL: invalid member data length")
        if blob[at + dlen:at + dpad] != b"\x00" * (dpad - dlen):
            raise SystemExit("FAIL: non-zero padding bytes after member data")
        at += dpad

    if at != body_len:
        raise SystemExit(f"FAIL: trailing bytes inside payload ({body_len - at} unused bytes)")

    print(f"OK: {pkg_path} ({count} member(s), {body_len} bytes verified with Ed25519)")


def emit_pubkey_home(keydir):
    pub = load_pubkey(keydir)
    print(f"const PANTRY_KEY_BYTES: u32 = {len(pub)}")
    print(f"var pantry_pubkey: [{len(pub)}]u8 = undefined")
    print("fn pantry_key_init() {")
    for i, b in enumerate(pub):
        print(f"  pantry_pubkey[{i}] = {b}")
    print("}")


if __name__ == "__main__":
    a = sys.argv[1:]
    if not a:
        raise SystemExit(__doc__)
    if a[0] == "--genkey" and len(a) >= 2:
        genkey(a[1])
    elif a[0] == "--emit-pubkey" and len(a) >= 2:
        emit_pubkey_home(a[1])
    elif a[0] == "--verify" and len(a) >= 3:
        verify(a[1], a[2])
    elif a[0] == "--key" and len(a) >= 5 and a[2] == "-o":
        build(a[1], a[3], a[4:])
    else:
        raise SystemExit(__doc__)
