// Adobe Glyph List (AGL / AGLFN) mappings.
// Copyright 1997-2019 Adobe. All rights reserved.
// Licensed under the Adobe 3-Clause BSD License; see THIRD_PARTY_NOTICES.

const std = @import("std");

/// Compact fixed-capacity UTF-8 Unicode mapping for a single PDF character code or glyph name.
/// Holds up to 15 UTF-8 bytes (e.g. 5 BMP CJK chars, 3 supplementary chars, or 15 ASCII chars)
/// in exactly 16 bytes with zero heap allocations.
pub const UnicodeMapping = struct {
    len: u8 = 0,
    buf: [15]u8 = .{0} ** 15,

    pub fn empty() UnicodeMapping {
        return .{};
    }

    pub fn fromCodepoint(cp: u21) UnicodeMapping {
        var m: UnicodeMapping = .{};
        m.appendCodepoint(cp);
        return m;
    }

    pub fn fromCodepoints(cps: []const u21) UnicodeMapping {
        var m: UnicodeMapping = .{};
        for (cps) |cp| {
            m.appendCodepoint(cp);
        }
        return m;
    }

    pub fn appendCodepoint(self: *UnicodeMapping, cp: u21) void {
        if (!std.unicode.utf8ValidCodepoint(cp)) return;
        const n = std.unicode.utf8CodepointSequenceLength(cp) catch return;
        if (@as(usize, self.len) + n > self.buf.len) return;
        const written = std.unicode.utf8Encode(cp, self.buf[self.len..]) catch return;
        self.len += @intCast(written);
    }

    pub fn utf8Slice(self: *const UnicodeMapping) []const u8 {
        return self.buf[0..self.len];
    }

    pub fn isEmpty(self: *const UnicodeMapping) bool {
        return self.len == 0;
    }

    pub fn firstCodepoint(self: *const UnicodeMapping) ?u21 {
        if (self.len == 0) return null;
        const seq_len = std.unicode.utf8ByteSequenceLength(self.buf[0]) catch return null;
        if (seq_len > self.len) return null;
        return std.unicode.utf8Decode(self.buf[0..seq_len]) catch null;
    }
};

const RawAglEntry = struct {
    name: []const u8,
    cp: u16,
};

