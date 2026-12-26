//! Small regex engine for search and QuickSelect rules. Works on Unicode code points.
//! Runs all alternatives in lockstep, so a pattern can never cause exponential backtracking.
//!
//! Syntax: literals, `.`, `[a-z]`, `[^...]`, `\d \D \w \W \s \S`, `^`, `$`, `(...)`, `(?:...)`, `|`,
//! `* + ? {n} {n,} {n,m}` (add `?` for the shortest match). Case folding covers Latin, Greek and Cyrillic.
const std = @import("std");

pub const Error = error{ InvalidRegex, RegexTooLarge };

pub const Regex = struct {
    /// Classes point into the pattern, so it must outlive the program.
    prog: [max_prog]Inst = undefined,
    len: usize = 0,
    case_sensitive: bool,
    /// Leading bytes that can begin a match. Non-ASCII bytes are always allowed.
    first: [128]bool = @splat(false),

    pub const max_prog = 512;
    const max_depth = 64;
    const max_repeat = 256;

    const Inst = union(enum) {
        char: u21,
        any,
        class: struct { body: []const u8, negated: bool },
        shorthand: u8,
        /// Relative targets, the preferred one first.
        split: [2]i32,
        jmp: i32,
        start,
        end,
        match,
    };

    pub fn compile(pattern: []const u8, case_sensitive: bool) Error!Regex {
        if (!std.unicode.utf8ValidateSlice(pattern)) return error.InvalidRegex;
        var re: Regex = .{ .case_sensitive = case_sensitive };
        var c: Compiler = .{ .re = &re, .pat = pattern };
        try c.alternation(0);
        if (c.i != pattern.len) return error.InvalidRegex;
        try c.emit(.match);
        re.findFirst();
        return re;
    }

    /// End of the match that begins exactly at `pos`, null if there is none.
    pub fn matchAt(re: *const Regex, text: []const u8, pos: usize) ?usize {
        if (pos > text.len) return null;
        if (pos < text.len) {
            const b = text[pos];
            if (b < 128) {
                if (!re.first[b]) return null;
            } else if (b & 0xc0 == 0x80) return null; // Inside a code point.
        }
        var lists: [2]List = .{ .{}, .{} };
        var cur: usize = 0;
        var best: ?usize = null;
        var at = pos;
        re.add(&lists[0], 0, at, text.len);
        while (lists[cur].len > 0) {
            var cp: ?u21 = null;
            var next_at = at;
            if (at < text.len) {
                const d = decode(text, at);
                cp = d.cp;
                next_at = at + d.len;
            }
            const next = &lists[1 - cur];
            next.reset();
            for (lists[cur].pcs[0..lists[cur].len]) |pc| {
                const inst = re.prog[pc];
                if (inst == .match) {
                    best = at;
                    break; // The remaining threads have a lower priority.
                }
                if (cp) |ch| if (re.accepts(inst, ch)) re.add(next, pc + 1, next_at, text.len);
            }
            if (cp == null) break;
            cur = 1 - cur;
            at = next_at;
        }
        return best;
    }

    /// Whether a match begins anywhere in `text`. One pass over the text, so lines without
    /// a match are rejected cheaply even for patterns such as `.*x`.
    pub fn contains(re: *const Regex, text: []const u8) bool {
        var lists: [2]List = .{ .{}, .{} };
        var cur: usize = 0;
        var at: usize = 0;
        while (true) {
            const list = &lists[cur];
            if (at == text.len or text[at] >= 128 or re.first[text[at]]) re.add(list, 0, at, text.len);
            for (list.pcs[0..list.len]) |pc| if (re.prog[pc] == .match) return true;
            if (at == text.len) return false;
            const d = decode(text, at);
            at += d.len;
            if (list.len == 0) continue;
            const next = &lists[1 - cur];
            next.reset();
            for (list.pcs[0..list.len]) |pc| {
                if (re.accepts(re.prog[pc], d.cp)) re.add(next, pc + 1, at, text.len);
            }
            // Clear the visited marks of the list that is filled next.
            list.reset();
            cur = 1 - cur;
        }
    }

    const List = struct {
        pcs: [max_prog]u16 = undefined,
        len: usize = 0,
        seen: std.StaticBitSet(max_prog) = .empty,

        fn reset(l: *List) void {
            l.len = 0;
            l.seen = .empty;
        }
    };

    /// Follows jumps and assertions, appending the instructions that consume input.
    fn add(re: *const Regex, l: *List, pc: usize, at: usize, text_len: usize) void {
        if (l.seen.isSet(pc)) return;
        l.seen.set(pc);
        switch (re.prog[pc]) {
            .jmp => |d| re.add(l, target(pc, d), at, text_len),
            .split => |s| {
                re.add(l, target(pc, s[0]), at, text_len);
                re.add(l, target(pc, s[1]), at, text_len);
            },
            .start => if (at == 0) re.add(l, pc + 1, at, text_len),
            .end => if (at == text_len) re.add(l, pc + 1, at, text_len),
            else => {
                l.pcs[l.len] = @intCast(pc);
                l.len += 1;
            },
        }
    }

    fn target(pc: usize, delta: i32) usize {
        return @intCast(@as(i64, @intCast(pc)) + delta);
    }

    fn findFirst(re: *Regex) void {
        var seen: std.StaticBitSet(max_prog) = .empty;
        re.visitFirst(&seen, 0);
    }

    fn visitFirst(re: *Regex, seen: *std.StaticBitSet(max_prog), pc: usize) void {
        if (seen.isSet(pc)) return;
        seen.set(pc);
        const inst = re.prog[pc];
        switch (inst) {
            .jmp => |d| re.visitFirst(seen, target(pc, d)),
            .split => |s| {
                re.visitFirst(seen, target(pc, s[0]));
                re.visitFirst(seen, target(pc, s[1]));
            },
            .start, .end => re.visitFirst(seen, pc + 1),
            .match => re.first = @splat(true), // Can match the empty string.
            else => for (&re.first, 0..) |*f, b| {
                if (re.accepts(inst, @intCast(b))) f.* = true;
            },
        }
    }

    fn accepts(re: *const Regex, inst: Inst, cp: u21) bool {
        return switch (inst) {
            .char => |want| cp == want or (!re.case_sensitive and lower(cp) == lower(want)),
            .any => true,
            .shorthand => |k| shorthand(k, cp),
            .class => |cl| (inClass(cl.body, cp) or
                (!re.case_sensitive and (inClass(cl.body, lower(cp)) or inClass(cl.body, upper(cp))))) != cl.negated,
            else => false,
        };
    }
};

