#!/usr/bin/python3 -I
"""A small parser for the Prometheus text exposition format (version 0.0.4),
strict enough that a node_exporter textfile collector would accept the file.

    prom_parse.py FILE

Prints one line per sample as `name{label=value,...} value` with the labels
sorted, so a test can grep it. Exits 1 and says why on the first violation:
a sample before its TYPE line, a repeated series, a repeated HELP or TYPE, a
bad name, bad label syntax or escape, a value that isn't a float, a missing
final newline, or a metric's samples that aren't together.
"""
import re
import sys

NAME = re.compile(r"[a-zA-Z_:][a-zA-Z0-9_:]*\Z")
LABEL_NAME = re.compile(r"[a-zA-Z_][a-zA-Z0-9_]*\Z")
TYPES = {"counter", "gauge", "histogram", "summary", "untyped"}


def fail(number, message):
    print(f"line {number}: {message}", file=sys.stderr)
    sys.exit(1)


def parse_labels(text, number):
    labels = {}
    i = 0
    while i < len(text):
        eq = text.find("=", i)
        if eq < 0:
            fail(number, "label without =")
        name = text[i:eq]
        if not LABEL_NAME.match(name):
            fail(number, f"bad label name {name!r}")
        if text[eq + 1 : eq + 2] != '"':
            fail(number, "label value isn't quoted")
        j = eq + 2
        value = []
        while True:
            if j >= len(text):
                fail(number, "unterminated label value")
            c = text[j]
            if c == "\\":
                nxt = text[j + 1 : j + 2]
                if nxt not in ("\\", '"', "n"):
                    fail(number, f"bad escape \\{nxt}")
                value.append({"\\": "\\", '"': '"', "n": "\n"}[nxt])
                j += 2
            elif c == '"':
                j += 1
                break
            else:
                value.append(c)
                j += 1
        if name in labels:
            fail(number, f"label {name} repeated")
        labels[name] = "".join(value)
        if j < len(text):
            if text[j] != ",":
                fail(number, "expected , between labels")
            j += 1
        i = j
    return labels


def main():
    data = open(sys.argv[1], "rb").read()
    if not data.endswith(b"\n"):
        fail(0, "the last line has no newline")
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError:
        fail(0, "not UTF-8")
    types, helps, series, finished = {}, set(), set(), set()
    current = None
    for number, line in enumerate(text.split("\n")[:-1], 1):
        if not line:
            continue
        if line.startswith("#"):
            parts = line.split(" ", 3)
            if len(parts) >= 3 and parts[1] in ("HELP", "TYPE"):
                name = parts[2]
                if not NAME.match(name):
                    fail(number, f"bad metric name {name!r}")
                if parts[1] == "TYPE":
                    if name in types:
                        fail(number, f"TYPE for {name} repeated")
                    if len(parts) < 4 or parts[3] not in TYPES:
                        fail(number, "unknown metric type")
                    types[name] = parts[3]
                else:
                    if name in helps:
                        fail(number, f"HELP for {name} repeated")
                    helps.add(name)
                if current not in (None, name):
                    finished.add(current)
                current = name
            continue
        match = re.match(r"([a-zA-Z_:][a-zA-Z0-9_:]*)(\{(.*)\})?[ ]+(\S+)([ ]+-?\d+)?\Z", line)
        if not match:
            fail(number, f"not a sample line: {line!r}")
        name, _, label_text, value = match.group(1), match.group(2), match.group(3), match.group(4)
        if name not in types:
            fail(number, f"{name} has no TYPE line before its first sample")
        if name in finished:
            fail(number, f"samples of {name} aren't together")
        if current != name:
            if current is not None:
                finished.add(current)
            current = name
        labels = parse_labels(label_text, number) if label_text else {}
        try:
            float(value)
        except ValueError:
            fail(number, f"value {value!r} isn't a number")
        key = (name, tuple(sorted(labels.items())))
        if key in series:
            fail(number, f"series {name}{labels} repeated")
        series.add(key)
        inner = ",".join(f"{k}={v}" for k, v in sorted(labels.items()))
        print(f"{name}{{{inner}}} {value}")


main()