// Standard Adobe Glyph List (AGL / AGLFN) subset covering ISO 32000-1 Annex D
// (WinAnsi, MacRoman, Standard, PDFDoc, Symbol), Latin Extended, Greek, math,
// punctuation, currency, and ligatures. Single ASCII letters A-Z/a-z are handled
// directly without table storage.
const raw_agl_entries = [_]RawAglEntry{
    // ASCII punctuation & digits
    .{ .name = "space", .cp = 0x0020 },
    .{ .name = "exclam", .cp = 0x0021 },
    .{ .name = "quotedbl", .cp = 0x0022 },
    .{ .name = "numbersign", .cp = 0x0023 },
    .{ .name = "dollar", .cp = 0x0024 },
    .{ .name = "percent", .cp = 0x0025 },
    .{ .name = "ampersand", .cp = 0x0026 },
    .{ .name = "quotesingle", .cp = 0x0027 },
    .{ .name = "parenleft", .cp = 0x0028 },
    .{ .name = "parenright", .cp = 0x0029 },
    .{ .name = "asterisk", .cp = 0x002A },
    .{ .name = "plus", .cp = 0x002B },
    .{ .name = "comma", .cp = 0x002C },
    .{ .name = "hyphen", .cp = 0x002D },
    .{ .name = "period", .cp = 0x002E },
    .{ .name = "slash", .cp = 0x002F },
    .{ .name = "zero", .cp = 0x0030 },
    .{ .name = "one", .cp = 0x0031 },
    .{ .name = "two", .cp = 0x0032 },
    .{ .name = "three", .cp = 0x0033 },
    .{ .name = "four", .cp = 0x0034 },
    .{ .name = "five", .cp = 0x0035 },
    .{ .name = "six", .cp = 0x0036 },
    .{ .name = "seven", .cp = 0x0037 },
    .{ .name = "eight", .cp = 0x0038 },
    .{ .name = "nine", .cp = 0x0039 },
    .{ .name = "colon", .cp = 0x003A },
    .{ .name = "semicolon", .cp = 0x003B },
    .{ .name = "less", .cp = 0x003C },
    .{ .name = "equal", .cp = 0x003D },
    .{ .name = "greater", .cp = 0x003E },
    .{ .name = "question", .cp = 0x003F },
    .{ .name = "at", .cp = 0x0040 },
    .{ .name = "bracketleft", .cp = 0x005B },
    .{ .name = "backslash", .cp = 0x005C },
    .{ .name = "bracketright", .cp = 0x005D },
    .{ .name = "asciicircum", .cp = 0x005E },
    .{ .name = "underscore", .cp = 0x005F },
    .{ .name = "grave", .cp = 0x0060 },
    .{ .name = "braceleft", .cp = 0x007B },
    .{ .name = "bar", .cp = 0x007C },
    .{ .name = "braceright", .cp = 0x007D },
    .{ .name = "asciitilde", .cp = 0x007E },

    // Latin-1 Supplement
    .{ .name = "nbspace", .cp = 0x00A0 },
    .{ .name = "nonbreakingspace", .cp = 0x00A0 },
    .{ .name = "exclamdown", .cp = 0x00A1 },
    .{ .name = "cent", .cp = 0x00A2 },
    .{ .name = "sterling", .cp = 0x00A3 },
    .{ .name = "currency", .cp = 0x00A4 },
    .{ .name = "yen", .cp = 0x00A5 },
    .{ .name = "brokenbar", .cp = 0x00A6 },
    .{ .name = "section", .cp = 0x00A7 },
    .{ .name = "dieresis", .cp = 0x00A8 },
    .{ .name = "copyright", .cp = 0x00A9 },
    .{ .name = "ordfeminine", .cp = 0x00AA },
    .{ .name = "guillemotleft", .cp = 0x00AB },
    .{ .name = "logicalnot", .cp = 0x00AC },
    .{ .name = "sfthyphen", .cp = 0x00AD },
    .{ .name = "softhyphen", .cp = 0x00AD },
    .{ .name = "registered", .cp = 0x00AE },
    .{ .name = "macron", .cp = 0x00AF },
    .{ .name = "overscore", .cp = 0x00AF },
    .{ .name = "degree", .cp = 0x00B0 },
    .{ .name = "plusminus", .cp = 0x00B1 },
    .{ .name = "twosuperior", .cp = 0x00B2 },
    .{ .name = "threesuperior", .cp = 0x00B3 },
    .{ .name = "acute", .cp = 0x00B4 },
    .{ .name = "mu", .cp = 0x00B5 },
    .{ .name = "paragraph", .cp = 0x00B6 },
    .{ .name = "periodcentered", .cp = 0x00B7 },
    .{ .name = "middot", .cp = 0x00B7 },
    .{ .name = "cedilla", .cp = 0x00B8 },
    .{ .name = "onesuperior", .cp = 0x00B9 },
    .{ .name = "ordmasculine", .cp = 0x00BA },
    .{ .name = "guillemotright", .cp = 0x00BB },
    .{ .name = "onequarter", .cp = 0x00BC },
    .{ .name = "onehalf", .cp = 0x00BD },
    .{ .name = "threequarters", .cp = 0x00BE },
    .{ .name = "questiondown", .cp = 0x00BF },
    .{ .name = "Agrave", .cp = 0x00C0 },
    .{ .name = "Aacute", .cp = 0x00C1 },
    .{ .name = "Acircumflex", .cp = 0x00C2 },
    .{ .name = "Atilde", .cp = 0x00C3 },
    .{ .name = "Adieresis", .cp = 0x00C4 },
    .{ .name = "Aring", .cp = 0x00C5 },
    .{ .name = "AE", .cp = 0x00C6 },
    .{ .name = "Ccedilla", .cp = 0x00C7 },
    .{ .name = "Egrave", .cp = 0x00C8 },
    .{ .name = "Eacute", .cp = 0x00C9 },
    .{ .name = "Ecircumflex", .cp = 0x00CA },
    .{ .name = "Edieresis", .cp = 0x00CB },
    .{ .name = "Igrave", .cp = 0x00CC },
    .{ .name = "Iacute", .cp = 0x00CD },
    .{ .name = "Icircumflex", .cp = 0x00CE },
    .{ .name = "Idieresis", .cp = 0x00CF },
    .{ .name = "Eth", .cp = 0x00D0 },
    .{ .name = "Ntilde", .cp = 0x00D1 },
    .{ .name = "Ograve", .cp = 0x00D2 },
    .{ .name = "Oacute", .cp = 0x00D3 },
    .{ .name = "Ocircumflex", .cp = 0x00D4 },
    .{ .name = "Otilde", .cp = 0x00D5 },
    .{ .name = "Odieresis", .cp = 0x00D6 },
    .{ .name = "multiply", .cp = 0x00D7 },
    .{ .name = "Oslash", .cp = 0x00D8 },
    .{ .name = "Ugrave", .cp = 0x00D9 },
    .{ .name = "Uacute", .cp = 0x00DA },
    .{ .name = "Ucircumflex", .cp = 0x00DB },
    .{ .name = "Udieresis", .cp = 0x00DC },
    .{ .name = "Yacute", .cp = 0x00DD },
    .{ .name = "Thorn", .cp = 0x00DE },
    .{ .name = "germandbls", .cp = 0x00DF },
    .{ .name = "agrave", .cp = 0x00E0 },
    .{ .name = "aacute", .cp = 0x00E1 },
    .{ .name = "acircumflex", .cp = 0x00E2 },
    .{ .name = "atilde", .cp = 0x00E3 },
    .{ .name = "adieresis", .cp = 0x00E4 },
    .{ .name = "aring", .cp = 0x00E5 },
    .{ .name = "ae", .cp = 0x00E6 },
    .{ .name = "ccedilla", .cp = 0x00E7 },
    .{ .name = "egrave", .cp = 0x00E8 },
    .{ .name = "eacute", .cp = 0x00E9 },
    .{ .name = "ecircumflex", .cp = 0x00EA },
    .{ .name = "edieresis", .cp = 0x00EB },
    .{ .name = "igrave", .cp = 0x00EC },
    .{ .name = "iacute", .cp = 0x00ED },
    .{ .name = "icircumflex", .cp = 0x00EE },
    .{ .name = "idieresis", .cp = 0x00EF },
    .{ .name = "eth", .cp = 0x00F0 },
    .{ .name = "ntilde", .cp = 0x00F1 },
    .{ .name = "ograve", .cp = 0x00F2 },
    .{ .name = "oacute", .cp = 0x00F3 },
    .{ .name = "ocircumflex", .cp = 0x00F4 },
    .{ .name = "otilde", .cp = 0x00F5 },
    .{ .name = "odieresis", .cp = 0x00F6 },
    .{ .name = "divide", .cp = 0x00F7 },
    .{ .name = "oslash", .cp = 0x00F8 },
    .{ .name = "ugrave", .cp = 0x00F9 },
    .{ .name = "uacute", .cp = 0x00FA },
    .{ .name = "ucircumflex", .cp = 0x00FB },
    .{ .name = "udieresis", .cp = 0x00FC },
    .{ .name = "yacute", .cp = 0x00FD },
    .{ .name = "thorn", .cp = 0x00FE },
    .{ .name = "ydieresis", .cp = 0x00FF },

    // Latin Extended-A/B & Spacing Modifiers
    .{ .name = "Amacron", .cp = 0x0100 },
    .{ .name = "amacron", .cp = 0x0101 },
    .{ .name = "Abreve", .cp = 0x0102 },
    .{ .name = "abreve", .cp = 0x0103 },
    .{ .name = "Aogonek", .cp = 0x0104 },
    .{ .name = "aogonek", .cp = 0x0105 },
    .{ .name = "Cacute", .cp = 0x0106 },
    .{ .name = "cacute", .cp = 0x0107 },
    .{ .name = "Ccircumflex", .cp = 0x0108 },
    .{ .name = "ccircumflex", .cp = 0x0109 },
    .{ .name = "Cdotaccent", .cp = 0x010A },
    .{ .name = "cdotaccent", .cp = 0x010B },
    .{ .name = "Ccaron", .cp = 0x010C },
    .{ .name = "ccaron", .cp = 0x010D },
    .{ .name = "Dcaron", .cp = 0x010E },
    .{ .name = "dcaron", .cp = 0x010F },
    .{ .name = "Dcroat", .cp = 0x0110 },
    .{ .name = "dcroat", .cp = 0x0111 },
    .{ .name = "Emacron", .cp = 0x0112 },
    .{ .name = "emacron", .cp = 0x0113 },
    .{ .name = "Ebreve", .cp = 0x0114 },
    .{ .name = "ebreve", .cp = 0x0115 },
    .{ .name = "Edotaccent", .cp = 0x0116 },
    .{ .name = "edotaccent", .cp = 0x0117 },
    .{ .name = "Eogonek", .cp = 0x0118 },
    .{ .name = "eogonek", .cp = 0x0119 },
    .{ .name = "Ecaron", .cp = 0x011A },
    .{ .name = "ecaron", .cp = 0x011B },
    .{ .name = "Gcircumflex", .cp = 0x011C },
    .{ .name = "gcircumflex", .cp = 0x011D },
    .{ .name = "Gbreve", .cp = 0x011E },
    .{ .name = "gbreve", .cp = 0x011F },
    .{ .name = "Gdotaccent", .cp = 0x0120 },
    .{ .name = "gdotaccent", .cp = 0x0121 },
    .{ .name = "Gcommaaccent", .cp = 0x0122 },
    .{ .name = "gcommaaccent", .cp = 0x0123 },
    .{ .name = "Hcircumflex", .cp = 0x0124 },
    .{ .name = "hcircumflex", .cp = 0x0125 },
    .{ .name = "Hbar", .cp = 0x0126 },
    .{ .name = "hbar", .cp = 0x0127 },
    .{ .name = "Itilde", .cp = 0x0128 },
    .{ .name = "itilde", .cp = 0x0129 },
    .{ .name = "Imacron", .cp = 0x012A },
    .{ .name = "imacron", .cp = 0x012B },
    .{ .name = "Ibreve", .cp = 0x012C },
    .{ .name = "ibreve", .cp = 0x012D },
    .{ .name = "Iogonek", .cp = 0x012E },
    .{ .name = "iogonek", .cp = 0x012F },
    .{ .name = "Idotaccent", .cp = 0x0130 },
    .{ .name = "dotlessi", .cp = 0x0131 },
    .{ .name = "IJ", .cp = 0x0132 },
    .{ .name = "ij", .cp = 0x0133 },
    .{ .name = "Jcircumflex", .cp = 0x0134 },
    .{ .name = "jcircumflex", .cp = 0x0135 },
    .{ .name = "Kcommaaccent", .cp = 0x0136 },
    .{ .name = "kcommaaccent", .cp = 0x0137 },
    .{ .name = "Lacute", .cp = 0x0139 },
    .{ .name = "lacute", .cp = 0x013A },
    .{ .name = "Lcommaaccent", .cp = 0x013B },
    .{ .name = "lcommaaccent", .cp = 0x013C },
    .{ .name = "Lcaron", .cp = 0x013D },
    .{ .name = "lcaron", .cp = 0x013E },
    .{ .name = "Ldot", .cp = 0x013F },
    .{ .name = "ldot", .cp = 0x0140 },
    .{ .name = "Lslash", .cp = 0x0141 },
    .{ .name = "lslash", .cp = 0x0142 },
    .{ .name = "Nacute", .cp = 0x0143 },
    .{ .name = "nacute", .cp = 0x0144 },
    .{ .name = "Ncommaaccent", .cp = 0x0145 },
    .{ .name = "ncommaaccent", .cp = 0x0146 },
    .{ .name = "Ncaron", .cp = 0x0147 },
    .{ .name = "ncaron", .cp = 0x0148 },
    .{ .name = "Eng", .cp = 0x014A },
    .{ .name = "eng", .cp = 0x014B },
    .{ .name = "Omacron", .cp = 0x014C },
    .{ .name = "omacron", .cp = 0x014D },
    .{ .name = "Obreve", .cp = 0x014E },
    .{ .name = "obreve", .cp = 0x014F },
    .{ .name = "Ohungarumlaut", .cp = 0x0150 },
    .{ .name = "ohungarumlaut", .cp = 0x0151 },
    .{ .name = "OE", .cp = 0x0152 },
    .{ .name = "oe", .cp = 0x0153 },
    .{ .name = "Racute", .cp = 0x0154 },
    .{ .name = "racute", .cp = 0x0155 },
    .{ .name = "Rcommaaccent", .cp = 0x0156 },
    .{ .name = "rcommaaccent", .cp = 0x0157 },
    .{ .name = "Rcaron", .cp = 0x0158 },
    .{ .name = "rcaron", .cp = 0x0159 },
    .{ .name = "Sacute", .cp = 0x015A },
    .{ .name = "sacute", .cp = 0x015B },
    .{ .name = "Scircumflex", .cp = 0x015C },
    .{ .name = "scircumflex", .cp = 0x015D },
    .{ .name = "Scedilla", .cp = 0x015E },
    .{ .name = "scedilla", .cp = 0x015F },
    .{ .name = "Scaron", .cp = 0x0160 },
    .{ .name = "scaron", .cp = 0x0161 },
    .{ .name = "Tcedilla", .cp = 0x0162 },
    .{ .name = "tcedilla", .cp = 0x0163 },
    .{ .name = "Tcaron", .cp = 0x0164 },
    .{ .name = "tcaron", .cp = 0x0165 },
    .{ .name = "Tbar", .cp = 0x0166 },
    .{ .name = "tbar", .cp = 0x0167 },
    .{ .name = "Utilde", .cp = 0x0168 },
    .{ .name = "utilde", .cp = 0x0169 },
    .{ .name = "Umacron", .cp = 0x016A },
    .{ .name = "umacron", .cp = 0x016B },
    .{ .name = "Ubreve", .cp = 0x016C },
    .{ .name = "ubreve", .cp = 0x016D },
    .{ .name = "Uring", .cp = 0x016E },
    .{ .name = "uring", .cp = 0x016F },
    .{ .name = "Uhungarumlaut", .cp = 0x0170 },
    .{ .name = "uhungarumlaut", .cp = 0x0171 },
    .{ .name = "Uogonek", .cp = 0x0172 },
    .{ .name = "uogonek", .cp = 0x0173 },
    .{ .name = "Wcircumflex", .cp = 0x0174 },
    .{ .name = "wcircumflex", .cp = 0x0175 },
    .{ .name = "Ycircumflex", .cp = 0x0176 },
    .{ .name = "ycircumflex", .cp = 0x0177 },
    .{ .name = "Ydieresis", .cp = 0x0178 },
    .{ .name = "Zacute", .cp = 0x0179 },
    .{ .name = "zacute", .cp = 0x017A },
    .{ .name = "Zdotaccent", .cp = 0x017B },
    .{ .name = "zdotaccent", .cp = 0x017C },
    .{ .name = "Zcaron", .cp = 0x017D },
    .{ .name = "zcaron", .cp = 0x017E },
    .{ .name = "longs", .cp = 0x017F },
    .{ .name = "florin", .cp = 0x0192 },
    .{ .name = "Scommaaccent", .cp = 0x0218 },
    .{ .name = "scommaaccent", .cp = 0x0219 },
    .{ .name = "Tcommaaccent", .cp = 0x021A },
    .{ .name = "tcommaaccent", .cp = 0x021B },
    .{ .name = "dotlessj", .cp = 0x0237 },
    .{ .name = "circumflex", .cp = 0x02C6 },
    .{ .name = "caron", .cp = 0x02C7 },
    .{ .name = "breve", .cp = 0x02D8 },
    .{ .name = "dotaccent", .cp = 0x02D9 },
    .{ .name = "ring", .cp = 0x02DA },
    .{ .name = "ogonek", .cp = 0x02DB },
    .{ .name = "tilde", .cp = 0x02DC },
    .{ .name = "hungarumlaut", .cp = 0x02DD },

    // Greek (Symbol & AGL)
    .{ .name = "Alpha", .cp = 0x0391 },
    .{ .name = "Beta", .cp = 0x0392 },
    .{ .name = "Gamma", .cp = 0x0393 },
    .{ .name = "Delta", .cp = 0x0394 },
    .{ .name = "Epsilon", .cp = 0x0395 },
    .{ .name = "Zeta", .cp = 0x0396 },
    .{ .name = "Eta", .cp = 0x0397 },
    .{ .name = "Theta", .cp = 0x0398 },
    .{ .name = "Iota", .cp = 0x0399 },
    .{ .name = "Kappa", .cp = 0x039A },
    .{ .name = "Lambda", .cp = 0x039B },
    .{ .name = "Mu", .cp = 0x039C },
    .{ .name = "Nu", .cp = 0x039D },
    .{ .name = "Xi", .cp = 0x039E },
    .{ .name = "Omicron", .cp = 0x039F },
    .{ .name = "Pi", .cp = 0x03A0 },
    .{ .name = "Rho", .cp = 0x03A1 },
    .{ .name = "Sigma", .cp = 0x03A3 },
    .{ .name = "Tau", .cp = 0x03A4 },
    .{ .name = "Upsilon", .cp = 0x03A5 },
    .{ .name = "Phi", .cp = 0x03A6 },
    .{ .name = "Chi", .cp = 0x03A7 },
    .{ .name = "Psi", .cp = 0x03A8 },
    .{ .name = "Omega", .cp = 0x03A9 },
    .{ .name = "alpha", .cp = 0x03B1 },
    .{ .name = "beta", .cp = 0x03B2 },
    .{ .name = "gamma", .cp = 0x03B3 },
    .{ .name = "delta", .cp = 0x03B4 },
    .{ .name = "epsilon", .cp = 0x03B5 },
    .{ .name = "zeta", .cp = 0x03B6 },
    .{ .name = "eta", .cp = 0x03B7 },
    .{ .name = "theta", .cp = 0x03B8 },
    .{ .name = "iota", .cp = 0x03B9 },
    .{ .name = "kappa", .cp = 0x03BA },
    .{ .name = "lambda", .cp = 0x03BB },
    .{ .name = "nu", .cp = 0x03BD },
    .{ .name = "xi", .cp = 0x03BE },
    .{ .name = "omicron", .cp = 0x03BF },
    .{ .name = "pi", .cp = 0x03C0 },
    .{ .name = "rho", .cp = 0x03C1 },
    .{ .name = "sigma1", .cp = 0x03C2 },
    .{ .name = "sigma", .cp = 0x03C3 },
    .{ .name = "tau", .cp = 0x03C4 },
    .{ .name = "upsilon", .cp = 0x03C5 },
    .{ .name = "phi", .cp = 0x03C6 },
    .{ .name = "chi", .cp = 0x03C7 },
    .{ .name = "psi", .cp = 0x03C8 },
    .{ .name = "omega", .cp = 0x03C9 },
    .{ .name = "theta1", .cp = 0x03D1 },
    .{ .name = "Upsilon1", .cp = 0x03D2 },
    .{ .name = "phi1", .cp = 0x03D5 },
    .{ .name = "omega1", .cp = 0x03D6 },

    // Punctuation, Dashes, Quotes, Spaces, Currency
    .{ .name = "figuredash", .cp = 0x2012 },
    .{ .name = "endash", .cp = 0x2013 },
    .{ .name = "emdash", .cp = 0x2014 },
    .{ .name = "horizontalbar", .cp = 0x2015 },
    .{ .name = "dblverticalbar", .cp = 0x2016 },
    .{ .name = "underscoredbl", .cp = 0x2017 },
    .{ .name = "quoteleft", .cp = 0x2018 },
    .{ .name = "quoteright", .cp = 0x2019 },
    .{ .name = "quotesinglbase", .cp = 0x201A },
    .{ .name = "quotereversed", .cp = 0x201B },
    .{ .name = "quotedblleft", .cp = 0x201C },
    .{ .name = "quotedblright", .cp = 0x201D },
    .{ .name = "quotedblbase", .cp = 0x201E },
    .{ .name = "dagger", .cp = 0x2020 },
    .{ .name = "daggerdbl", .cp = 0x2021 },
    .{ .name = "Bullet", .cp = 0x2022 },
    .{ .name = "bullet", .cp = 0x2022 },
    .{ .name = "onedotenleader", .cp = 0x2024 },
    .{ .name = "twodotenleader", .cp = 0x2025 },
    .{ .name = "ellipsis", .cp = 0x2026 },
    .{ .name = "perthousand", .cp = 0x2030 },
    .{ .name = "minute", .cp = 0x2032 },
    .{ .name = "second", .cp = 0x2033 },
    .{ .name = "guilsinglleft", .cp = 0x2039 },
    .{ .name = "guilsinglright", .cp = 0x203A },
    .{ .name = "exclamdbl", .cp = 0x203C },
    .{ .name = "fraction", .cp = 0x2044 },
    .{ .name = "zerosuperior", .cp = 0x2070 },
    .{ .name = "foursuperior", .cp = 0x2074 },
    .{ .name = "fivesuperior", .cp = 0x2075 },
    .{ .name = "sixsuperior", .cp = 0x2076 },
    .{ .name = "sevensuperior", .cp = 0x2077 },
    .{ .name = "eightsuperior", .cp = 0x2078 },
    .{ .name = "ninesuperior", .cp = 0x2079 },
    .{ .name = "zeroinferior", .cp = 0x2080 },
    .{ .name = "oneinferior", .cp = 0x2081 },
    .{ .name = "twoinferior", .cp = 0x2082 },
    .{ .name = "threeinferior", .cp = 0x2083 },
    .{ .name = "fourinferior", .cp = 0x2084 },
    .{ .name = "fiveinferior", .cp = 0x2085 },
    .{ .name = "sixinferior", .cp = 0x2086 },
    .{ .name = "seveninferior", .cp = 0x2087 },
    .{ .name = "eightinferior", .cp = 0x2088 },
    .{ .name = "nineinferior", .cp = 0x2089 },
    .{ .name = "colonmonetary", .cp = 0x20A1 },
    .{ .name = "franc", .cp = 0x20A3 },
    .{ .name = "lira", .cp = 0x20A4 },
    .{ .name = "peseta", .cp = 0x20A7 },
    .{ .name = "dong", .cp = 0x20AB },
    .{ .name = "Euro", .cp = 0x20AC },

    // Letterlike, Arrows, Math, Technical, Geometric, Misc Symbols
    .{ .name = "Ifraktur", .cp = 0x2111 },
    .{ .name = "weierstrass", .cp = 0x2118 },
    .{ .name = "Rfraktur", .cp = 0x211C },
    .{ .name = "trademark", .cp = 0x2122 },
    .{ .name = "Ohm", .cp = 0x2126 },
    .{ .name = "estimated", .cp = 0x212E },
    .{ .name = "aleph", .cp = 0x2135 },
    .{ .name = "onethird", .cp = 0x2153 },
    .{ .name = "twothirds", .cp = 0x2154 },
    .{ .name = "oneeighth", .cp = 0x215B },
    .{ .name = "threeeighths", .cp = 0x215C },
    .{ .name = "fiveeighths", .cp = 0x215D },
    .{ .name = "seveneighths", .cp = 0x215E },
    .{ .name = "arrowleft", .cp = 0x2190 },
    .{ .name = "arrowup", .cp = 0x2191 },
    .{ .name = "arrowright", .cp = 0x2192 },
    .{ .name = "arrowdown", .cp = 0x2193 },
    .{ .name = "arrowboth", .cp = 0x2194 },
    .{ .name = "arrowupdn", .cp = 0x2195 },
    .{ .name = "carriagereturn", .cp = 0x21B5 },
    .{ .name = "arrowdblleft", .cp = 0x21D0 },
    .{ .name = "arrowdblup", .cp = 0x21D1 },
    .{ .name = "arrowdblright", .cp = 0x21D2 },
    .{ .name = "arrowdbldown", .cp = 0x21D3 },
    .{ .name = "arrowdblboth", .cp = 0x21D4 },
    .{ .name = "universal", .cp = 0x2200 },
    .{ .name = "partialdiff", .cp = 0x2202 },
    .{ .name = "existential", .cp = 0x2203 },
    .{ .name = "emptyset", .cp = 0x2205 },
    .{ .name = "gradient", .cp = 0x2207 },
    .{ .name = "element", .cp = 0x2208 },
    .{ .name = "notelement", .cp = 0x2209 },
    .{ .name = "suchthat", .cp = 0x220B },
    .{ .name = "product", .cp = 0x220F },
    .{ .name = "summation", .cp = 0x2211 },
    .{ .name = "minus", .cp = 0x2212 },
    .{ .name = "divisionslash", .cp = 0x2215 },
    .{ .name = "asteriskmath", .cp = 0x2217 },
    .{ .name = "radical", .cp = 0x221A },
    .{ .name = "proportional", .cp = 0x221D },
    .{ .name = "infinity", .cp = 0x221E },
    .{ .name = "orthogonal", .cp = 0x221F },
    .{ .name = "angle", .cp = 0x2220 },
    .{ .name = "logicaland", .cp = 0x2227 },
    .{ .name = "logicalor", .cp = 0x2228 },
    .{ .name = "intersection", .cp = 0x2229 },
    .{ .name = "union", .cp = 0x222A },
    .{ .name = "integral", .cp = 0x222B },
    .{ .name = "therefore", .cp = 0x2234 },
    .{ .name = "similar", .cp = 0x223C },
    .{ .name = "congruent", .cp = 0x2245 },
    .{ .name = "approxequal", .cp = 0x2248 },
    .{ .name = "notequal", .cp = 0x2260 },
    .{ .name = "equivalence", .cp = 0x2261 },
    .{ .name = "lessequal", .cp = 0x2264 },
    .{ .name = "greaterequal", .cp = 0x2265 },
    .{ .name = "propersubset", .cp = 0x2282 },
    .{ .name = "propersuperset", .cp = 0x2283 },
    .{ .name = "notsubset", .cp = 0x2284 },
    .{ .name = "reflexsubset", .cp = 0x2286 },
    .{ .name = "reflexsuperset", .cp = 0x2287 },
    .{ .name = "circleplus", .cp = 0x2295 },
    .{ .name = "circlemultiply", .cp = 0x2297 },
    .{ .name = "perpendicular", .cp = 0x22A5 },
    .{ .name = "dotmath", .cp = 0x22C5 },
    .{ .name = "integraltp", .cp = 0x2320 },
    .{ .name = "integralbt", .cp = 0x2321 },
    .{ .name = "angleleft", .cp = 0x2329 },
    .{ .name = "angleright", .cp = 0x232A },
    .{ .name = "parenlefttp", .cp = 0x239B },
    .{ .name = "parenleftex", .cp = 0x239C },
    .{ .name = "parenleftbt", .cp = 0x239D },
    .{ .name = "parenrighttp", .cp = 0x239E },
    .{ .name = "parenrightex", .cp = 0x239F },
    .{ .name = "parenrightbt", .cp = 0x23A0 },
    .{ .name = "bracketlefttp", .cp = 0x23A1 },
    .{ .name = "bracketleftex", .cp = 0x23A2 },
    .{ .name = "bracketleftbt", .cp = 0x23A3 },
    .{ .name = "bracketrighttp", .cp = 0x23A4 },
    .{ .name = "bracketrightex", .cp = 0x23A5 },
    .{ .name = "bracketrightbt", .cp = 0x23A6 },
    .{ .name = "bracelefttp", .cp = 0x23A7 },
    .{ .name = "braceleftmid", .cp = 0x23A8 },
    .{ .name = "braceleftbt", .cp = 0x23A9 },
    .{ .name = "braceex", .cp = 0x23AA },
    .{ .name = "bracerighttp", .cp = 0x23AB },
    .{ .name = "bracerightmid", .cp = 0x23AC },
    .{ .name = "bracerightbt", .cp = 0x23AD },
    .{ .name = "integralex", .cp = 0x23AE },
    .{ .name = "lozenge", .cp = 0x25CA },
    .{ .name = "spade", .cp = 0x2660 },
    .{ .name = "club", .cp = 0x2663 },
    .{ .name = "heart", .cp = 0x2665 },
    .{ .name = "diamond", .cp = 0x2666 },

    // Standard AGL Ligatures
    .{ .name = "ff", .cp = 0xFB00 },
    .{ .name = "fi", .cp = 0xFB01 },
    .{ .name = "fl", .cp = 0xFB02 },
    .{ .name = "ffi", .cp = 0xFB03 },
    .{ .name = "ffl", .cp = 0xFB04 },
    .{ .name = "st", .cp = 0xFB06 },

    // Common afii symbols
    .{ .name = "afii00208", .cp = 0x2015 },
    .{ .name = "afii08941", .cp = 0x20A4 },
    .{ .name = "afii61248", .cp = 0x2105 },
    .{ .name = "afii61289", .cp = 0x2113 },
    .{ .name = "afii61352", .cp = 0x2116 },

    // TeX / Computer Modern / AMS / Adobe math & Greek aliases
    .{ .name = "Circle", .cp = 0x25CB },
    .{ .name = "Ifractur", .cp = 0x2111 },
    .{ .name = "Rfractur", .cp = 0x211C },
    .{ .name = "angbracketleft", .cp = 0x27E8 },
    .{ .name = "angbracketright", .cp = 0x27E9 },
    .{ .name = "arrowbothv", .cp = 0x2195 },
    .{ .name = "arrowdblbothv", .cp = 0x21D5 },
    .{ .name = "asymptoticallyequal", .cp = 0x2243 },
    .{ .name = "bardbl", .cp = 0x2225 },
    .{ .name = "bracehtipdownleft", .cp = 0x23DE },
    .{ .name = "bracehtipdownright", .cp = 0x23DE },
    .{ .name = "bracehtipupleft", .cp = 0x23DF },
    .{ .name = "bracehtipupright", .cp = 0x23DF },
    .{ .name = "ceilingleft", .cp = 0x2308 },
    .{ .name = "ceilingright", .cp = 0x2309 },
    .{ .name = "circledivide", .cp = 0x2298 },
    .{ .name = "circledot", .cp = 0x2299 },
    .{ .name = "circleminus", .cp = 0x2296 },
    .{ .name = "compwordmark", .cp = 0x200C },
    .{ .name = "contintegral", .cp = 0x222E },
    .{ .name = "coproduct", .cp = 0x2210 },
    .{ .name = "dblarrowboth", .cp = 0x21D4 },
    .{ .name = "dblarrowdown", .cp = 0x21D3 },
    .{ .name = "dblarrowleft", .cp = 0x21D0 },
    .{ .name = "dblarrowright", .cp = 0x21D2 },
    .{ .name = "dblarrowup", .cp = 0x21D1 },
    .{ .name = "diamondmath", .cp = 0x22C4 },
    .{ .name = "epsilon1", .cp = 0x03F5 },
    .{ .name = "flat", .cp = 0x266D },
    .{ .name = "floorleft", .cp = 0x230A },
    .{ .name = "floorright", .cp = 0x230B },
    .{ .name = "follows", .cp = 0x227B },
    .{ .name = "followsequal", .cp = 0x2AB0 },
    .{ .name = "frown", .cp = 0x2322 },
    .{ .name = "greatermuch", .cp = 0x226B },
    .{ .name = "greaterorsimilar", .cp = 0x2273 },
    .{ .name = "hatwide", .cp = 0x02C6 },
    .{ .name = "intercal", .cp = 0x22BA },
    .{ .name = "kappa1", .cp = 0x03F0 },
    .{ .name = "latticetop", .cp = 0x22A4 },
    .{ .name = "lessmuch", .cp = 0x226A },
    .{ .name = "lessorsimilar", .cp = 0x2272 },
    .{ .name = "lscript", .cp = 0x2113 },
    .{ .name = "mapsto", .cp = 0x21A6 },
    .{ .name = "measuredangle", .cp = 0x2221 },
    .{ .name = "mu1", .cp = 0x00B5 },
    .{ .name = "nabla", .cp = 0x2207 },
    .{ .name = "natural", .cp = 0x266E },
    .{ .name = "negationslash", .cp = 0x0338 },
    .{ .name = "nequal", .cp = 0x2260 },
    .{ .name = "notexistential", .cp = 0x2204 },
    .{ .name = "notparallel", .cp = 0x2226 },
    .{ .name = "openbullet", .cp = 0x25E6 },
    .{ .name = "owner", .cp = 0x220B },
    .{ .name = "parallel", .cp = 0x2225 },
    .{ .name = "pi1", .cp = 0x03D6 },
    .{ .name = "precedes", .cp = 0x227A },
    .{ .name = "precedesequal", .cp = 0x2AAF },
    .{ .name = "prime", .cp = 0x2032 },
    .{ .name = "rho1", .cp = 0x03F1 },
    .{ .name = "setminus", .cp = 0x2216 },
    .{ .name = "sharp", .cp = 0x266F },
    .{ .name = "similarequal", .cp = 0x2243 },
    .{ .name = "slurabove", .cp = 0x2322 },
    .{ .name = "slurbelow", .cp = 0x2323 },
    .{ .name = "smile", .cp = 0x2323 },
    .{ .name = "squaresolid", .cp = 0x25A0 },
    .{ .name = "star", .cp = 0x22C6 },
    .{ .name = "subset", .cp = 0x2282 },
    .{ .name = "subseteq", .cp = 0x2286 },
    .{ .name = "subsetnoteql", .cp = 0x228A },
    .{ .name = "superset", .cp = 0x2283 },
    .{ .name = "superseteq", .cp = 0x2287 },
    .{ .name = "supsetnoteql", .cp = 0x228B },
    .{ .name = "tie", .cp = 0x0361 },
    .{ .name = "tildewide", .cp = 0x02DC },
    .{ .name = "tildewider", .cp = 0x02DC },
    .{ .name = "triangle", .cp = 0x25B3 },
    .{ .name = "triangleleft", .cp = 0x25C1 },
    .{ .name = "triangleright", .cp = 0x25B7 },
    .{ .name = "turnstileleft", .cp = 0x22A2 },
    .{ .name = "turnstileright", .cp = 0x22A3 },
    .{ .name = "unionsq", .cp = 0x2294 },
    .{ .name = "varepsilon", .cp = 0x03B5 },
    .{ .name = "varphi", .cp = 0x03C6 },
    .{ .name = "varpi", .cp = 0x03D6 },
    .{ .name = "varrho", .cp = 0x03F1 },
    .{ .name = "varsigma", .cp = 0x03C2 },
    .{ .name = "vartheta", .cp = 0x03D1 },
    .{ .name = "vector", .cp = 0x20D7 },
    .{ .name = "vextendsingle", .cp = 0x23D0 },
    .{ .name = "visiblespace", .cp = 0x2423 },
    .{ .name = "wreathproduct", .cp = 0x2240 },
    .{ .name = "Abreveacute", .cp = 0x1EAE },
    .{ .name = "abreveacute", .cp = 0x1EAF },
    .{ .name = "Abrevegrave", .cp = 0x1EB0 },
    .{ .name = "abrevegrave", .cp = 0x1EB1 },
    .{ .name = "Abrevehookabove", .cp = 0x1EB2 },
    .{ .name = "abrevehookabove", .cp = 0x1EB3 },
    .{ .name = "Abrevetilde", .cp = 0x1EB4 },
    .{ .name = "abrevetilde", .cp = 0x1EB5 },
    .{ .name = "Abrevedotbelow", .cp = 0x1EB6 },
    .{ .name = "abrevedotbelow", .cp = 0x1EB7 },
    .{ .name = "Acircumflexacute", .cp = 0x1EA4 },
    .{ .name = "acircumflexacute", .cp = 0x1EA5 },
    .{ .name = "Acircumflexgrave", .cp = 0x1EA6 },
    .{ .name = "acircumflexgrave", .cp = 0x1EA7 },
    .{ .name = "Acircumflexhookabove", .cp = 0x1EA8 },
    .{ .name = "acircumflexhookabove", .cp = 0x1EA9 },
    .{ .name = "Acircumflextilde", .cp = 0x1EAA },
    .{ .name = "acircumflextilde", .cp = 0x1EAB },
    .{ .name = "Acircumflexdotbelow", .cp = 0x1EAC },
    .{ .name = "acircumflexdotbelow", .cp = 0x1EAD },
    .{ .name = "Adotbelow", .cp = 0x1EA0 },
    .{ .name = "adotbelow", .cp = 0x1EA1 },
    .{ .name = "Ahookabove", .cp = 0x1EA2 },
    .{ .name = "ahookabove", .cp = 0x1EA3 },
    .{ .name = "Ecircumflexacute", .cp = 0x1EBE },
    .{ .name = "ecircumflexacute", .cp = 0x1EBF },
    .{ .name = "Ecircumflexgrave", .cp = 0x1EC0 },
    .{ .name = "ecircumflexgrave", .cp = 0x1EC1 },
    .{ .name = "Ecircumflexhookabove", .cp = 0x1EC2 },
    .{ .name = "ecircumflexhookabove", .cp = 0x1EC3 },
    .{ .name = "Ecircumflextilde", .cp = 0x1EC4 },
    .{ .name = "ecircumflextilde", .cp = 0x1EC5 },
    .{ .name = "Ecircumflexdotbelow", .cp = 0x1EC6 },
    .{ .name = "ecircumflexdotbelow", .cp = 0x1EC7 },
    .{ .name = "Edotbelow", .cp = 0x1EB8 },
    .{ .name = "edotbelow", .cp = 0x1EB9 },
    .{ .name = "Ehookabove", .cp = 0x1EBA },
    .{ .name = "ehookabove", .cp = 0x1EBB },
    .{ .name = "Etilde", .cp = 0x1EBC },
    .{ .name = "etilde", .cp = 0x1EBD },
    .{ .name = "Idotbelow", .cp = 0x1ECA },
    .{ .name = "idotbelow", .cp = 0x1ECB },
    .{ .name = "Ihookabove", .cp = 0x1EC8 },
    .{ .name = "ihookabove", .cp = 0x1EC9 },
    .{ .name = "Ocircumflexacute", .cp = 0x1ED0 },
    .{ .name = "ocircumflexacute", .cp = 0x1ED1 },
    .{ .name = "Ocircumflexgrave", .cp = 0x1ED2 },
    .{ .name = "ocircumflexgrave", .cp = 0x1ED3 },
    .{ .name = "Ocircumflexhookabove", .cp = 0x1ED4 },
    .{ .name = "ocircumflexhookabove", .cp = 0x1ED5 },
    .{ .name = "Ocircumflextilde", .cp = 0x1ED6 },
    .{ .name = "ocircumflextilde", .cp = 0x1ED7 },
    .{ .name = "Ocircumflexdotbelow", .cp = 0x1ED8 },
    .{ .name = "ocircumflexdotbelow", .cp = 0x1ED9 },
    .{ .name = "Odotbelow", .cp = 0x1ECC },
    .{ .name = "odotbelow", .cp = 0x1ECD },
    .{ .name = "Ohookabove", .cp = 0x1ECE },
    .{ .name = "ohookabove", .cp = 0x1ECF },
    .{ .name = "Ohorn", .cp = 0x01A0 },
    .{ .name = "ohorn", .cp = 0x01A1 },
    .{ .name = "Ohornacute", .cp = 0x1EDA },
    .{ .name = "ohornacute", .cp = 0x1EDB },
    .{ .name = "Ohorngrave", .cp = 0x1EDC },
    .{ .name = "ohorngrave", .cp = 0x1EDD },
    .{ .name = "Ohornhookabove", .cp = 0x1EDE },
    .{ .name = "ohornhookabove", .cp = 0x1EDF },
    .{ .name = "Ohorntilde", .cp = 0x1EE0 },
    .{ .name = "ohorntilde", .cp = 0x1EE1 },
    .{ .name = "Ohorndotbelow", .cp = 0x1EE2 },
    .{ .name = "ohorndotbelow", .cp = 0x1EE3 },
    .{ .name = "Udotbelow", .cp = 0x1EE4 },
    .{ .name = "udotbelow", .cp = 0x1EE5 },
    .{ .name = "Uhookabove", .cp = 0x1EE6 },
    .{ .name = "uhookabove", .cp = 0x1EE7 },
    .{ .name = "Uhorn", .cp = 0x01AF },
    .{ .name = "uhorn", .cp = 0x01B0 },
    .{ .name = "Uhornacute", .cp = 0x1EE8 },
    .{ .name = "uhornacute", .cp = 0x1EE9 },
    .{ .name = "Uhorngrave", .cp = 0x1EEA },
    .{ .name = "uhorngrave", .cp = 0x1EEB },
    .{ .name = "Uhornhookabove", .cp = 0x1EEC },
    .{ .name = "uhornhookabove", .cp = 0x1EED },
    .{ .name = "Uhorntilde", .cp = 0x1EEE },
    .{ .name = "uhorntilde", .cp = 0x1EEF },
    .{ .name = "Uhorndotbelow", .cp = 0x1EF0 },
    .{ .name = "uhorndotbelow", .cp = 0x1EF1 },
    .{ .name = "Ydotbelow", .cp = 0x1EF4 },
    .{ .name = "ydotbelow", .cp = 0x1EF5 },
    .{ .name = "Ygrave", .cp = 0x1EF2 },
    .{ .name = "ygrave", .cp = 0x1EF3 },
    .{ .name = "Yhookabove", .cp = 0x1EF6 },
    .{ .name = "yhookabove", .cp = 0x1EF7 },
    .{ .name = "Ytilde", .cp = 0x1EF8 },
    .{ .name = "ytilde", .cp = 0x1EF9 },
    .{ .name = "afii57415", .cp = 0x0627 },
};

