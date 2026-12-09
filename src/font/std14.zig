const std = @import("std");
const encoding = @import("encoding.zig");

pub const Standard14Font = enum(u8) {
    courier,
    courier_bold,
    courier_oblique,
    courier_bold_oblique,
    helvetica,
    helvetica_bold,
    helvetica_oblique,
    helvetica_bold_oblique,
    times_roman,
    times_bold,
    times_italic,
    times_bold_italic,
    symbol,
    zapf_dingbats,

    /// Resolve a PDF `/BaseFont` name (stripping optional 6-letter `ABCDEF+` subset prefix)
    /// to one of the 14 standard PDF fonts, including common Windows/PS aliases.
    pub fn fromFontName(raw_name: []const u8) ?Standard14Font {
        var name = raw_name;
        if (name.len > 7 and name[6] == '+') {
            var is_subset = true;
            for (name[0..6]) |c| {
                if (c < 'A' or c > 'Z') {
                    is_subset = false;
                    break;
                }
            }
            if (is_subset) name = name[7..];
        }

        // Canonical 14 PDF font names
        if (std.mem.eql(u8, name, "Courier")) return .courier;
        if (std.mem.eql(u8, name, "Courier-Bold")) return .courier_bold;
        if (std.mem.eql(u8, name, "Courier-Oblique")) return .courier_oblique;
        if (std.mem.eql(u8, name, "Courier-BoldOblique")) return .courier_bold_oblique;
        if (std.mem.eql(u8, name, "Helvetica")) return .helvetica;
        if (std.mem.eql(u8, name, "Helvetica-Bold")) return .helvetica_bold;
        if (std.mem.eql(u8, name, "Helvetica-Oblique")) return .helvetica_oblique;
        if (std.mem.eql(u8, name, "Helvetica-BoldOblique")) return .helvetica_bold_oblique;
        if (std.mem.eql(u8, name, "Times-Roman")) return .times_roman;
        if (std.mem.eql(u8, name, "Times-Bold")) return .times_bold;
        if (std.mem.eql(u8, name, "Times-Italic")) return .times_italic;
        if (std.mem.eql(u8, name, "Times-BoldItalic")) return .times_bold_italic;
        if (std.mem.eql(u8, name, "Symbol")) return .symbol;
        if (std.mem.eql(u8, name, "ZapfDingbats")) return .zapf_dingbats;

        // Common PostScript / Windows aliases
        if (std.mem.eql(u8, name, "CourierNew") or std.mem.eql(u8, name, "CourierNewPSMT")) return .courier;
        if (std.mem.eql(u8, name, "CourierNew,Bold") or std.mem.eql(u8, name, "CourierNew-Bold") or std.mem.eql(u8, name, "CourierNewPS-BoldMT")) return .courier_bold;
        if (std.mem.eql(u8, name, "CourierNew,Italic") or std.mem.eql(u8, name, "CourierNew-Italic") or std.mem.eql(u8, name, "CourierNewPS-ItalicMT")) return .courier_oblique;
        if (std.mem.eql(u8, name, "CourierNew,BoldItalic") or std.mem.eql(u8, name, "CourierNewPS-BoldItalicMT")) return .courier_bold_oblique;

        if (std.mem.eql(u8, name, "Arial") or std.mem.eql(u8, name, "ArialMT")) return .helvetica;
        if (std.mem.eql(u8, name, "Arial,Bold") or std.mem.eql(u8, name, "Arial-Bold") or std.mem.eql(u8, name, "Arial-BoldMT")) return .helvetica_bold;
        if (std.mem.eql(u8, name, "Arial,Italic") or std.mem.eql(u8, name, "Arial-Italic") or std.mem.eql(u8, name, "Arial-ItalicMT")) return .helvetica_oblique;
        if (std.mem.eql(u8, name, "Arial,BoldItalic") or std.mem.eql(u8, name, "Arial-BoldItalicMT")) return .helvetica_bold_oblique;

        if (std.mem.eql(u8, name, "TimesNewRoman") or std.mem.eql(u8, name, "TimesNewRomanPSMT") or std.mem.eql(u8, name, "Times")) return .times_roman;
        if (std.mem.eql(u8, name, "TimesNewRoman,Bold") or std.mem.eql(u8, name, "TimesNewRoman-Bold") or std.mem.eql(u8, name, "TimesNewRomanPS-BoldMT")) return .times_bold;
        if (std.mem.eql(u8, name, "TimesNewRoman,Italic") or std.mem.eql(u8, name, "TimesNewRoman-Italic") or std.mem.eql(u8, name, "TimesNewRomanPS-ItalicMT")) return .times_italic;
        if (std.mem.eql(u8, name, "TimesNewRoman,BoldItalic") or std.mem.eql(u8, name, "TimesNewRomanPS-BoldItalicMT")) return .times_bold_italic;

        if (std.mem.eql(u8, name, "SymbolMT")) return .symbol;
        return null;
    }

    pub fn defaultEncoding(self: Standard14Font) encoding.BaseEncoding {
        return switch (self) {
            .symbol => .symbol,
            .zapf_dingbats => .zapf_dingbats,
            else => .standard,
        };
    }

    pub fn spaceWidth1000(self: Standard14Font) f32 {
        return switch (self) {
            .courier, .courier_bold, .courier_oblique, .courier_bold_oblique => 600.0,
            .helvetica, .helvetica_bold, .helvetica_oblique, .helvetica_bold_oblique => 278.0,
            .times_roman, .times_bold, .times_italic, .times_bold_italic => 250.0,
            .symbol => 250.0,
            .zapf_dingbats => 278.0,
        };
    }

    /// Width in 1/1000 em for a single-byte WinAnsi (Latin), Symbol, or ZapfDingbats code.
    pub fn width1000(self: Standard14Font, code: u8) f32 {
        if (self == .courier or self == .courier_bold or self == .courier_oblique or self == .courier_bold_oblique) {
            return 600.0;
        }
        if (code < 0x20) return self.spaceWidth1000();
        const idx = code - 0x20;
        const w: u16 = switch (self) {
            .helvetica, .helvetica_oblique => helvetica_widths[idx],
            .helvetica_bold, .helvetica_bold_oblique => helvetica_bold_widths[idx],
            .times_roman => times_roman_widths[idx],
            .times_bold => times_bold_widths[idx],
            .times_italic => times_italic_widths[idx],
            .times_bold_italic => times_bold_italic_widths[idx],
            .symbol => symbol_widths[idx],
            .zapf_dingbats => zapf_widths[idx],
            else => 600,
        };
        return @floatFromInt(if (w == 0) 278 else w);
    }
};