const Compiler = struct {
    re: *Regex,
    pat: []const u8,
    i: usize = 0,

    fn peek(c: *const Compiler) ?u8 {
        return if (c.i < c.pat.len) c.pat[c.i] else null;
    }

    fn emit(c: *Compiler, inst: Regex.Inst) Error!void {
        if (c.re.len == Regex.max_prog) return error.RegexTooLarge;
        c.re.prog[c.re.len] = inst;
        c.re.len += 1;
    }

    /// Jumps are relative, so a finished fragment can be moved and copied.
    fn insert(c: *Compiler, at: usize, inst: Regex.Inst) Error!void {
        try c.emit(inst);
        const code = c.re.prog[at..c.re.len];
        std.mem.copyBackwards(Regex.Inst, code[1..], code[0 .. code.len - 1]);
        code[0] = inst;
    }

    fn alternation(c: *Compiler, depth: usize) Error!void {
        if (depth > Regex.max_depth) return error.RegexTooLarge;
        const start = c.re.len;
        try c.sequence(depth);
        if (c.peek() != '|') return;
        c.i += 1;
        const left: i32 = @intCast(c.re.len - start);
        try c.insert(start, .{ .split = .{ 1, left + 2 } });
        const jump = c.re.len;
        try c.emit(.{ .jmp = 0 });
        try c.alternation(depth + 1);
        c.re.prog[jump] = .{ .jmp = @intCast(c.re.len - jump) };
    }

    fn sequence(c: *Compiler, depth: usize) Error!void {
        while (c.peek()) |b| {
            if (b == '|' or b == ')') return;
            const start = c.re.len;
            try c.atom(depth);
            try c.quantifier(start);
        }
    }

    fn atom(c: *Compiler, depth: usize) Error!void {
        const b = c.pat[c.i];
        switch (b) {
            '(' => {
                c.i += 1;
                if (std.mem.startsWith(u8, c.pat[c.i..], "?:")) c.i += 2;
                try c.alternation(depth + 1);
                if (c.peek() != ')') return error.InvalidRegex;
                c.i += 1;
            },
            '[' => try c.class(),
            '*', '+', '?' => return error.InvalidRegex,
            '.' => {
                c.i += 1;
                try c.emit(.any);
            },
            '^' => {
                c.i += 1;
                try c.emit(.start);
            },
            '$' => {
                c.i += 1;
                try c.emit(.end);
            },
            '\\' => {
                c.i += 1;
                if (c.i == c.pat.len) return error.InvalidRegex;
                const d = decode(c.pat, c.i);
                c.i += d.len;
                try c.emit(if (isShorthand(d.cp)) .{ .shorthand = @intCast(d.cp) } else .{ .char = d.cp });
            },
            else => {
                const d = decode(c.pat, c.i);
                c.i += d.len;
                try c.emit(.{ .char = d.cp });
            },
        }
    }

    fn class(c: *Compiler) Error!void {
        c.i += 1;
        const negated = c.peek() == '^';
        if (negated) c.i += 1;
        const start = c.i;
        while (c.i < c.pat.len) : (c.i += 1) {
            if (c.pat[c.i] == '\\') {
                c.i += 1;
            } else if (c.pat[c.i] == ']' and c.i > start) {
                const body = c.pat[start..c.i];
                c.i += 1;
                return c.emit(.{ .class = .{ .body = body, .negated = negated } });
            }
        }
        return error.InvalidRegex;
    }

    fn quantifier(c: *Compiler, start: usize) Error!void {
        var min: usize = 0;
        var max: ?usize = null;
        switch (c.peek() orelse return) {
            '*' => c.i += 1,
            '+' => {
                c.i += 1;
                min = 1;
            },
            '?' => {
                c.i += 1;
                max = 1;
            },
            '{' => {
                const r = try c.braces() orelse return;
                min = r.min;
                max = r.max;
            },
            else => return,
        }
        const lazy = c.peek() == '?';
        if (lazy) c.i += 1;
        if (c.peek()) |b| if (b == '*' or b == '+' or b == '?') return error.InvalidRegex;

        const n = c.re.len - start;
        const optional: usize = if (max) |m| m - min else 1;
        var frag: [Regex.max_prog]Regex.Inst = undefined;
        @memcpy(frag[0..n], c.re.prog[start..c.re.len]);
        c.re.len = start;
        const len: i32 = @intCast(n);
        for (0..min) |_| for (frag[0..n]) |inst| try c.emit(inst);
        if (max == null) {
            try c.emit(.{ .split = order(1, len + 2, lazy) });
            for (frag[0..n]) |inst| try c.emit(inst);
            try c.emit(.{ .jmp = -(len + 1) });
        } else for (0..optional) |_| {
            try c.emit(.{ .split = order(1, len + 1, lazy) });
            for (frag[0..n]) |inst| try c.emit(inst);
        }
    }

    fn order(enter: i32, skip: i32, lazy: bool) [2]i32 {
        return if (lazy) .{ skip, enter } else .{ enter, skip };
    }

    /// Parses `{n}`, `{n,}` or `{n,m}`. Any other brace is an ordinary character.
    fn braces(c: *Compiler) Error!?struct { min: usize, max: ?usize } {
        const close = std.mem.findScalarPos(u8, c.pat, c.i, '}') orelse return null;
        const body = c.pat[c.i + 1 .. close];
        const comma = std.mem.findScalar(u8, body, ',');
        const lo = body[0 .. comma orelse body.len];
        const hi = if (comma) |k| body[k + 1 ..] else lo;
        if (lo.len == 0) return null;
        for (lo) |b| if (!std.ascii.isDigit(b)) return null;
        for (hi) |b| if (!std.ascii.isDigit(b)) return null;
        const min = std.fmt.parseInt(usize, lo, 10) catch return error.RegexTooLarge;
        const max: ?usize = if (hi.len == 0) null else std.fmt.parseInt(usize, hi, 10) catch return error.RegexTooLarge;
        if (min > Regex.max_repeat or (max orelse 0) > Regex.max_repeat) return error.RegexTooLarge;
        if (max) |m| if (m < min) return error.InvalidRegex;
        c.i = close + 1;
        return .{ .min = min, .max = max };
    }
};

