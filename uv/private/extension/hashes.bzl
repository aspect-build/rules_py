"""
Utilities for turning uv.lock `hash` fields into http_file checksum attributes.
"""

_BASE64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

# Algorithms Bazel accepts in Subresource Integrity strings, mapped to the
# expected length of their hex digest.
_SRI_HEX_LENGTHS = {
    "sha384": 96,
    "sha512": 128,
}

def hex_to_base64(hex_digest):
    """Encodes a hex string as standard (padded) base64.

    Args:
        hex_digest: An even-length string of hex digits.

    Returns:
        The base64 encoding of the bytes the hex string represents.
    """
    data = [int(hex_digest[i:i + 2], 16) for i in range(0, len(hex_digest), 2)]
    out = []
    for i in range(0, len(data), 3):
        chunk = data[i:i + 3]
        n = len(chunk)
        chunk = chunk + [0] * (3 - n)
        v = (chunk[0] << 16) | (chunk[1] << 8) | chunk[2]
        out.append(_BASE64[(v >> 18) & 63])
        out.append(_BASE64[(v >> 12) & 63])
        out.append(_BASE64[(v >> 6) & 63] if n > 1 else "=")
        out.append(_BASE64[v & 63] if n > 2 else "=")
    return "".join(out)

def lock_hash_to_checksum(lock_hash):
    """Converts a uv.lock `hash` value to http_file checksum attributes.

    sha256 digests are passed as `sha256`; sha384 and sha512 digests are
    converted to an SRI `integrity` string. Other algorithms (or no hash)
    yield no checksum, so the file is fetched unverified.

    Args:
        lock_hash: The `hash` field of a uv.lock sdist or wheel entry,
            e.g. "sha256:<hex>", or None.

    Returns:
        A dict with either a `sha256` or an `integrity` key, or an empty dict.
    """
    if not lock_hash or ":" not in lock_hash:
        return {}
    algo, digest = lock_hash.split(":", 1)
    algo = algo.lower()
    digest = digest.lower()
    if algo == "sha256":
        return {"sha256": digest}
    if algo in _SRI_HEX_LENGTHS:
        if len(digest) != _SRI_HEX_LENGTHS[algo]:
            fail("Invalid {} digest in uv.lock: {}".format(algo, lock_hash))
        return {"integrity": "{}-{}".format(algo, hex_to_base64(digest))}
    return {}
