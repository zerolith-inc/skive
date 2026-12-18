const std = @import("std");

pub const types = @import("types.zig");
pub const lexer = @import("lexer.zig");
pub const parser = @import("parser.zig");
pub const xref = @import("xref.zig");
pub const objstm = @import("objstm.zig");
pub const document = @import("document.zig");

// Convenience re-exports of core public types & entry points.
pub const ObjNum = types.ObjNum;
pub const GenNum = types.GenNum;
pub const PageIndex = types.PageIndex;
pub const ObjRef = types.ObjRef;
pub const Version = types.Version;
pub const NameId = types.NameId;
pub const NameTable = types.NameTable;
pub const BlockCache = types.BlockCache;
pub const ByteView = types.ByteView;
pub const ByteSource = types.ByteSource;
pub const BudgetAllocator = types.BudgetAllocator;
pub const XRefEntry = types.XRefEntry;
pub const PdfString = types.PdfString;
pub const DictEntry = types.DictEntry;
pub const DictView = types.DictView;
pub const StreamRef = types.StreamRef;
pub const Value = types.Value;
pub const GroundedSpan = types.GroundedSpan;
pub const PageTriage = types.PageTriage;
pub const PageMeta = types.PageMeta;
pub const StreamDecoder = types.StreamDecoder;
pub const Decryptor = types.Decryptor;
pub const VisitedSet = types.VisitedSet;
pub const ObjStmEntry = types.ObjStmEntry;
pub const CachedObjStm = types.CachedObjStm;
pub const ObjStmCache = types.ObjStmCache;
pub const PageScratch = types.PageScratch;

pub const Lexer = lexer.Lexer;
pub const Token = lexer.Token;
pub const ParseContext = parser.ParseContext;
pub const LengthResolver = parser.LengthResolver;
pub const HeaderInfo = xref.HeaderInfo;
pub const XRefOptions = xref.XRefOptions;
pub const XRefResult = xref.XRefResult;
pub const OpenOptions = document.OpenOptions;
pub const Document = document.Document;

pub const parseHeader = xref.parseHeader;
pub const findStartXRef = xref.findStartXRef;
pub const loadXRef = xref.loadXRef;
pub const cloneValue = types.cloneValue;
pub const normalizeRotate = types.normalizeRotate;
pub const resolveFilterDict = types.resolveFilterDict;
pub const parsePdfFloat = lexer.parsePdfFloat;

comptime {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(types);
    std.testing.refAllDecls(lexer);
    std.testing.refAllDecls(parser);
    std.testing.refAllDecls(xref);
    std.testing.refAllDecls(objstm);
    std.testing.refAllDecls(document);
}