const Decoded = struct { cp: u21, len: usize };

/// Decodes one code point. An invalid byte counts as one replacement character.
pub fn decode(s: []const u8, i: usize) Decoded {
    if (s[i] < 0x80) return .{ .cp = s[i], .len = 1 };
    const bad: Decoded = .{ .cp = 0xfffd, .len = 1 };
    const n = std.unicode.utf8ByteSequenceLength(s[i]) catch return bad;
    if (i + n > s.len) return bad;
    return .{ .cp = std.unicode.utf8Decode(s[i..][0..n]) catch return bad, .len = n };
}

/// Simple lower case for Latin, Greek and Cyrillic. The UTF-8 length never changes.
pub fn lower(cp: u21) u21 {
    if (cp < 0x80) return if (cp >= 'A' and cp <= 'Z') cp + 32 else cp;
    return switch (cp) {
        0xd7, 0x130, 0x131, 0x138, 0x3a2 => cp,
        0x178 => 0xff,
        0x4c0 => 0x4cf,
        else => switch (cp) {
            0xc0...0xde, 0x391...0x3a9, 0x410...0x42f => cp + 32,
            0x400...0x40f => cp + 80,
            // Pairs of upper and lower case.
            0x100...0x137, 0x14a...0x177, 0x460...0x481, 0x48a...0x4bf, 0x4d0...0x52f => cp | 1,
            0x139...0x148, 0x179...0x17e, 0x4c1...0x4ce => cp + (cp & 1),
            else => cp,
        },
    };
}