// Comptime-packed, relocation-free sorted AGL table for tiny WASM size and O(log N) lookup.
const PackedAglTable = blk: {
    @setEvalBranchQuota(200_000);
    const n = raw_agl_entries.len;
    var sorted: [n]RawAglEntry = raw_agl_entries;
    // Shell sort at comptime (O(N log^2 N), much faster than insertion sort in Zig comptime)
    var gap: usize = n / 2;
    while (gap > 0) : (gap /= 2) {
        var i: usize = gap;
        while (i < n) : (i += 1) {
            const key = sorted[i];
            var j: usize = i;
            while (j >= gap and std.mem.order(u8, sorted[j - gap].name, key.name) == .gt) : (j -= gap) {
                sorted[j] = sorted[j - gap];
            }
            sorted[j] = key;
        }
    }

    var total_bytes: usize = 0;
    for (sorted, 0..) |entry, idx| {
        if (idx > 0 and std.mem.eql(u8, sorted[idx - 1].name, entry.name)) {
            @compileError("Duplicate AGL entry: " ++ entry.name);
        }
        total_bytes += entry.name.len;
    }

    var blob: [total_bytes]u8 = undefined;
    var offsets: [n + 1]u16 = undefined;
    var codepoints: [n]u16 = undefined;
    var cursor: usize = 0;
    for (sorted, 0..) |entry, idx| {
        offsets[idx] = @intCast(cursor);
        @memcpy(blob[cursor .. cursor + entry.name.len], entry.name);
        cursor += entry.name.len;
        codepoints[idx] = entry.cp;
    }
    offsets[n] = @intCast(cursor);

    const b_final = blob;
    const o_final = offsets;
    const c_final = codepoints;
    break :blk struct {
        const names_blob = b_final;
        const name_offsets = o_final;
        const cps = c_final;
        const count = n;

        fn lookup(name: []const u8) ?u16 {
            var lo: usize = 0;
            var hi: usize = count;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                const s = names_blob[name_offsets[mid]..name_offsets[mid + 1]];
                switch (std.mem.order(u8, s, name)) {
                    .eq => return cps[mid],
                    .lt => lo = mid + 1,
                    .gt => hi = mid,
                }
            }
            return null;
        }
    };
};