// Adobe AFM Standard 14 widths for codes 0x20..0xFF (WinAnsi order for Latin fonts).
const helvetica_widths = [224]u16{
    // 0x20..0x2F
    278,  278, 355, 556, 556, 889,  667,  191,  333, 333,  389, 584, 278,  333, 278, 278,
    // 0x30..0x3F
    556,  556, 556, 556, 556, 556,  556,  556,  556, 556,  278, 278, 584,  584, 584, 556,
    // 0x40..0x4F
    1015, 667, 667, 722, 722, 667,  611,  778,  722, 278,  500, 667, 556,  833, 722, 778,
    // 0x50..0x5F
    667,  778, 722, 667, 611, 722,  667,  944,  667, 667,  611, 278, 278,  278, 469, 556,
    // 0x60..0x6F
    333,  556, 556, 500, 556, 556,  278,  556,  556, 222,  222, 500, 222,  833, 556, 556,
    // 0x70..0x7F
    556,  556, 333, 500, 278, 556,  500,  722,  500, 500,  500, 334, 260,  334, 584, 350,
    // 0x80..0x8F
    556,  350, 222, 556, 333, 1000, 556,  556,  333, 1000, 667, 333, 1000, 350, 611, 350,
    // 0x90..0x9F
    350,  222, 222, 333, 333, 350,  556,  1000, 333, 1000, 500, 333, 944,  350, 500, 667,
    // 0xA0..0xAF
    278,  333, 556, 556, 556, 556,  260,  556,  333, 737,  370, 556, 584,  333, 737, 333,
    // 0xB0..0xBF
    400,  584, 333, 333, 333, 556,  537,  278,  333, 333,  365, 556, 834,  834, 834, 611,
    // 0xC0..0xCF
    667,  667, 667, 667, 667, 667,  1000, 722,  667, 667,  667, 667, 278,  278, 278, 278,
    // 0xD0..0xDF
    722,  722, 778, 778, 778, 778,  778,  584,  778, 722,  722, 722, 722,  667, 667, 611,
    // 0xE0..0xEF
    556,  556, 556, 556, 556, 556,  889,  500,  556, 556,  556, 556, 278,  278, 278, 278,
    // 0xF0..0xFF
    556,  556, 556, 556, 556, 556,  556,  584,  611, 556,  556, 556, 556,  500, 556, 500,
};

