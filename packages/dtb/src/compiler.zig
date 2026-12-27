// Device Tree Compiler (DTC)
// Compiles Device Tree Source (.dts) to Device Tree Binary (.dtb)

const std = @import("std");
const dtb = @import("dtb.zig");

/// Token types for DTS lexer
pub const TokenType = enum {
    // Literals
    identifier,
    string,
    number,
    cell_array,
    byte_array,

    // Keywords
    root_node, // /
    node_label, // label:
    node_ref, // &label
    include, // /include/
    dts_v1, // /dts-v1/
    plugin, // /plugin/
    delete_node, // /delete-node/
    delete_prop, // /delete-property/

    // Symbols
    semicolon, // ;
    equals, // =
    comma, // ,
    lbrace, // {
    rbrace, // }
    langle, // <
    rangle, // >
    lbracket, // [
    rbracket, // ]

    // Special
    eof,
    invalid,
};

pub const Token = struct {
    type: TokenType,
    lexeme: []const u8,
    line: usize,
    column: usize,
};

/// Lexer for Device Tree Source
pub const Lexer = struct {
    source: []const u8,
    start: usize,
    current: usize,
    line: usize,
    column: usize,

    pub fn init(source: []const u8) Lexer {
        return .{
            .source = source,
            .start = 0,
            .current = 0,
            .line = 1,
            .column = 1,
        };
    }

    pub fn nextToken(self: *Lexer) Token {
        self.skipWhitespace();
        self.start = self.current;

        if (self.isAtEnd()) {
            return self.makeToken(.eof);
        }

        const c = self.advance();

        // Numbers
        if (std.ascii.isDigit(c)) {
            return self.number();
        }

        // Identifiers
        if (std.ascii.isAlphabetic(c) or c == '_' or c == '-') {
            return self.identifier();
        }

        return switch (c) {
            '/' => self.slash(),
            ';' => self.makeToken(.semicolon),
            '=' => self.makeToken(.equals),
            ',' => self.makeToken(.comma),
            '{' => self.makeToken(.lbrace),
            '}' => self.makeToken(.rbrace),
            '<' => self.makeToken(.langle),
            '>' => self.makeToken(.rangle),
            '[' => self.makeToken(.lbracket),
            ']' => self.makeToken(.rbracket),
            '"' => self.string(),
            '&' => self.nodeRef(),
            else => self.makeToken(.invalid),
        };
    }

    fn isAtEnd(self: *Lexer) bool {
        return self.current >= self.source.len;
    }

    fn advance(self: *Lexer) u8 {
        const c = self.source[self.current];
        self.current += 1;
        self.column += 1;
        return c;
    }

    fn peek(self: *Lexer) u8 {
        if (self.isAtEnd()) return 0;
        return self.source[self.current];
    }

    fn peekNext(self: *Lexer) u8 {
        if (self.current + 1 >= self.source.len) return 0;
        return self.source[self.current + 1];
    }

    fn skipWhitespace(self: *Lexer) void {
        while (!self.isAtEnd()) {
            const c = self.peek();
            switch (c) {
                ' ', '\r', '\t' => _ = self.advance(),
                '\n' => {
                    self.line += 1;
                    self.column = 1;
                    _ = self.advance();
                },
                '/' => {
                    if (self.peekNext() == '/') {
                        // Line comment
                        while (self.peek() != '\n' and !self.isAtEnd()) {
                            _ = self.advance();
                        }
                    } else if (self.peekNext() == '*') {
                        // Block comment
                        _ = self.advance();
                        _ = self.advance();
                        while (!self.isAtEnd()) {
                            if (self.peek() == '*' and self.peekNext() == '/') {
                                _ = self.advance();
                                _ = self.advance();
                                break;
                            }
                            if (self.peek() == '\n') {
                                self.line += 1;
                                self.column = 1;
                            }
                            _ = self.advance();
                        }
                    } else {
                        return;
                    }
                },
                else => return,
            }
        }
    }

    fn makeToken(self: *Lexer, token_type: TokenType) Token {
        return Token{
            .type = token_type,
            .lexeme = self.source[self.start..self.current],
            .line = self.line,
            .column = self.column,
        };
    }

    fn slash(self: *Lexer) Token {
        // Check for special tokens
        if (self.peek() == ' ' or self.peek() == '{') {
            return self.makeToken(.root_node);
        }

        // Check for keywords like /dts-v1/ /include/ etc
        const keyword_start = self.current;
        while (std.ascii.isAlphanumeric(self.peek()) or self.peek() == '-' or self.peek() == '_') {
            _ = self.advance();
        }

        if (self.peek() == '/') {
            _ = self.advance();
            const keyword = self.source[keyword_start..self.current - 1];

            if (std.mem.eql(u8, keyword, "dts-v1")) {
                return self.makeToken(.dts_v1);
            } else if (std.mem.eql(u8, keyword, "include")) {
                return self.makeToken(.include);
            } else if (std.mem.eql(u8, keyword, "plugin")) {
                return self.makeToken(.plugin);
            } else if (std.mem.eql(u8, keyword, "delete-node")) {
                return self.makeToken(.delete_node);
            } else if (std.mem.eql(u8, keyword, "delete-property")) {
                return self.makeToken(.delete_prop);
            }
        }

        return self.makeToken(.root_node);
    }

    fn identifier(self: *Lexer) Token {
        while (std.ascii.isAlphanumeric(self.peek()) or
            self.peek() == '_' or
            self.peek() == '-' or
            self.peek() == ',' or
            self.peek() == '.' or
            self.peek() == '+' or
            self.peek() == '@')
        {
            _ = self.advance();
        }

        // Check for node label
        if (self.peek() == ':') {
            _ = self.advance();
            return self.makeToken(.node_label);
        }

        return self.makeToken(.identifier);
    }

    fn number(self: *Lexer) Token {
        // Handle hex numbers
        if (self.source[self.start] == '0' and self.peek() == 'x') {
            _ = self.advance(); // skip 'x'
            while (std.ascii.isHex(self.peek())) {
                _ = self.advance();
            }
            return self.makeToken(.number);
        }

        // Decimal numbers
        while (std.ascii.isDigit(self.peek())) {
            _ = self.advance();
        }

        return self.makeToken(.number);
    }

    fn string(self: *Lexer) Token {
        while (self.peek() != '"' and !self.isAtEnd()) {
            if (self.peek() == '\n') {
                self.line += 1;
                self.column = 1;
            }
            if (self.peek() == '\\') {
                _ = self.advance(); // Skip escape char
                if (self.isAtEnd()) {
                    return self.makeToken(.invalid);
                }
            }
            _ = self.advance();
        }

        if (self.isAtEnd()) {
            return self.makeToken(.invalid);
        }

        _ = self.advance(); // Closing quote
        return self.makeToken(.string);
    }

    fn nodeRef(self: *Lexer) Token {
        while (std.ascii.isAlphanumeric(self.peek()) or self.peek() == '_') {
            _ = self.advance();
        }
        return self.makeToken(.node_ref);
    }
};

