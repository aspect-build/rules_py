"""Unit tests for hashes.bzl."""

load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load(":hashes.bzl", "hex_to_base64", "lock_hash_to_checksum", "parse_lock_hash")

# Digests of b"abc" (FIPS 180-2 test vectors).
_ABC_SHA256 = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
_ABC_SHA384 = "cb00753f45a35e8bb5a03d699ac65007272c32ab0eded1631a8b605a43ff5bed8086072ba1e7cc2358baeca134c825a7"
_ABC_SHA512 = "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f"

def _hex_to_base64_test_impl(ctx):
    env = unittest.begin(ctx)

    asserts.equals(env, "", hex_to_base64(""))

    # One, two and three trailing bytes exercise each padding case.
    asserts.equals(env, "/w==", hex_to_base64("ff"))
    asserts.equals(env, "/+4=", hex_to_base64("ffee"))
    asserts.equals(env, "/+7d", hex_to_base64("ffeedd"))
    asserts.equals(env, "/+7d", hex_to_base64("FFEEDD"))

    asserts.equals(
        env,
        "3a81oZNherrMQXNJriBBMRLm+k6JqX6iCp7u5ktV05ohkpkqJ0/BqDa6PCOj/uu9RU1EI2Q86A4qmslPpUyknw==",
        hex_to_base64(_ABC_SHA512),
    )

    return unittest.end(env)

hex_to_base64_test = unittest.make(_hex_to_base64_test_impl)

def _lock_hash_to_checksum_test_impl(ctx):
    env = unittest.begin(ctx)

    asserts.equals(
        env,
        {"sha256": _ABC_SHA256},
        lock_hash_to_checksum("sha256:" + _ABC_SHA256),
    )
    asserts.equals(
        env,
        {"integrity": "sha384-ywB1P0WjXou1oD1pmsZQBycsMqsO3tFjGotgWkP/W+2AhgcroefMI1i67KE0yCWn"},
        lock_hash_to_checksum("sha384:" + _ABC_SHA384),
    )
    asserts.equals(
        env,
        {"integrity": "sha512-3a81oZNherrMQXNJriBBMRLm+k6JqX6iCp7u5ktV05ohkpkqJ0/BqDa6PCOj/uu9RU1EI2Q86A4qmslPpUyknw=="},
        lock_hash_to_checksum("sha512:" + _ABC_SHA512),
    )

    # No hash: fetch unverified.
    asserts.equals(env, {}, lock_hash_to_checksum(None))
    asserts.equals(env, {}, lock_hash_to_checksum(""))

    return unittest.end(env)

lock_hash_to_checksum_test = unittest.make(_lock_hash_to_checksum_test_impl)

def _parse_lock_hash_errors_test_impl(ctx):
    env = unittest.begin(ctx)

    # An algorithm http_file can't check is an error unless the caller opts out.
    for lock_hash in ["md5:900150983cd24fb0d6963f7d28e17f72", "blake2b:00"]:
        checksum, error = parse_lock_hash(lock_hash)
        asserts.equals(env, {}, checksum)
        asserts.true(env, error and error.startswith("Unsupported hash algorithm"), error)
        asserts.equals(env, ({}, None), parse_lock_hash(lock_hash, allow_unsupported = True))

    # Malformed hashes are always an error.
    for allow_unsupported in [False, True]:
        _, error = parse_lock_hash(_ABC_SHA256, allow_unsupported)
        asserts.true(env, error and error.startswith("Malformed hash"), error)
        _, error = parse_lock_hash("sha512:" + _ABC_SHA256, allow_unsupported)
        asserts.true(env, error and error.startswith("Invalid sha512 digest"), error)

    return unittest.end(env)

parse_lock_hash_errors_test = unittest.make(_parse_lock_hash_errors_test_impl)

def hashes_test_suite():
    unittest.suite(
        "hashes_tests",
        hex_to_base64_test,
        lock_hash_to_checksum_test,
        parse_lock_hash_errors_test,
    )