// Adobe ZapfDingbats glyph list (a1..a206) -> Unicode BMP codepoints (0 = unused).
const zapf_a_table = blk: {
    var t = [_]u16{0} ** 207;
    t[1] = 0x2701;
    t[2] = 0x2702;
    t[3] = 0x2703;
    t[4] = 0x2704;
    t[5] = 0x260E;
    t[6] = 0x2706;
    t[7] = 0x2707;
    t[8] = 0x2708;
    t[9] = 0x2709;
    t[10] = 0x261B;
    t[11] = 0x261E;
    t[12] = 0x270C;
    t[13] = 0x270D;
    t[14] = 0x270E;
    t[15] = 0x270F;
    t[16] = 0x2710;
    t[17] = 0x2711;
    t[18] = 0x2712;
    t[19] = 0x2713;
    t[20] = 0x2714;
    t[21] = 0x2715;
    t[22] = 0x2716;
    t[23] = 0x2717;
    t[24] = 0x2718;
    t[25] = 0x2719;
    t[26] = 0x271A;
    t[27] = 0x271B;
    t[28] = 0x271C;
    t[29] = 0x271D;
    t[30] = 0x271E;
    t[31] = 0x271F;
    t[32] = 0x2720;
    t[33] = 0x2721;
    t[34] = 0x2722;
    t[35] = 0x2723;
    t[36] = 0x2724;
    t[37] = 0x2725;
    t[38] = 0x2726;
    t[39] = 0x2727;
    t[40] = 0x2605;
    t[41] = 0x2729;
    t[42] = 0x272A;
    t[43] = 0x272B;
    t[44] = 0x272C;
    t[45] = 0x272D;
    t[46] = 0x272E;
    t[47] = 0x272F;
    t[48] = 0x2730;
    t[49] = 0x2731;
    t[50] = 0x2732;
    t[51] = 0x2733;
    t[52] = 0x2734;
    t[53] = 0x2735;
    t[54] = 0x2736;
    t[55] = 0x2737;
    t[56] = 0x2738;
    t[57] = 0x2739;
    t[58] = 0x273A;
    t[59] = 0x273B;
    t[60] = 0x273C;
    t[61] = 0x273D;
    t[62] = 0x273E;
    t[63] = 0x273F;
    t[64] = 0x2740;
    t[65] = 0x2741;
    t[66] = 0x2742;
    t[67] = 0x2743;
    t[68] = 0x2744;
    t[69] = 0x2745;
    t[70] = 0x2746;
    t[71] = 0x2747;
    t[72] = 0x2748;
    t[73] = 0x2749;
    t[74] = 0x274A;
    t[75] = 0x274B;
    t[76] = 0x25CF;
    t[77] = 0x274D;
    t[78] = 0x25A0;
    t[79] = 0x274F;
    t[80] = 0x2750;
    t[81] = 0x2751;
    t[82] = 0x2752;
    t[83] = 0x25B2;
    t[84] = 0x25BC;
    t[85] = 0x25C6;
    t[86] = 0x2756;
    t[87] = 0x25D7;
    t[88] = 0x2758;
    t[89] = 0x2759;
    t[90] = 0x275A;
    t[91] = 0x275B;
    t[92] = 0x275C;
    t[93] = 0x275D;
    t[94] = 0x275E;
    t[97] = 0x2761;
    t[98] = 0x2762;
    t[99] = 0x2763;
    t[100] = 0x2764;
    t[101] = 0x2765;
    t[102] = 0x2766;
    t[103] = 0x2767;
    t[104] = 0x2663;
    t[105] = 0x2666;
    t[106] = 0x2665;
    t[107] = 0x2660;
    t[108] = 0x2460;
    t[109] = 0x2461;
    t[110] = 0x2462;
    t[111] = 0x2463;
    t[112] = 0x2464;
    t[113] = 0x2465;
    t[114] = 0x2466;
    t[115] = 0x2467;
    t[116] = 0x2468;
    t[117] = 0x2469;
    t[118] = 0x2776;
    t[119] = 0x2777;
    t[120] = 0x2778;
    t[121] = 0x2779;
    t[122] = 0x277A;
    t[123] = 0x277B;
    t[124] = 0x277C;
    t[125] = 0x277D;
    t[126] = 0x277E;
    t[127] = 0x277F;
    t[128] = 0x2780;
    t[129] = 0x2781;
    t[130] = 0x2782;
    t[131] = 0x2783;
    t[132] = 0x2784;
    t[133] = 0x2785;
    t[134] = 0x2786;
    t[135] = 0x2787;
    t[136] = 0x2788;
    t[137] = 0x2789;
    t[138] = 0x278A;
    t[139] = 0x278B;
    t[140] = 0x278C;
    t[141] = 0x278D;
    t[142] = 0x278E;
    t[143] = 0x278F;
    t[144] = 0x2790;
    t[145] = 0x2791;
    t[146] = 0x2792;
    t[147] = 0x2793;
    t[148] = 0x2794;
    t[149] = 0x2192;
    t[150] = 0x2194;
    t[151] = 0x2195;
    t[152] = 0x2798;
    t[153] = 0x2799;
    t[154] = 0x279A;
    t[155] = 0x279B;
    t[156] = 0x279C;
    t[157] = 0x279D;
    t[158] = 0x279E;
    t[159] = 0x279F;
    t[160] = 0x27A0;
    t[161] = 0x27A1;
    t[162] = 0x27A2;
    t[163] = 0x27A3;
    t[164] = 0x27A4;
    t[165] = 0x27A5;
    t[166] = 0x27A6;
    t[167] = 0x27A7;
    t[168] = 0x27A8;
    t[169] = 0x27A9;
    t[170] = 0x27AA;
    t[171] = 0x27AB;
    t[172] = 0x27AC;
    t[173] = 0x27AD;
    t[174] = 0x27AE;
    t[175] = 0x27AF;
    t[176] = 0x27B1;
    t[177] = 0x27B2;
    t[178] = 0x27B3;
    t[179] = 0x27B4;
    t[180] = 0x27B5;
    t[181] = 0x27B6;
    t[182] = 0x27B7;
    t[183] = 0x27B8;
    t[184] = 0x27B9;
    t[185] = 0x27BA;
    t[186] = 0x27BB;
    t[187] = 0x27BC;
    t[188] = 0x27BD;
    t[189] = 0x27BE;
    t[190] = 0x279B;
    t[191] = 0x27BE;
    t[192] = 0x27B1;
    t[193] = 0x2794;
    t[194] = 0x2768;
    t[195] = 0x2769;
    t[196] = 0x276A;
    t[197] = 0x276B;
    t[198] = 0x276C;
    t[199] = 0x276D;
    t[200] = 0x276E;
    t[201] = 0x276F;
    t[202] = 0x2770;
    t[203] = 0x2771;
    t[204] = 0x2772;
    t[205] = 0x2773;
    t[206] = 0x2774;
    break :blk t;
};

