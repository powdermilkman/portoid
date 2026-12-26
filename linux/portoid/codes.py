"""One-time codes in messages ("Your verification code is 482913"). From Codes.swift, but it takes the likeliest
number in the message instead of the first, and never the sender's."""
import re

KEYWORDS = re.compile(r"\b(code|codes|verification|verify|otp|passcode|pass code|pin|one[- ]time|2fa|two[- ]factor|security|login|"
                      r"log in|sign[- ]in|authenticat\w*|confirm\w*|token)\b", re.I)
# 4–8 digits (maybe split like 123-456) or G-123456; not part of a longer number, a price, a time or a percentage.
CANDIDATE = re.compile(r"(?<![\d$€£.,/#-])(?:[A-Z]{1,3}-)?(\d{3,4}[ -]\d{3,4}|\d{4,8})(?![\d%,/]|:\d|\.\d|\s?(?:am|pm|AM|PM)\b)")
PHONE = re.compile(r"(?<!\d)(?:\+?\d{1,3}[ .-]?)?(?:\(\d{3}\) ?|\d{3}[ .-])\d{3}[ .-]\d{4}(?!\d)|\+\d[\d ().-]{7,}\d")
NAMED = re.compile(r"\b(?:codes?|otp|passcode|pass code|pin|token|password)\b", re.I)
# What a number right after these words is instead.
OTHER = re.compile(r"\b(?:ending|ends|account|acct|card|order|ref|reference|case|ticket|invoice|call|text|to|from|x+|\*+)"
                   r"(?:\s+(?:in|with|no|number|id|at|us))*\s*[.:#*]*\s*$", re.I)


def find(body, title=""):
    """The code in a notification. The title is only read for what it's about: it's often the sender's number."""
    if not KEYWORDS.search(f"{title}\n{body}"):
        return None
    text = PHONE.sub(lambda m: "x" * len(m[0]), body)
    named, best = [m.span() for m in NAMED.finditer(text)], None
    for m in CANDIDATE.finditer(text):
        digits = re.sub(r"\D", "", m[1])
        if not 4 <= len(digits) <= 8:
            continue
        if len(digits) == 4 and 1900 <= int(digits) < 2100:   # a year, unless it's called a code
            before = text[max(0, m.start(1) - 12):m.start(1)].lower()
            if not any(k in before for k in ("code", "pin", "otp", " is ", ":")):
                continue
        away = min((max(a - m.end(), m.start() - b) for a, b in named), default=0)
        rank = (bool(OTHER.search(text[max(0, m.start() - 30):m.start()])), away)
        if best is None or rank < best[0]:
            best = rank, digits
    return best[1] if best else None
