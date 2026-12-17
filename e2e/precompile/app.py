"""Prints how each module of the app was loaded."""

import greet
import legacy
import report

print(greet.shout(greet.MESSAGE))
print(legacy.MESSAGE)
for module in (greet, legacy):
    print(report.describe(module))