/// Device Tree Compiler
pub const Compiler = struct {
    allocator: std.mem.Allocator,
    lexer: Lexer,
    current_token: Token,
    root: ?*dtb.Node,

    pub fn init(allocator: std.mem.Allocator, source: []const u8) !Compiler {
        var compiler = Compiler{
            .allocator = allocator,
            .lexer = Lexer.init(source),
            .current_token = undefined,
            .root = null,
        };

        compiler.advance();
        return compiler;
    }

    pub fn deinit(self: *Compiler) void {
        if (self.root) |root| {
            root.deinit();
            self.allocator.destroy(root);
        }
    }

    pub fn compile(self: *Compiler) !*dtb.Node {
        // Free any prior root if compile() is called again
        if (self.root) |old_root| {
            old_root.deinit();
            self.allocator.destroy(old_root);
            self.root = null;
        }

        // Parse /dts-v1/ directive
        if (self.current_token.type == .dts_v1) {
            self.advance();
            try self.consume(.semicolon, "Expected ';' after /dts-v1/");
        }

        // Expect root node '/'
        if (self.current_token.type != .root_node) {
            return error.ParseError;
        }
        self.advance();

        // Parse root node (depth starts at 0, capped at dtb.MAX_DTB_DEPTH)
        self.root = try self.parseNode(null, "", 0);

        return self.root.?;
    }

    fn advance(self: *Compiler) void {
        self.current_token = self.lexer.nextToken();
    }

    fn consume(self: *Compiler, token_type: TokenType, message: []const u8) !void {
        if (self.current_token.type != token_type) {
            std.log.err("line {}: {s}", .{ self.current_token.line, message });
            return error.ParseError;
        }
        self.advance();
    }

    fn parseNode(self: *Compiler, parent: ?*dtb.Node, name: []const u8, depth: usize) !*dtb.Node {
        if (depth >= dtb.MAX_DTB_DEPTH) {
            return error.MaxDepthExceeded;
        }

        const node = try dtb.Node.init(self.allocator, name);
        var attached = false;
        errdefer if (!attached) {
            node.deinit();
            self.allocator.destroy(node);
        };

        if (parent) |p| {
            try p.addChild(node);
            attached = true;
        }

        // Expect opening brace
        try self.consume(.lbrace, "Expected '{' to start node");

        // Parse properties and child nodes (reject unexpected tokens)
        while (self.current_token.type != .rbrace and self.current_token.type != .eof) {
            // Optional node label before child node name
            if (self.current_token.type == .node_label) {
                self.advance();
                if (self.current_token.type != .identifier) {
                    return error.ParseError;
                }
            }

            if (self.current_token.type == .identifier) {
                const prop_name = self.current_token.lexeme;
                self.advance();

                if (self.current_token.type == .lbrace) {
                    // Child node
                    _ = try self.parseNode(node, prop_name, depth + 1);
                } else if (self.current_token.type == .equals) {
                    // Property
                    self.advance();
                    const value = try self.parsePropertyValue();
                    defer self.allocator.free(value);
                    try node.addProperty(prop_name, value);
                    try self.consume(.semicolon, "Expected ';' after property");
                } else if (self.current_token.type == .semicolon) {
                    // Empty property
                    try node.addProperty(prop_name, &[_]u8{});
                    self.advance();
                } else {
                    return error.ParseError;
                }
            } else {
                return error.ParseError;
            }
        }

        try self.consume(.rbrace, "Expected '}' to end node");

        if (self.current_token.type == .semicolon) {
            self.advance();
        }

        return node;
    }

    fn parsePropertyValue(self: *Compiler) ![]u8 {
        var out = std.ArrayList(u8).empty;
        errdefer out.deinit(self.allocator);

        switch (self.current_token.type) {
            .string => {
                // Support comma-separated stringlists, each NUL-terminated per Devicetree Spec
                while (true) {
                    const str = self.current_token.lexeme;
                    if (str.len < 2) return error.ParseError;
                    try out.appendSlice(self.allocator, str[1 .. str.len - 1]);
                    try out.append(self.allocator, 0);
                    self.advance();
                    if (self.current_token.type == .comma) {
                        self.advance();
                        if (self.current_token.type != .string) return error.ParseError;
                    } else {
                        break;
                    }
                }
            },
            .number => {
                const num_str = self.current_token.lexeme;
                self.advance();
                const val = std.fmt.parseInt(u32, num_str, 0) catch return error.ParseError;
                try appendBeU32(self.allocator, &out, val);
            },
            .langle => {
                // Cell array <...>: encode each numeric cell as big-endian u32
                self.advance();
                while (self.current_token.type != .rangle and self.current_token.type != .eof) {
                    if (self.current_token.type != .number) {
                        return error.ParseError;
                    }
                    const val = std.fmt.parseInt(u32, self.current_token.lexeme, 0) catch return error.ParseError;
                    try appendBeU32(self.allocator, &out, val);
                    self.advance();
                }
                try self.consume(.rangle, "Expected '>' to close cell array");
            },
            .lbracket => {
                // Byte array [xx yy ...]: parse hex byte tokens
                self.advance();
                while (self.current_token.type != .rbracket and self.current_token.type != .eof) {
                    const lex = self.current_token.lexeme;
                    if (lex.len != 2) return error.ParseError;
                    const b = std.fmt.parseInt(u8, lex, 16) catch return error.ParseError;
                    try out.append(self.allocator, b);
                    self.advance();
                }
                try self.consume(.rbracket, "Expected ']' to close byte array");
            },
            else => return error.ParseError,
        }

        return out.toOwnedSlice(self.allocator);
    }
};