const helvetica_bold_widths = [224]u16{
    // 0x20..0x2F
    278, 333, 474, 556, 556, 889,  722,  238,  333, 333,  389, 584, 278,  333, 278, 278,
    // 0x30..0x3F
    556, 556, 556, 556, 556, 556,  556,  556,  556, 556,  333, 333, 584,  584, 584, 611,
    // 0x40..0x4F
    975, 722, 722, 722, 722, 667,  611,  778,  722, 278,  556, 722, 611,  833, 722, 778,
    // 0x50..0x5F
    667, 778, 722, 667, 611, 722,  667,  944,  667, 667,  611, 333, 278,  333, 584, 556,
    // 0x60..0x6F
    333, 556, 611, 556, 611, 556,  333,  611,  611, 278,  278, 556, 278,  889, 611, 611,
    // 0x70..0x7F
    611, 611, 389, 556, 333, 611,  556,  778,  556, 556,  500, 389, 280,  389, 584, 350,
    // 0x80..0x8F
    556, 350, 278, 556, 500, 1000, 556,  556,  333, 1000, 667, 333, 1000, 350, 611, 350,
    // 0x90..0x9F
    350, 278, 278, 500, 500, 350,  556,  1000, 333, 1000, 556, 333, 944,  350, 500, 667,
    // 0xA0..0xAF
    278, 333, 556, 556, 556, 556,  280,  556,  333, 737,  370, 556, 584,  333, 737, 333,
    // 0xB0..0xBF
    400, 584, 333, 333, 333, 611,  556,  278,  333, 333,  365, 556, 834,  834, 834, 611,
    // 0xC0..0xCF
    722, 722, 722, 722, 722, 722,  1000, 722,  667, 667,  667, 667, 278,  278, 278, 278,
    // 0xD0..0xDF
    722, 722, 778, 778, 778, 778,  778,  584,  778, 722,  722, 722, 722,  667, 667, 611,
    // 0xE0..0xEF
    556, 556, 556, 556, 556, 556,  889,  556,  556, 556,  556, 556, 278,  278, 278, 278,
    // 0xF0..0xFF
    611, 611, 611, 611, 611, 611,  611,  584,  611, 611,  611, 611, 611,  556, 611, 556,
};

const times_roman_widths = [224]u16{
    // 0x20..0x2F
    250, 333, 408, 500, 500, 833,  778, 180,  333, 333,  500, 564, 250, 333, 250, 278,
    // 0x30..0x3F
    500, 500, 500, 500, 500, 500,  500, 500,  500, 500,  278, 278, 564, 564, 564, 444,
    // 0x40..0x4F
    921, 722, 667, 667, 722, 611,  556, 722,  722, 333,  389, 722, 611, 889, 722, 722,
    // 0x50..0x5F
    556, 722, 667, 556, 611, 722,  722, 944,  722, 722,  611, 333, 278, 333, 469, 500,
    // 0x60..0x6F
    333, 444, 500, 444, 500, 444,  333, 500,  500, 278,  278, 500, 278, 778, 500, 500,
    // 0x70..0x7F
    500, 500, 333, 389, 278, 500,  500, 722,  500, 500,  444, 480, 200, 480, 541, 350,
    // 0x80..0x8F
    500, 350, 333, 500, 444, 1000, 500, 500,  333, 1000, 556, 333, 889, 350, 611, 350,
    // 0x90..0x9F
    350, 333, 333, 444, 444, 350,  500, 1000, 333, 980,  389, 333, 722, 350, 444, 722,
    // 0xA0..0xAF
    250, 333, 500, 500, 500, 500,  200, 500,  333, 760,  276, 500, 564, 333, 760, 333,
    // 0xB0..0xBF
    400, 564, 300, 300, 333, 500,  453, 250,  333, 300,  310, 500, 750, 750, 750, 444,
    // 0xC0..0xCF
    722, 722, 722, 722, 722, 722,  889, 667,  611, 611,  611, 611, 333, 333, 333, 333,
    // 0xD0..0xDF
    722, 722, 722, 722, 722, 722,  722, 564,  722, 722,  722, 722, 722, 722, 556, 500,
    // 0xE0..0xEF
    444, 444, 444, 444, 444, 444,  667, 444,  444, 444,  444, 444, 278, 278, 278, 278,
    // 0xF0..0xFF
    500, 500, 500, 500, 500, 500,  500, 564,  500, 500,  500, 500, 500, 500, 500, 500,
};

