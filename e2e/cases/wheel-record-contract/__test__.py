import os
import sys

import alpha
import beta
import gamma
import nspkg.part.alpha_mod
import nspkg.part.beta_mod

assert alpha.NAME == "alpha", alpha.NAME
assert beta.NAME == "beta", beta.NAME
assert gamma.NAME == "gamma", gamma.NAME
assert nspkg.part.alpha_mod.SIDE == "alpha", nspkg.part.alpha_mod.SIDE
assert nspkg.part.beta_mod.SIDE == "beta", nspkg.part.beta_mod.SIDE
assert nspkg.part.__path__[0].startswith(sys.prefix), list(nspkg.part.__path__)

with open(os.path.join(sys.prefix, "share", "alpha", "greeting.txt")) as greeting:
    assert greeting.read() == "hello from alpha\n", greeting.read()
with open(os.path.join(sys.prefix, "share", "gamma", "note.txt")) as note:
    assert note.read() == "from gamma\n", note.read()
assert os.path.exists(os.path.join(sys.prefix, "bin", "alpha-tool"))

print("wheel-record-contract: ok")
