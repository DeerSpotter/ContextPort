#!/usr/bin/env python3
"""Check that generating a test scheme does not remove the app archive scheme."""
import json
import sys

with open(sys.argv[1], encoding="utf-8") as stream:
    data = json.load(stream)
schemes = set(data["project"]["schemes"])
missing = {"ChatGPTWebView", "ContextPortRegression"} - schemes
if missing:
    print("error: Missing generated Xcode schemes: " + ", ".join(sorted(missing)))
    print("Available schemes: " + ", ".join(sorted(schemes)))
    sys.exit(1)
print("Verified Xcode app archive and regression schemes.")