const times_bold_widths = [224]u16{
    // 0x20..0x2F
    250, 333, 555, 500, 500, 1000, 833,  278,  333, 333,  500, 570, 250,  333, 250, 278,
    // 0x30..0x3F
    500, 500, 500, 500, 500, 500,  500,  500,  500, 500,  333, 333, 570,  570, 570, 500,
    // 0x40..0x4F
    930, 722, 667, 722, 722, 667,  611,  778,  778, 389,  500, 778, 667,  944, 722, 778,
    // 0x50..0x5F
    611, 778, 722, 556, 667, 722,  722,  1000, 722, 722,  667, 333, 278,  333, 581, 500,
    // 0x60..0x6F
    333, 500, 556, 444, 556, 444,  333,  500,  556, 278,  333, 556, 278,  833, 556, 500,
    // 0x70..0x7F
    556, 556, 444, 389, 333, 556,  500,  722,  500, 500,  444, 394, 220,  394, 520, 350,
    // 0x80..0x8F
    500, 350, 333, 500, 500, 1000, 500,  500,  333, 1000, 556, 333, 1000, 350, 667, 350,
    // 0x90..0x9F
    350, 333, 333, 500, 500, 350,  500,  1000, 333, 1000, 389, 333, 722,  350, 444, 722,
    // 0xA0..0xAF
    250, 333, 500, 500, 500, 500,  220,  500,  333, 747,  300, 500, 570,  333, 747, 333,
    // 0xB0..0xBF
    400, 570, 300, 300, 333, 556,  540,  250,  333, 300,  330, 500, 750,  750, 750, 500,
    // 0xC0..0xCF
    722, 722, 722, 722, 722, 722,  1000, 722,  667, 667,  667, 667, 389,  389, 389, 389,
    // 0xD0..0xDF
    722, 722, 778, 778, 778, 778,  778,  570,  778, 722,  722, 722, 722,  722, 611, 556,
    // 0xE0..0xEF
    500, 500, 500, 500, 500, 500,  722,  444,  444, 444,  444, 444, 278,  278, 278, 278,
    // 0xF0..0xFF
    500, 556, 500, 500, 500, 500,  500,  570,  500, 556,  556, 556, 556,  500, 556, 500,
};

const times_italic_widths = [224]u16{
    // 0x20..0x2F
    250, 333, 420, 500, 500, 833, 778, 214, 333, 333,  500, 675, 250, 333, 250, 278,
    // 0x30..0x3F
    500, 500, 500, 500, 500, 500, 500, 500, 500, 500,  333, 333, 675, 675, 675, 500,
    // 0x40..0x4F
    920, 611, 611, 667, 722, 611, 611, 722, 722, 333,  444, 667, 556, 833, 667, 722,
    // 0x50..0x5F
    611, 722, 611, 500, 556, 722, 611, 833, 611, 556,  556, 389, 278, 389, 422, 500,
    // 0x60..0x6F
    333, 500, 500, 444, 500, 444, 278, 500, 500, 278,  278, 444, 278, 722, 500, 500,
    // 0x70..0x7F
    500, 500, 389, 389, 278, 500, 444, 667, 444, 444,  389, 400, 275, 400, 541, 350,
    // 0x80..0x8F
    500, 350, 333, 500, 556, 889, 500, 500, 333, 1000, 500, 333, 944, 350, 556, 350,
    // 0x90..0x9F
    350, 333, 333, 556, 556, 350, 500, 889, 333, 980,  389, 333, 667, 350, 389, 556,
    // 0xA0..0xAF
    250, 389, 500, 500, 500, 500, 275, 500, 333, 760,  276, 500, 675, 333, 760, 333,
    // 0xB0..0xBF
    400, 675, 300, 300, 333, 500, 523, 250, 333, 300,  310, 500, 750, 750, 750, 500,
    // 0xC0..0xCF
    611, 611, 611, 611, 611, 611, 889, 667, 611, 611,  611, 611, 333, 333, 333, 333,
    // 0xD0..0xDF
    722, 667, 722, 722, 722, 722, 722, 675, 722, 722,  722, 722, 722, 556, 611, 500,
    // 0xE0..0xEF
    500, 500, 500, 500, 500, 500, 667, 444, 444, 444,  444, 444, 278, 278, 278, 278,
    // 0xF0..0xFF
    500, 500, 500, 500, 500, 500, 500, 675, 500, 500,  500, 500, 500, 444, 500, 444,
};