pub fn upper(cp: u21) u21 {
    if (cp < 0x80) return if (cp >= 'a' and cp <= 'z') cp - 32 else cp;
    if (cp == 0xff) return 0x178;
    if (cp == 0x4cf) return 0x4c0;
    for ([_]u21{ 32, 80, 1 }) |d| if (lower(cp - d) == cp) return cp - d;
    return cp;
}

pub fn isShorthand(cp: u21) bool {
    return switch (cp) {
        'd', 'D', 'w', 'W', 's', 'S' => true,
        else => false,
    };
}

fn shorthand(kind: u8, cp: u21) bool {
    return switch (kind) {
        'd' => isDigit(cp),
        'D' => !isDigit(cp),
        'w' => isWord(cp),
        'W' => !isWord(cp),
        's' => isSpace(cp),
        'S' => !isSpace(cp),
        else => false,
    };
}

fn isDigit(cp: u21) bool {
    return cp >= '0' and cp <= '9';
}

fn isSpace(cp: u21) bool {
    return switch (cp) {
        ' ', '\t'...'\r', 0xa0 => true,
        else => false,
    };
}

/// ASCII word characters plus Latin, Greek and Cyrillic letters.
fn isWord(cp: u21) bool {
    return switch (cp) {
        '0'...'9', 'A'...'Z', 'a'...'z', '_' => true,
        0xc0...0x24f, 0x370...0x52f => switch (cp) {
            0xd7, 0xf7, 0x37e, 0x387, 0x482 => false,
            else => true,
        },
        else => false,
    };
}

fn inClass(body: []const u8, cp: u21) bool {
    var i: usize = 0;
    while (i < body.len) {
        const lo = classItem(body, &i);
        if (lo.kind) |k| {
            if (shorthand(k, cp)) return true;
            continue;
        }
        // A trailing '-' is an ordinary character.
        if (i + 1 < body.len and body[i] == '-') {
            var j = i + 1;
            const hi = classItem(body, &j);
            if (hi.kind == null) {
                i = j;
                if (cp >= lo.cp and cp <= hi.cp) return true;
                continue;
            }
        }
        if (cp == lo.cp) return true;
    }
    return false;
}

fn classItem(body: []const u8, i: *usize) struct { cp: u21, kind: ?u8 } {
    const escaped = body[i.*] == '\\' and i.* + 1 < body.len;
    if (escaped) i.* += 1;
    const d = decode(body, i.*);
    i.* += d.len;
    return .{ .cp = d.cp, .kind = if (escaped and isShorthand(d.cp)) @intCast(d.cp) else null };
}

/// First non-empty match in `text`.
fn testFind(pattern: []const u8, text: []const u8, case_sensitive: bool) !?[]const u8 {
    const re = try Regex.compile(pattern, case_sensitive);
    for (0..text.len) |i| if (re.matchAt(text, i)) |e| if (e > i) {
        try std.testing.expect(re.contains(text));
        return text[i..e];
    };
    return null;
}

fn expectFind(want: ?[]const u8, pattern: []const u8, text: []const u8) !void {
    const got = try testFind(pattern, text, true);
    if (want) |w| try std.testing.expectEqualStrings(w, got orelse return error.NoMatch) else try std.testing.expectEqual(null, got);
}

test "regex: Cyrillic classes, shorthands and whole code points" {
    try expectFind("слово", "[а-я]+", "слово abc");
    try expectFind("ТАСК-42", "[А-Я]+-[0-9]+", "заявка ТАСК-42");
    try expectFind("їжак", "[а-яіїєґ]+", "a їжак");
    try expectFind("їжак_1", "\\w+", "= їжак_1 =");
    try expectFind(" ї", "\\W\\D", "a їжак");
    try expectFind("高速", "[^a ]+", "a 高速 a");
    try expectFind("ї", ".", "їж");
    try expectFind(null, "[а-я]", "ABC 123");
    // Never starts inside a code point.
    const re = try Regex.compile("\\D", true);
    try std.testing.expectEqual(null, re.matchAt("ї", 1));
}

