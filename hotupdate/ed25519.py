"""Ed25519 sign/verify, pure Python (RFC 8032), no dependencies.

Only for offline manifest signing (a few signatures per release);
speed is irrelevant, correctness is pinned by RFC 8032 test vectors
in test_hotupdate.py. Do not use for high-volume or online signing.
"""
import hashlib

_Q = 2 ** 255 - 19
_L = 2 ** 252 + 27742317777372353535851937790883648493
_D = (-121665 * pow(121666, _Q - 2, _Q)) % _Q
_I = pow(2, (_Q - 1) // 4, _Q)


def _xrecover(y):
    xx = (y * y - 1) * pow(_D * y * y + 1, _Q - 2, _Q)
    x = pow(xx, (_Q + 3) // 8, _Q)
    if (x * x - xx) % _Q != 0:
        x = (x * _I) % _Q
    if x % 2 != 0:
        x = _Q - x
    return x


_BY = (4 * pow(5, _Q - 2, _Q)) % _Q
_B = (_xrecover(_BY), _BY)


def _edwards(P, Q):
    x1, y1 = P
    x2, y2 = Q
    denom = pow(1 + _D * x1 * x2 * y1 * y2, _Q - 2, _Q)
    x3 = (x1 * y2 + x2 * y1) * denom % _Q
    denom = pow(1 - _D * x1 * x2 * y1 * y2, _Q - 2, _Q)
    y3 = (y1 * y2 + x1 * x2) * denom % _Q
    return x3, y3


def _scalarmult(P, e):
    if e == 0:
        return 0, 1
    Q = _scalarmult(P, e // 2)
    Q = _edwards(Q, Q)
    if e & 1:
        Q = _edwards(Q, P)
    return Q


def _encode_int(y):
    return y.to_bytes(32, "little")


def _encode_point(P):
    x, y = P
    bits = y | ((x & 1) << 255)
    return bits.to_bytes(32, "little")


def _decode_point(s):
    if len(s) != 32:
        raise ValueError("bad point length")
    bits = int.from_bytes(s, "little")
    y = bits & ((1 << 255) - 1)
    sign = bits >> 255
    if y >= _Q:
        raise ValueError("bad point y")
    x = _xrecover(y)
    if (x & 1) != sign:
        x = _Q - x
    # _xrecover returns *some* x even when none exists on the curve;
    # reject points not satisfying -x^2 + y^2 = 1 + d x^2 y^2, and
    # the x=0/sign=1 encoding (invalid per RFC 8032).
    if x == 0 and sign:
        raise ValueError("bad point sign")
    if (-x * x + y * y - 1 - _D * x * x * y * y) % _Q != 0:
        raise ValueError("point not on curve")
    return x, y


def _clamp(h):
    a = int.from_bytes(h[:32], "little")
    a &= (1 << 254) - 8
    a |= 1 << 254
    return a


def public_key(seed: bytes) -> bytes:
    """32-byte seed -> 32-byte raw public key (CryptoKit rawRepresentation)."""
    if len(seed) != 32:
        raise ValueError("seed must be 32 bytes")
    a = _clamp(hashlib.sha512(seed).digest())
    return _encode_point(_scalarmult(_B, a))


def sign(seed: bytes, message: bytes) -> bytes:
    """32-byte seed -> 64-byte Ed25519 signature."""
    if len(seed) != 32:
        raise ValueError("seed must be 32 bytes")
    h = hashlib.sha512(seed).digest()
    a = _clamp(h)
    pub = _encode_point(_scalarmult(_B, a))
    r = int.from_bytes(hashlib.sha512(h[32:] + message).digest(), "little") % _L
    R = _encode_point(_scalarmult(_B, r))
    k = int.from_bytes(hashlib.sha512(R + pub + message).digest(), "little") % _L
    S = (r + k * a) % _L
    return R + _encode_int(S)


def verify(pub: bytes, message: bytes, signature: bytes) -> bool:
    if len(pub) != 32 or len(signature) != 64:
        return False
    try:
        A = _decode_point(pub)
        R = _decode_point(signature[:32])
    except ValueError:
        return False
    S = int.from_bytes(signature[32:], "little")
    if S >= _L:
        return False
    # Reject small-order A/R (identity and friends): they make the
    # verification equation forgeable for crafted signatures.
    for P in (A, R):
        if P == (0, 1) or _scalarmult(P, _L) != (0, 1):
            return False
    k = int.from_bytes(
        hashlib.sha512(signature[:32] + pub + message).digest(), "little") % _L
    # [S]B == R + [k]A
    return _scalarmult(_B, S) == _edwards(R, _scalarmult(A, k))