fn parseUpperHex(s: []const u8) ?u32 {
    if (s.len == 0 or s.len > 6) return null;
    var val: u32 = 0;
    for (s) |c| {
        const d: u32 = switch (c) {
            '0'...'9' => c - '0',
            'A'...'F' => c - 'A' + 10,
            else => return null,
        };
        val = (val << 4) | d;
    }
    return val;
}

/// Convenience helper for ZapfDingbats "a1".."a206" lookup.
pub fn lookupZapfDingbats(name: []const u8) ?u21 {
    if (name.len < 2 or name.len > 4 or name[0] != 'a') return null;
    if (name[1] == '0') return null;
    var num: u16 = 0;
    for (name[1..]) |c| {
        if (c < '0' or c > '9') return null;
        num = num * 10 + (c - '0');
    }
    if (num >= zapf_a_table.len) return null;
    const cp = zapf_a_table[num];
    if (cp == 0) return null;
    return cp;
}

fn lookupAfiiCyrillic(comp: []const u8) ?u21 {
    if (comp.len != 9 or !std.mem.startsWith(u8, comp, "afii10")) return null;
    const d0 = comp[6];
    const d1 = comp[7];
    const d2 = comp[8];
    if (d0 < '0' or d0 > '9' or d1 < '0' or d1 > '9' or d2 < '0' or d2 > '9') return null;
    const n: u16 = 10000 + @as(u16, d0 - '0') * 100 + @as(u16, d1 - '0') * 10 + @as(u16, d2 - '0');
    if (n >= 10017 and n <= 10022) return @as(u21, 0x0410 + (n - 10017));
    if (n == 10023) return 0x0401;
    if (n >= 10024 and n <= 10049) return @as(u21, 0x0416 + (n - 10024));
    if (n == 10050) return 0x0490;
    if (n >= 10051 and n <= 10061) return @as(u21, 0x0402 + (n - 10051));
    if (n == 10062) return 0x040E;
    if (n >= 10065 and n <= 10070) return @as(u21, 0x0430 + (n - 10065));
    if (n == 10071) return 0x0451;
    if (n >= 10072 and n <= 10097) return @as(u21, 0x0436 + (n - 10072));
    if (n == 10098) return 0x0491;
    if (n >= 10099 and n <= 10109) return @as(u21, 0x0452 + (n - 10099));
    if (n == 10110) return 0x045E;
    if (n == 10145) return 0x040F;
    if (n == 10193) return 0x045F;
    return null;
}