const times_bold_italic_widths = [224]u16{
    // 0x20..0x2F
    250, 389, 555, 500, 500, 833,  778, 278,  333, 333,  500, 570, 250, 333, 250, 278,
    // 0x30..0x3F
    500, 500, 500, 500, 500, 500,  500, 500,  500, 500,  333, 333, 570, 570, 570, 500,
    // 0x40..0x4F
    832, 667, 667, 667, 722, 667,  667, 722,  778, 389,  500, 667, 611, 889, 722, 722,
    // 0x50..0x5F
    611, 722, 667, 556, 611, 722,  667, 889,  667, 611,  611, 333, 278, 333, 570, 500,
    // 0x60..0x6F
    333, 500, 500, 444, 500, 444,  333, 500,  556, 278,  278, 500, 278, 778, 556, 500,
    // 0x70..0x7F
    500, 500, 389, 389, 278, 556,  444, 667,  500, 444,  389, 348, 220, 348, 570, 350,
    // 0x80..0x8F
    500, 350, 333, 500, 500, 1000, 500, 500,  333, 1000, 556, 333, 944, 350, 611, 350,
    // 0x90..0x9F
    350, 333, 333, 500, 500, 350,  500, 1000, 333, 1000, 389, 333, 722, 350, 389, 611,
    // 0xA0..0xAF
    250, 389, 500, 500, 500, 500,  220, 500,  333, 747,  266, 500, 606, 333, 747, 333,
    // 0xB0..0xBF
    400, 570, 300, 300, 333, 576,  500, 250,  333, 300,  300, 500, 750, 750, 750, 500,
    // 0xC0..0xCF
    667, 667, 667, 667, 667, 667,  944, 667,  667, 667,  667, 667, 389, 389, 389, 389,
    // 0xD0..0xDF
    722, 722, 722, 722, 722, 722,  722, 570,  722, 722,  722, 722, 722, 611, 611, 500,
    // 0xE0..0xEF
    500, 500, 500, 500, 500, 500,  722, 444,  444, 444,  444, 444, 278, 278, 278, 278,
    // 0xF0..0xFF
    500, 556, 500, 500, 500, 500,  500, 570,  500, 556,  556, 556, 556, 444, 500, 444,
};

const symbol_widths = [224]u16{
    // 0x20..0x2F
    250, 333, 713, 500, 549, 833, 778, 439, 333, 333, 500, 549,  250,  549, 250,  278,
    // 0x30..0x3F
    500, 500, 500, 500, 500, 500, 500, 500, 500, 500, 278, 278,  549,  549, 549,  444,
    // 0x40..0x4F
    549, 722, 667, 722, 612, 611, 763, 603, 722, 333, 631, 722,  686,  889, 722,  722,
    // 0x50..0x5F
    768, 741, 556, 592, 611, 690, 439, 768, 645, 795, 611, 333,  863,  333, 658,  500,
    // 0x60..0x6F
    500, 631, 549, 549, 494, 439, 521, 411, 603, 329, 603, 549,  549,  576, 521,  549,
    // 0x70..0x7F
    549, 521, 549, 603, 439, 576, 713, 686, 493, 686, 494, 480,  200,  480, 549,  0,
    // 0x80..0x9F
    0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,    0,    0,   0,    0,
    0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,    0,    0,   0,    0,
    // 0xA0..0xAF
    750, 620, 247, 549, 167, 713, 500, 753, 753, 753, 753, 1042, 987,  603, 987,  603,
    // 0xB0..0xBF
    400, 549, 411, 549, 549, 713, 494, 460, 549, 549, 549, 549,  1000, 603, 1000, 658,
    // 0xC0..0xCF
    823, 686, 795, 987, 768, 768, 823, 768, 768, 713, 713, 713,  713,  713, 713,  713,
    // 0xD0..0xDF
    768, 713, 790, 790, 890, 823, 549, 250, 713, 603, 603, 1042, 987,  603, 987,  603,
    // 0xE0..0xEF
    494, 329, 790, 790, 786, 713, 384, 384, 384, 384, 384, 384,  494,  494, 494,  494,
    // 0xF0..0xFF
    0,   329, 274, 686, 686, 686, 384, 384, 384, 384, 384, 384,  494,  494, 494,  0,
};

