import re, sys
s = open(sys.argv[2] if len(sys.argv) > 2 else "Sources/LutBaker.swift", encoding="utf-8").read()
m = re.search(r"static let shader = \"\"\"\n(.*?)\n  \"\"\"", s, re.S)
open(sys.argv[1], "w").write(m.group(1))