fn appendComponent(out: *UnicodeMapping, comp: []const u8) bool {
    if (comp.len == 0) return false;

    // 1. Fast path: single ASCII letter A-Z / a-z.
    if (comp.len == 1) {
        const c = comp[0];
        if ((c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z')) {
            out.appendCodepoint(c);
            return true;
        }
    }

    // 2. Static packed AGL table.
    if (PackedAglTable.lookup(comp)) |cp| {
        out.appendCodepoint(cp);
        return true;
    }

    // 3. ZapfDingbats "a1".."a206".
    if (lookupZapfDingbats(comp)) |cp| {
        out.appendCodepoint(cp);
        return true;
    }

    // 3b. Cyrillic AGL names "afii10017".."afii10193".
    if (lookupAfiiCyrillic(comp)) |cp| {
        out.appendCodepoint(cp);
        return true;
    }

    // 4. Algorithmic "uniXXXX" / "uniXXXXYYYY" (multiples of 4 uppercase hex digits).
    if (comp.len >= 7 and std.mem.startsWith(u8, comp, "uni") and ((comp.len - 3) % 4 == 0)) {
        const hex = comp[3..];
        var i: usize = 0;
        var tmp_cps: [4]u21 = undefined;
        var count: usize = 0;
        while (i < hex.len) : (i += 4) {
            const v = parseUpperHex(hex[i .. i + 4]) orelse return false;
            if (v >= 0xD800 and v <= 0xDFFF) return false;
            if (count < tmp_cps.len) {
                tmp_cps[count] = @intCast(v);
                count += 1;
            }
        }
        for (tmp_cps[0..count]) |cp| {
            out.appendCodepoint(cp);
        }
        return count > 0;
    }

    // 5. Algorithmic "uXXXX".."uXXXXXX" (4 to 6 uppercase hex digits).
    if (comp.len >= 5 and comp.len <= 7 and comp[0] == 'u') {
        if (parseUpperHex(comp[1..])) |v| {
            if (v <= 0x10FFFF and !(v >= 0xD800 and v <= 0xDFFF)) {
                out.appendCodepoint(@intCast(v));
                return true;
            }
        }
        return false;
    }

    // 6. Algorithmic "GXX" single-byte hex glyph name (used by some PDF producers).
    if (comp.len == 3 and comp[0] == 'G') {
        if (parseUpperHex(comp[1..])) |v| {
            if (v >= 0x20 and v <= 0xFF) {
                out.appendCodepoint(@intCast(v));
                return true;
            }
        }
    }

    // 7. TeX CMEX/txex sized delimiter & operator suffixes (e.g. parenleftBig, summationdisplay).
    const tex_suffixes = [_][]const u8{ "Bigg", "bigg", "Big", "big", "display", "text" };
    for (tex_suffixes) |suf| {
        if (comp.len > suf.len + 1 and std.mem.endsWith(u8, comp, suf)) {
            const stem = comp[0 .. comp.len - suf.len];
            if (PackedAglTable.lookup(stem)) |cp| {
                out.appendCodepoint(cp);
                return true;
            }
        }
    }

    return false;
}

/// Resolve a PDF glyph name using the Adobe Glyph List (AGL) and algorithmic AGLFN rules:
/// - Suffix stripping after first '.' (e.g. "A.sc" -> "A")
/// - Underscore-separated ligature components (e.g. "f_i" -> "fi")
/// - Standard AGL glyph names (Latin, Greek, math, punctuation, ligatures)
/// - ZapfDingbats "a1".."a206"
/// - "uniXXXX" / "uniXXXXYYYY" BMP hex sequences
/// - "uXXXX".."uXXXXXX" full Unicode scalar values
/// - "GXX" single-byte hex glyph names
pub fn lookupGlyphName(name: []const u8) UnicodeMapping {
    if (name.len == 0 or name[0] == '.') return UnicodeMapping.empty();

    // Strip everything from the first '.' onward (AGL spec step 1).
    const base = if (std.mem.indexOfScalar(u8, name, '.')) |dot| name[0..dot] else name;
    if (base.len == 0) return UnicodeMapping.empty();

    // Split on '_' into ligature/combining components (AGL spec step 2).
    var out = UnicodeMapping.empty();
    var it = std.mem.splitScalar(u8, base, '_');
    while (it.next()) |comp| {
        if (!appendComponent(&out, comp)) {
            // If any component is invalid, check whether the whole base matched as-is (none do)
            // and drop only unresolvable components per AGL spec if prior components exist.
            if (out.isEmpty()) return UnicodeMapping.empty();
        }
    }
    return out;
}

test "agl resolves standard names, ligatures, suffixes, and algorithmic rules" {
    // Standard Latin & punctuation
    try std.testing.expectEqualStrings("A", lookupGlyphName("A").utf8Slice());
    try std.testing.expectEqualStrings("€", lookupGlyphName("Euro").utf8Slice());
    try std.testing.expectEqualStrings("—", lookupGlyphName("emdash").utf8Slice());
    try std.testing.expectEqualStrings("α", lookupGlyphName("alpha").utf8Slice());
    try std.testing.expectEqualStrings("≤", lookupGlyphName("lessequal").utf8Slice());

    // Standard AGL ligatures
    try std.testing.expectEqual(@as(?u21, 0xFB01), lookupGlyphName("fi").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0xFB02), lookupGlyphName("fl").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0xFB00), lookupGlyphName("ff").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0xFB03), lookupGlyphName("ffi").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0xFB04), lookupGlyphName("ffl").firstCodepoint());

    // Algorithmic AGLFN rules
    try std.testing.expectEqualStrings("あ", lookupGlyphName("uni3042").utf8Slice());
    try std.testing.expectEqualStrings("fi", lookupGlyphName("uni00660069").utf8Slice());
    try std.testing.expectEqual(@as(?u21, 0x2000B), lookupGlyphName("u2000B").firstCodepoint());
    try std.testing.expectEqualStrings("fi", lookupGlyphName("f_i").utf8Slice());
    try std.testing.expectEqualStrings("ffi", lookupGlyphName("f_f_i").utf8Slice());
    try std.testing.expectEqualStrings("A", lookupGlyphName("A.sc").utf8Slice());
    try std.testing.expectEqual(@as(?u21, 0xFB01), lookupGlyphName("fi.oldstyle").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0x2701), lookupGlyphName("a1").firstCodepoint());
    try std.testing.expectEqualStrings("A", lookupGlyphName("G41").utf8Slice());

    // Special / unmapped names
    try std.testing.expect(lookupGlyphName(".notdef").isEmpty());
    try std.testing.expect(lookupGlyphName("").isEmpty());
    try std.testing.expect(lookupGlyphName("uniD800").isEmpty());
    try std.testing.expect(lookupGlyphName("u110000").isEmpty());
}

