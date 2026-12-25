#!/usr/bin/env python3
"""Prints the reason and crashed thread of each macOS crash report given, so the CI log
says why Stage One stopped without downloading the report."""
import json
import sys

for path in sys.argv[1:]:
    print("== %s" % path)
    try:
        with open(path) as f:
            f.readline()  # one line of metadata comes before the report
            report = json.load(f)
        print("captured %s, %s" % (report.get("captureTime"), json.dumps(report.get("exception", {}))))
        print(json.dumps({k: report[k] for k in ("termination", "asi") if k in report}))
        images = report.get("usedImages", [])
        for thread in report.get("threads", []):
            if not thread.get("triggered"):
                continue
            for i, frame in enumerate(thread.get("frames", [])[:40]):
                index = frame.get("imageIndex", -1)
                image = images[index].get("name", "?") if 0 <= index < len(images) else "?"
                print("%2d %-24s %s +%s %s" % (i, image, frame.get("symbol", hex(frame.get("imageOffset", 0))),
                                               frame.get("symbolLocation", 0), frame.get("sourceFile", "")))
    except (OSError, ValueError, AttributeError) as error:
        print("unreadable: %s" % error)