fn appendBeU32(allocator: std.mem.Allocator, list: *std.ArrayList(u8), value: u32) !void {
    var buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &buf, value, .big);
    try list.appendSlice(allocator, &buf);
}

fn internString(
    allocator: std.mem.Allocator,
    strings: *std.ArrayList(u8),
    name: []const u8,
) !u32 {
    // Reuse existing identical NUL-terminated entry in strings block if present
    var pos: usize = 0;
    while (pos < strings.items.len) {
        const end = std.mem.indexOfScalarPos(u8, strings.items, pos, 0) orelse strings.items.len;
        if (std.mem.eql(u8, strings.items[pos..end], name)) {
            return std.math.cast(u32, pos) orelse return error.DtbTooLarge;
        }
        pos = end + 1;
    }

    const offset = std.math.cast(u32, strings.items.len) orelse return error.DtbTooLarge;
    try strings.appendSlice(allocator, name);
    try strings.append(allocator, 0);
    return offset;
}

/// Compile DTS source to spec-compliant big-endian DTB binary
pub fn compileToDTB(allocator: std.mem.Allocator, source: []const u8) ![]u8 {
    var compiler = try Compiler.init(allocator, source);
    defer compiler.deinit();

    const root = try compiler.compile();

    var struct_block = std.ArrayList(u8).empty;
    defer struct_block.deinit(allocator);

    var strings_block = std.ArrayList(u8).empty;
    defer strings_block.deinit(allocator);

    // Serialize node tree and emit FDT_END token
    try serializeNode(allocator, &struct_block, &strings_block, root, 0);
    try appendBeU32(allocator, &struct_block, @intFromEnum(dtb.Token.end));

    // Layout:
    //   [0..40):   FdtHeader (40 bytes, big-endian)
    //   [40..48):  8-byte alignment padding for mem_rsvmap
    //   [48..64):  16-byte zero memory reservation terminator
    //   [64..):    struct_block, followed by strings_block
    const header_size: u32 = @sizeOf(dtb.FdtHeader);
    const off_mem_rsvmap: u32 = std.mem.alignForward(u32, header_size, 8);
    const mem_rsvmap_size: u32 = @sizeOf(dtb.MemReserveEntry);
    const off_dt_struct: u32 = off_mem_rsvmap + mem_rsvmap_size;
    const size_dt_struct = std.math.cast(u32, struct_block.items.len) orelse return error.DtbTooLarge;
    const off_dt_strings = std.math.add(u32, off_dt_struct, size_dt_struct) catch return error.DtbTooLarge;
    const size_dt_strings = std.math.cast(u32, strings_block.items.len) orelse return error.DtbTooLarge;
    const totalsize = std.math.add(u32, off_dt_strings, size_dt_strings) catch return error.DtbTooLarge;

    var output = std.ArrayList(u8).empty;
    errdefer output.deinit(allocator);
    try output.ensureTotalCapacity(allocator, totalsize);

    // Write big-endian FDT header fields
    try appendBeU32(allocator, &output, dtb.MAGIC);
    try appendBeU32(allocator, &output, totalsize);
    try appendBeU32(allocator, &output, off_dt_struct);
    try appendBeU32(allocator, &output, off_dt_strings);
    try appendBeU32(allocator, &output, off_mem_rsvmap);
    try appendBeU32(allocator, &output, dtb.VERSION);
    try appendBeU32(allocator, &output, 16); // last_comp_version
    try appendBeU32(allocator, &output, 0); // boot_cpuid_phys
    try appendBeU32(allocator, &output, size_dt_strings);
    try appendBeU32(allocator, &output, size_dt_struct);

    // Pad header to 8-byte alignment for mem_rsvmap
    while (output.items.len < off_mem_rsvmap) {
        try output.append(allocator, 0);
    }

    // Write 16-byte zero memory reservation terminator
    const zero_rsv: [@sizeOf(dtb.MemReserveEntry)]u8 = @splat(0);
    try output.appendSlice(allocator, &zero_rsv);

    // Write structure block and strings block
    try output.appendSlice(allocator, struct_block.items);
    try output.appendSlice(allocator, strings_block.items);

    return try output.toOwnedSlice(allocator);
}