test "agl resolves TeX, Computer Modern, and sized math delimiter glyph names" {
    try std.testing.expectEqual(@as(?u21, 0x2032), lookupGlyphName("prime").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0x2299), lookupGlyphName("circledot").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0x25E6), lookupGlyphName("openbullet").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0x27E8), lookupGlyphName("angbracketleft").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0x27E9), lookupGlyphName("angbracketright").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0x03F5), lookupGlyphName("epsilon1").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0x22C6), lookupGlyphName("star").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0x2273), lookupGlyphName("greaterorsimilar").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0x2272), lookupGlyphName("lessorsimilar").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0x2225), lookupGlyphName("bardbl").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0x2207), lookupGlyphName("nabla").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0x0338), lookupGlyphName("negationslash").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0x230A), lookupGlyphName("floorleft").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0x230B), lookupGlyphName("floorright").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0x2308), lookupGlyphName("ceilingleft").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0x2309), lookupGlyphName("ceilingright").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0x226A), lookupGlyphName("lessmuch").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0x226B), lookupGlyphName("greatermuch").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0x2113), lookupGlyphName("lscript").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0x2243), lookupGlyphName("similarequal").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0x2111), lookupGlyphName("Ifractur").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0x211C), lookupGlyphName("Rfractur").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0x22BA), lookupGlyphName("intercal").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0x22A4), lookupGlyphName("latticetop").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0x25B7), lookupGlyphName("triangleright").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0x2294), lookupGlyphName("unionsq").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0x03F1), lookupGlyphName("rho1").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0x03D6), lookupGlyphName("pi1").firstCodepoint());

    // Sized TeX CMEX/txex operators and delimiters
    try std.testing.expectEqual(@as(?u21, 0x2211), lookupGlyphName("summationtext").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0x2211), lookupGlyphName("summationdisplay").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0x222B), lookupGlyphName("integraldisplay").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0x220F), lookupGlyphName("productdisplay").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0x221A), lookupGlyphName("radicalBigg").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, '('), lookupGlyphName("parenleftBig").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, ')'), lookupGlyphName("parenrightbigg").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, '['), lookupGlyphName("bracketleftBigg").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, '{'), lookupGlyphName("braceleftbig").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0x27E8), lookupGlyphName("angbracketleftbig").firstCodepoint());
    // Must not falsely strip suffixes down to single ASCII letters
    try std.testing.expect(lookupGlyphName("abig").isEmpty());
}

