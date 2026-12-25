"""One-time codes in messages ("Your verification code is 482913"). A port of Codes.swift."""
import re

KEYWORDS = re.compile(r"\b(code|codes|verification|verify|otp|passcode|pass code|pin|one[- ]time|2fa|two[- ]factor|security|login|"
                      r"log in|sign[- ]in|authenticat\w*|confirm\w*|token)\b", re.I)
# 4–8 digits (maybe split like 123-456) or G-123456; not part of a longer number, a price, a time or a percentage.
CANDIDATE = re.compile(r"(?<![\d$€£.,:/#-])(?:[A-Z]{1,3}-)?(\d{3,4}[ -]\d{3,4}|\d{4,8})(?![\d%,:/]|\.\d|\s?(?:am|pm|AM|PM)\b)")


def find(text):
    if not KEYWORDS.search(text):
        return None
    for m in CANDIDATE.finditer(text):
        digits = re.sub(r"\D", "", m[1])
        if not 4 <= len(digits) <= 8:
            continue
        if len(digits) == 4 and 1900 <= int(digits) < 2100:   # a year, unless it's called a code
            before = text[max(0, m.start(1) - 12):m.start(1)].lower()
            if not any(k in before for k in ("code", "pin", "otp", " is ", ":")):
                continue
        return digits
    return None
