"""A small QR code encoder: byte mode, error correction L, versions 1-5 (up to 106 bytes).
Enough for Wireless debugging's pairing code, without a dependency."""

_SPEC = {1: (19, 7), 2: (34, 10), 3: (55, 15), 4: (80, 20), 5: (108, 26)}  # data, ecc codewords

_EXP, _LOG = [0] * 512, [0] * 256
_x = 1
for _i in range(255):
    _EXP[_i] = _x
    _LOG[_x] = _i
    _x = (_x << 1) ^ (0x11D if _x & 0x80 else 0)
for _i in range(255, 512):
    _EXP[_i] = _EXP[_i - 255]


def _mul(a, b):
    return _EXP[_LOG[a] + _LOG[b]] if a and b else 0


def _ecc(data, n):
    gen = [1]
    for i in range(n):
        nxt = gen + [0]
        for j, g in enumerate(gen):
            nxt[j + 1] ^= _mul(g, _EXP[i])
        gen = nxt
    rem = list(data) + [0] * n
    for i in range(len(data)):
        f = rem[i]
        if f:
            for j, g in enumerate(gen):
                rem[i + j] ^= _mul(g, f)
    return rem[-n:]


def _codewords(raw, version):
    cap, n = _SPEC[version]
    bits = "0100" + format(len(raw), "08b") + "".join(format(b, "08b") for b in raw)
    bits += "0" * min(4, cap * 8 - len(bits))
    bits += "0" * (-len(bits) % 8)
    data = [int(bits[i:i + 8], 2) for i in range(0, len(bits), 8)]
    pads = (0xEC, 0x11)
    k = 0
    while len(data) < cap:
        data.append(pads[k % 2])
        k += 1
    return data + _ecc(data, n)


_MASKS = [
    lambda r, c: (r + c) % 2 == 0,
    lambda r, c: r % 2 == 0,
    lambda r, c: c % 3 == 0,
    lambda r, c: (r + c) % 3 == 0,
    lambda r, c: (r // 2 + c // 3) % 2 == 0,
    lambda r, c: (r * c) % 2 + (r * c) % 3 == 0,
    lambda r, c: ((r * c) % 2 + (r * c) % 3) % 2 == 0,
    lambda r, c: ((r + c) % 2 + (r * c) % 3) % 2 == 0,
]


def _format_bits(mask):
    v = (0b01 << 3) | mask  # level L
    d = v << 10
    for i in range(14, 9, -1):
        if d >> i & 1:
            d ^= 0x537 << (i - 10)
    return ((v << 10) | d) ^ 0x5412


def _penalty(m):
    n, score = len(m), 0
    for grid in (m, [list(c) for c in zip(*m)]):
        for row in grid:
            run = 1
            for i in range(1, n + 1):
                if i < n and row[i] == row[i - 1]:
                    run += 1
                else:
                    if run >= 5:
                        score += run - 2
                    run = 1
            s = "".join("1" if v else "0" for v in row)
            score += 40 * (s.count("10111010000") + s.count("00001011101"))
    for r in range(n - 1):
        for c in range(n - 1):
            if m[r][c] == m[r][c + 1] == m[r + 1][c] == m[r + 1][c + 1]:
                score += 3
    dark = sum(map(sum, m)) * 100 / (n * n)
    return score + 10 * int(abs(dark - 50) / 5)


def encode(text):
    """The code's modules as rows of booleans (True is dark), without a quiet zone."""
    raw = text.encode()
    version = next((v for v, (cap, _) in _SPEC.items() if len(raw) + 2 <= cap), None)
    if version is None:
        raise ValueError("too long for this encoder")
    n = 17 + 4 * version
    m = [[False] * n for _ in range(n)]
    fixed = [[False] * n for _ in range(n)]

    def put(r, c, v):
        if 0 <= r < n and 0 <= c < n:
            m[r][c] = bool(v)
            fixed[r][c] = True

    for fr, fc in ((0, 0), (0, n - 7), (n - 7, 0)):
        for r in range(-1, 8):
            for c in range(-1, 8):
                inside = 0 <= r <= 6 and 0 <= c <= 6
                put(fr + r, fc + c, inside and (r in (0, 6) or c in (0, 6) or (2 <= r <= 4 and 2 <= c <= 4)))
    if version > 1:
        p = n - 7
        for r in range(-2, 3):
            for c in range(-2, 3):
                put(p + r, p + c, max(abs(r), abs(c)) != 1)
    for i in range(8, n - 8):
        put(6, i, i % 2 == 0)
        put(i, 6, i % 2 == 0)
    for i in range(9):   # format areas, filled in below
        if not fixed[8][i]:
            put(8, i, False)
        if not fixed[i][8]:
            put(i, 8, False)
    for i in range(8):
        put(8, n - 1 - i, False)
        put(n - 1 - i, 8, False)
    put(n - 8, 8, True)

    bits = "".join(format(b, "08b") for b in _codewords(raw, version))
    k, up, col = 0, True, n - 1
    while col > 0:
        if col == 6:
            col -= 1
        for r in (range(n - 1, -1, -1) if up else range(n)):
            for c in (col, col - 1):
                if not fixed[r][c]:
                    m[r][c] = k < len(bits) and bits[k] == "1"
                    k += 1
        up = not up
        col -= 2

    best = None
    for mask, fn in enumerate(_MASKS):
        g = [[m[r][c] ^ (not fixed[r][c] and fn(r, c)) for c in range(n)] for r in range(n)]
        f = _format_bits(mask)
        for i in range(15):
            b = bool(f >> i & 1)
            if i < 6:
                g[i][8] = b
            elif i < 8:
                g[i + 1][8] = b
            else:
                g[n - 15 + i][8] = b
            if i < 8:
                g[8][n - 1 - i] = b
            elif i == 8:
                g[8][7] = b
            else:
                g[8][14 - i] = b
        g[n - 8][8] = True
        s = _penalty(g)
        if best is None or s < best[0]:
            best = (s, g)
    return best[1]