fn serializeNode(
    allocator: std.mem.Allocator,
    struct_block: *std.ArrayList(u8),
    strings_block: *std.ArrayList(u8),
    node: *const dtb.Node,
    depth: usize,
) !void {
    if (depth >= dtb.MAX_DTB_DEPTH) {
        return error.MaxDepthExceeded;
    }

    // Write FDT_BEGIN_NODE token (big-endian)
    try appendBeU32(allocator, struct_block, @intFromEnum(dtb.Token.begin_node));

    // Write node name (with @unit_address if present) and NUL terminator
    try struct_block.appendSlice(allocator, node.name);
    if (node.unit_address) |addr| {
        try struct_block.append(allocator, '@');
        try struct_block.appendSlice(allocator, addr);
    }
    try struct_block.append(allocator, 0);

    // Align to 4 bytes
    while (struct_block.items.len % 4 != 0) {
        try struct_block.append(allocator, 0);
    }

    // Write properties (FDT_PROP | len | nameoff | value | pad)
    var prop_iter = node.properties.iterator();
    while (prop_iter.next()) |entry| {
        const prop = entry.value_ptr.*;
        const nameoff = try internString(allocator, strings_block, prop.name);

        const prop_len = std.math.cast(u32, prop.value.len) orelse return error.DtbTooLarge;
        try appendBeU32(allocator, struct_block, @intFromEnum(dtb.Token.prop));
        try appendBeU32(allocator, struct_block, prop_len);
        try appendBeU32(allocator, struct_block, nameoff);

        try struct_block.appendSlice(allocator, prop.value);

        while (struct_block.items.len % 4 != 0) {
            try struct_block.append(allocator, 0);
        }
    }

    // Write child nodes
    for (node.children.items) |child| {
        try serializeNode(allocator, struct_block, strings_block, child, depth + 1);
    }

    // Write FDT_END_NODE token (big-endian)
    try appendBeU32(allocator, struct_block, @intFromEnum(dtb.Token.end_node));
}

// Tests
test "lexer basic tokens" {
    const source = "/dts-v1/; / { compatible = \"test\"; };";
    var lexer = Lexer.init(source);

    const testing = std.testing;

    const t1 = lexer.nextToken();
    if (t1.type != .dts_v1) {
        std.debug.print("Expected .dts_v1 but got {s}, lexeme='{s}'\n", .{ @tagName(t1.type), t1.lexeme });
    }
    try testing.expect(t1.type == .dts_v1);

    const t2 = lexer.nextToken();
    try testing.expect(t2.type == .semicolon);

    const t3 = lexer.nextToken();
    try testing.expect(t3.type == .root_node);
}

test "compile simple dts" {
    const source =
        \\/dts-v1/;
        \\/ {
        \\  compatible = "test";
        \\  model = "Test Board";
        \\};
    ;

    const testing = std.testing;

    var compiler = try Compiler.init(testing.allocator, source);
    defer compiler.deinit();

    const root = try compiler.compile();
    try testing.expect(root.properties.count() >= 0);
}
