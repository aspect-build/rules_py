"""Without --experimental_dormant_deps, lazy_deps run as deps."""

import a

assert a.ping() == "pong"
print("ok")