const zapf_widths = [224]u16{
    // 0x20..0x2F
    278, 974, 961, 974, 980, 719, 789,  790, 791, 690, 960, 939, 549, 855, 911, 933,
    // 0x30..0x3F
    911, 945, 974, 755, 846, 762, 761,  571, 677, 763, 760, 759, 754, 494, 552, 537,
    // 0x40..0x4F
    577, 692, 786, 788, 788, 790, 793,  794, 816, 823, 789, 841, 823, 833, 816, 831,
    // 0x50..0x5F
    923, 744, 723, 749, 790, 792, 695,  776, 768, 792, 759, 707, 708, 682, 701, 826,
    // 0x60..0x6F
    815, 789, 789, 707, 687, 696, 689,  786, 787, 713, 791, 785, 791, 873, 761, 762,
    // 0x70..0x7F
    762, 759, 759, 892, 892, 788, 784,  438, 138, 277, 415, 392, 392, 668, 668, 0,
    // 0x80..0x8F
    390, 390, 317, 317, 276, 276, 509,  509, 410, 410, 234, 234, 334, 334, 0,   0,
    // 0x90..0x9F
    0,   0,   0,   0,   0,   0,   0,    0,   0,   0,   0,   0,   0,   0,   0,   0,
    // 0xA0..0xAF
    0,   732, 544, 544, 910, 667, 760,  760, 776, 595, 694, 626, 788, 788, 788, 788,
    // 0xB0..0xBF
    788, 788, 788, 788, 788, 788, 788,  788, 788, 788, 788, 788, 788, 788, 788, 788,
    // 0xC0..0xCF
    788, 788, 788, 788, 788, 788, 788,  788, 788, 788, 788, 788, 788, 788, 788, 788,
    // 0xD0..0xDF
    788, 788, 788, 788, 894, 838, 1016, 458, 748, 924, 748, 918, 927, 928, 928, 834,
    // 0xE0..0xEF
    873, 828, 924, 924, 917, 930, 931,  463, 883, 836, 836, 867, 867, 696, 696, 874,
    // 0xF0..0xFF
    0,   874, 760, 946, 771, 865, 771,  888, 967, 888, 831, 873, 927, 970, 918, 0,
};

test "Standard14Font resolves canonical names, subset prefixes, aliases, and widths" {
    try std.testing.expectEqual(@as(?Standard14Font, .helvetica), Standard14Font.fromFontName("Helvetica"));
    try std.testing.expectEqual(@as(?Standard14Font, .helvetica_bold), Standard14Font.fromFontName("ABCDEF+Helvetica-Bold"));
    try std.testing.expectEqual(@as(?Standard14Font, .helvetica), Standard14Font.fromFontName("Arial"));
    try std.testing.expectEqual(@as(?Standard14Font, .times_roman), Standard14Font.fromFontName("Times-Roman"));
    try std.testing.expectEqual(@as(?Standard14Font, .times_bold), Standard14Font.fromFontName("TimesNewRoman,Bold"));
    try std.testing.expectEqual(@as(?Standard14Font, .courier), Standard14Font.fromFontName("Courier"));
    try std.testing.expectEqual(@as(?Standard14Font, .symbol), Standard14Font.fromFontName("Symbol"));
    try std.testing.expectEqual(@as(?Standard14Font, .zapf_dingbats), Standard14Font.fromFontName("ZapfDingbats"));

    // Courier monospaced 600
    try std.testing.expectApproxEqAbs(@as(f32, 600.0), Standard14Font.courier.width1000('A'), 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 600.0), Standard14Font.courier.width1000('i'), 0.01);
    // Helvetica AFM widths: space=278, A=667, i=222, W=944
    try std.testing.expectApproxEqAbs(@as(f32, 278.0), Standard14Font.helvetica.width1000(' '), 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 667.0), Standard14Font.helvetica.width1000('A'), 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 222.0), Standard14Font.helvetica.width1000('i'), 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 944.0), Standard14Font.helvetica.width1000('W'), 0.01);
    // Times-Roman AFM widths: space=250, A=722, i=278, W=944
    try std.testing.expectApproxEqAbs(@as(f32, 250.0), Standard14Font.times_roman.width1000(' '), 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 722.0), Standard14Font.times_roman.width1000('A'), 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 278.0), Standard14Font.times_roman.width1000('i'), 0.01);
}
