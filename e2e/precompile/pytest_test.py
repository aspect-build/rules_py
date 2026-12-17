"""pytest collects this file by name, so it needs the source even when the flag says sourceless."""

import greet


def test_shout() -> None:
    assert greet.shout("hi") == "HI!"