test "agl resolves Cyrillic afii10017..afii10193 glyph names" {
    try std.testing.expectEqualStrings("А", lookupGlyphName("afii10017").utf8Slice());
    try std.testing.expectEqualStrings("Е", lookupGlyphName("afii10022").utf8Slice());
    try std.testing.expectEqualStrings("Ё", lookupGlyphName("afii10023").utf8Slice());
    try std.testing.expectEqualStrings("Ж", lookupGlyphName("afii10024").utf8Slice());
    try std.testing.expectEqualStrings("Я", lookupGlyphName("afii10049").utf8Slice());
    try std.testing.expectEqualStrings("а", lookupGlyphName("afii10065").utf8Slice());
    try std.testing.expectEqualStrings("ё", lookupGlyphName("afii10071").utf8Slice());
    try std.testing.expectEqualStrings("я", lookupGlyphName("afii10097").utf8Slice());
    try std.testing.expectEqualStrings("Џ", lookupGlyphName("afii10145").utf8Slice());
    try std.testing.expectEqualStrings("џ", lookupGlyphName("afii10193").utf8Slice());
    try std.testing.expect(lookupGlyphName("afii10999").isEmpty());
}

test "agl resolves Vietnamese composite glyph names" {
    try std.testing.expectEqualStrings("ấ", lookupGlyphName("acircumflexacute").utf8Slice());
    try std.testing.expectEqualStrings("ậ", lookupGlyphName("acircumflexdotbelow").utf8Slice());
    try std.testing.expectEqualStrings("ộ", lookupGlyphName("ocircumflexdotbelow").utf8Slice());
    try std.testing.expectEqualStrings("ủ", lookupGlyphName("uhookabove").utf8Slice());
    try std.testing.expectEqualStrings("Ở", lookupGlyphName("Ohornhookabove").utf8Slice());
    try std.testing.expectEqualStrings("ự", lookupGlyphName("uhorndotbelow").utf8Slice());
}

test "agl resolves AMS/CM GeoTopo glyph names and capitalized Bullet" {
    try std.testing.expectEqual(@as(?u21, 0x2221), lookupGlyphName("measuredangle").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0x2204), lookupGlyphName("notexistential").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0x2226), lookupGlyphName("notparallel").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0x25A0), lookupGlyphName("squaresolid").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0x228A), lookupGlyphName("subsetnoteql").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0x228B), lookupGlyphName("supsetnoteql").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0x02DC), lookupGlyphName("tildewider").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0x25B3), lookupGlyphName("triangle").firstCodepoint());
    try std.testing.expectEqual(@as(?u21, 0x2022), lookupGlyphName("Bullet").firstCodepoint());
}
