import json
import os
import sys

print(
    json.dumps(
        {
            "sys_prefix": sys.prefix,
            "virtual_env": os.environ.get("VIRTUAL_ENV"),
            "executable": sys.executable,
        }
    )
)