test "regex: groups, alternation and priorities" {
    try expectFind("JIRA-42", "(JIRA|BUG)-[0-9]+", "a JIRA-42");
    try expectFind("BUG-7", "(?:JIRA|BUG)-[0-9]+", "a BUG-7");
    try expectFind("c1", "(a|b|c)1", "a2 c1");
    try expectFind("ababab", "(ab)+", "xababab");
    try expectFind("a", "a|ab", "ab");
    try expectFind("x=", "x(y|)=", "x=");
    try expectFind("bar", "^foo|bar", "x bar");
}

test "regex: quantifiers, including long runs" {
    try expectFind("JIRA-42", "[A-Z]{4}-[0-9]+", "a JIRA-42");
    try expectFind("aaa", "a{2,3}", "a aaaa");
    try expectFind("aaaa", "a{2,}", "a aaaa");
    try expectFind(null, "a{3}", "aa");
    try expectFind("abab", "(ab){2}", "ab abab");
    try expectFind("<a>", "<.+?>", "<a><b>");
    try expectFind("<a><b>", "<.+>", "<a><b>");
    try expectFind("${x}", "\\$\\{x}", "${x}");
    try expectFind("{x}", "{x}", "{x}");
    const long: [5000]u8 = @splat('a');
    inline for (.{ "a+", "a*", "(a|b)+" }) |p| {
        const re = try Regex.compile(p, true);
        try std.testing.expectEqual(5000, re.matchAt(&long, 0));
    }
}

test "regex: anchors, classes and case folding" {
    try expectFind("ab", "^ab$", "ab");
    try expectFind(null, "^b", "ab");
    try expectFind("a-]", "[a\\]-]+", "a-]");
    try expectFind("1.5", "[\\d.]+", "v 1.5");
    try std.testing.expectEqualStrings("JiRa-1", (try testFind("jira-[0-9]", "JiRa-1", false)).?);
    try std.testing.expectEqualStrings("ABC", (try testFind("[a-z]+", "ABC", false)).?);
    try std.testing.expectEqual(null, try testFind("[^a-z]", "ABC", false));
}

test "regex: case folding covers Cyrillic and keeps the UTF-8 length" {
    const pairs = [_][2][]const u8{ .{ "ПРИВІТ", "привіт" }, .{ "ЇЖАК ҐАВА Є", "їжак ґава є" }, .{ "ЁЪЫЭ", "ёъыэ" }, .{ "ŻÓŁĆ ÀÉ", "żółć àé" }, .{ "ΩΣ", "ωσ" } };
    for (pairs) |p| {
        try std.testing.expectEqualStrings(p[0], (try testFind(p[1], p[0], false)).?);
        try std.testing.expectEqualStrings(p[1], (try testFind(p[0], p[1], false)).?);
        try std.testing.expectEqual(null, try testFind(p[1], p[0], true));
    }
    try std.testing.expectEqualStrings("Привіт", (try testFind("[а-яі]+", "Привіт", false)).?);
    for (0x80..0x600) |i| {
        const cp: u21 = @intCast(i);
        try std.testing.expectEqual(try std.unicode.utf8CodepointSequenceLength(cp), try std.unicode.utf8CodepointSequenceLength(lower(cp)));
        try std.testing.expectEqual(lower(cp), lower(lower(cp)));
        if (lower(cp) != cp) try std.testing.expectEqual(cp, upper(lower(cp)));
    }
}

test "regex: invalid and oversized patterns are reported" {
    inline for (.{ "(a", "a)", "[a", "*a", "a**", "a\\", "a{3,1}", "\xff" }) |p| {
        try std.testing.expectError(error.InvalidRegex, Regex.compile(p, true));
    }
    const open: [200]u8 = @splat('(');
    const close: [200]u8 = @splat(')');
    inline for (.{ "a{1000}", "((a{100}){100}){100}", "a{99999999999999999999999}", &(open ++ close) }) |p| {
        try std.testing.expectError(error.RegexTooLarge, Regex.compile(p, true));
    }
}

test "regex: nested repetition stays linear and terminates" {
    const text: [2000]u8 = @splat('a');
    inline for (.{ "(a+)+b", "(a*)*b", "(a|a)*b" }) |p| {
        const re = try Regex.compile(p, true);
        try std.testing.expectEqual(null, re.matchAt(&text, 0));
        try std.testing.expect(!re.contains(&text));
    }
    try std.testing.expect(!(try Regex.compile("^b|c$", true)).contains("abca"));
    try std.testing.expect((try Regex.compile("^b|c$", true)).contains("abc"));
}
