// SPDX-FileCopyrightText: 2026 Lluc Simó Margalef
//
// SPDX-License-Identifier: MIT

const std = @import("std");
const clap = @import("clap");
const zdt = @import("zdt");
const uptime = @import("uptime");

const default_targets = "8.8.8.8,1.1.1.1,9.9.9.9";

const max_targets = 8;

pub fn main(init: std.process.Init) !void {
    var stdout_buffer: [1024]u8 = undefined;
    var stdout_writer =
        std.Io.File.stdout().writer(init.io, &stdout_buffer);
    const stdout = &stdout_writer.interface;

    const desc =
        \\This program monitors the internet connection by querying a set of
        \\DNS servers (e.g. from a systemd timer every few seconds) and
        \\appending state changes to a log file.
	\\
        \\On each run, every server in --target is probed in parallel and the
        \\connection counts as UP when a strict majority of them answers; a
        \\failed round is retried --num-retries times before it counts as
        \\downtime. The current state is compared against the last logged
        \\one: a UP/DOWN line is appended on a transition, and a HEARTBEAT
        \\line whenever the last one is older than `--heartbeat-interval`
        \\seconds.
        \\
        \\
    ;

    const params = comptime clap.parseParamsComptime(
        \\-t, --target <str>              Comma-separated DNS servers to query (default: 8.8.8.8,1.1.1.1,9.9.9.9).
        \\-w, --timeout <u32>             Seconds to wait for DNS replies (default: 2).
        \\-n, --num-retries <u32>         Failed round retries before reporting DOWN (default: 0).
        \\-i, --heartbeat-interval <u32>  Seconds between heartbeat log entries (default: 1800).
        \\-h, --help                      Display this help and exit.
        \\<str>                           Path to the uptime log file.
    );

    var diag = clap.Diagnostic{};
    var res = clap.parse(
        clap.Help,
        &params,
        clap.parsers.default,
        init.minimal.args,
        .{
            .diagnostic = &diag,
            .allocator = init.gpa,
        },
    ) catch |err| {
        try diag.reportToFile(init.io, .stderr(), err);
        return err;
    };
    defer res.deinit();

    if (res.args.help != 0) {
        try stdout.print(desc, .{});
        try stdout.flush();
        return clap.helpToFile(
            init.io,
            .stdout(),
            clap.Help,
            &params,
            .{},
        );
    }

    const log_path = if (res.positionals[0]) |l| l else {
        var stderr_buffer: [1024]u8 = undefined;
        var stderr_writer =
            std.Io.File.stderr().writer(init.io, &stderr_buffer);
        const stderr = &stderr_writer.interface;
        try stderr.writeAll("error: Missing log file path argument.\nUsage:");
        try clap.usage(stderr, clap.Help, &params);
        try stderr.writeAll("\n");
        try stderr.flush();
        return error.MissingLogFile;
    };

    const target = res.args.target orelse default_targets;
    const timeout = res.args.timeout orelse 2;
    const num_retries = res.args.@"num-retries" orelse 0;
    const heartbeat_interval = res.args.@"heartbeat-interval" orelse 1800;

    if (timeout == 0) {
        std.debug.print("error: Invalid timeout value: {d}\n", .{timeout});
        return error.InvalidArgumentValue;
    }

    // fail early and clearly on a bad --target, before touching the log
    var names: [max_targets][]const u8 = undefined;
    var addrs: [max_targets]std.Io.net.Ip4Address = undefined;
    const num_targets = parseTargetList(target, &names, &addrs) catch {
        std.debug.print("error: Error parsing `--target` argument. A comma-separated list of IPv4 addresses is expected.\n", .{});
        return error.ParseError;
    };

    if (std.fs.path.dirname(log_path)) |dir|
        try std.Io.Dir.cwd().createDirPath(init.io, dir);

    const new_log = (if (std.fs.path.isAbsolute(log_path))
        std.Io.Dir.createFileAbsolute(
            init.io,
            log_path,
            .{ .exclusive = true },
        )
    else
        std.Io.Dir.cwd().createFile(
            init.io,
            log_path,
            .{ .exclusive = true },
        )) catch |err| switch (err) {
        error.PathAlreadyExists => null,
        else => return err,
    };

    if (new_log) |f| f.close(init.io);

    // don't follow a symlink at the log path: a privileged monitor (e.g. a
    // root timer) must not append into a file chosen by whoever can plant a
    // link in the log directory
    const log = (if (std.fs.path.isAbsolute(log_path))
        std.Io.Dir.openFileAbsolute(
            init.io,
            log_path,
            .{ .mode = .read_write, .lock = .exclusive, .follow_symlinks = false },
        )
    else
        std.Io.Dir.cwd().openFile(
            init.io,
            log_path,
            .{ .mode = .read_write, .lock = .exclusive, .follow_symlinks = false },
        )) catch |err| {
        if (err == error.SymLinkLoop) {
            std.debug.print(
                "error: The log path '{s}' is a symbolic link. Refusing to follow it.\n",
                .{log_path},
            );
        }
        return err;
    };
    defer log.close(init.io);

    // the MONITOR STARTED line is written under the exclusive lock, only
    // while the log is still empty: writing it on the creating fd above
    // would race another monitor's locked write (both at position 0),
    // overwriting the start of the log
    if ((try log.length(init.io)) == 0) {
        var line_buf: [64]u8 = undefined;
        const line = try uptime.formatLine(
            &line_buf,
            zdt.Datetime.nowUTC(init.io),
            "MONITOR STARTED",
        );
        try log.writePositionalAll(init.io, line, 0);
    }

    // only the tail of the log is needed to find the last known state
    const tail_size = 4096;
    var tail_buf: [tail_size]u8 = undefined;
    const log_len = try log.length(init.io);
    const tail_len: u64 = @min(log_len, tail_buf.len);
    _ = try log.readPositionalAll(
        init.io,
        tail_buf[0..@intCast(tail_len)],
        log_len - tail_len,
    );

    var tail = tail_buf[0..@intCast(tail_len)];
    if (log_len > tail_buf.len) {
        // the tail starts mid-line; that first line is partial and must not
        // be parsed (a cut inside a state token would be misread or dropped)
        if (std.mem.indexOfScalar(u8, tail, '\n')) |first_nl| {
            tail = tail[first_nl + 1 ..];
        } else {
            tail = tail[tail.len..]; // no newline: the whole tail is one partial line
        }
    }

    const known = uptime.lastKnown(tail);
    if (known.naive) {
        std.debug.print(
            "error: The log '{s}' contains naive timestamps (no UTC offset), but the monitor logs aware ones (e.g. 2026-08-01T10:00:00Z); mixing the two makes the log unanalyzable. Fix the timestamps or move the log away and let the monitor start a fresh one.\n",
            .{log_path},
        );
        return error.NaiveLogFile;
    }
    const last_state = known.state orelse true; // no state logged yet: assume UP

    var probes: [max_targets]Probe = undefined;
    buildProbes(init.io, addrs[0..num_targets], probes[0..num_targets]);

    const now = zdt.Datetime.nowUTC(init.io);

    const current_state = try probeWithRetries(
        init.io,
        probes[0..num_targets],
        timeout,
        num_retries,
    );

    const transition = current_state != last_state;
    const heartbeat = known.heartbeat == null or
        (now.diff(known.heartbeat.?).asSeconds() >= heartbeat_interval);

    var pos = log_len;
    // a log not ending at a line boundary (truncated write, crash, manual
    // edit) must be repaired before appending, or the new entry glues onto
    // the partial line and both records are lost; tail_buf holds the log's
    // last byte at tail_buf[tail_len - 1]
    if ((transition or heartbeat) and tail_len > 0 and
        tail_buf[@intCast(tail_len - 1)] != '\n')
    {
        try log.writePositionalAll(init.io, "\n", pos);
        pos += 1;
    }

    if (transition) {
        var line_buf: [64]u8 = undefined;
        const line = try uptime.formatLine(
            &line_buf,
            now,
            if (current_state) "UP" else "DOWN",
        );
        try log.writePositionalAll(init.io, line, pos);
        pos += line.len;
    }

    if (heartbeat) {
        var line_buf: [64]u8 = undefined;
        const line = try uptime.formatLine(
            &line_buf,
            now,
            if (current_state) "HEARTBEAT UP" else "HEARTBEAT DOWN",
        );
        try log.writePositionalAll(init.io, line, pos);
        pos += line.len;
    }
}

fn parseTargetList(
    value: []const u8,
    names: [][]const u8,
    addrs: []std.Io.net.Ip4Address,
) error{ EmptyTarget, BadAddress, TooManyTargets }!usize {
    std.debug.assert(names.len == addrs.len);
    var it = std.mem.splitScalar(u8, value, ',');
    var n: usize = 0;
    while (it.next()) |raw| {
        const name = std.mem.trim(u8, raw, " \t");
        if (name.len == 0) return error.EmptyTarget;
        if (n == names.len) return error.TooManyTargets;
        addrs[n] = std.Io.net.Ip4Address.parse(name, 53) catch
            return error.BadAddress;
        names[n] = name;
        n += 1;
    }
    return n;
}

const ProbeStatus = enum { ok, timeout, send_error };

const ProbeResult = struct {
    status: ProbeStatus,
    /// Round-trip time of the valid reply; 0 unless status == .ok.
    rtt_ms: u64 = 0,
};

const Probe = struct {
    dest: std.Io.net.IpAddress,
    query: [dns_query_len]u8,
};

const dns_query_template = [_]u8{
    0x00, 0x00, // id: overwritten with a random value per probe
    0x01, 0x00, // flags: recursion desired
    0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // one question
    0x03, 'c', 'o', 'm', 0x00, // qname: com
    0x00, 0x01, // qtype: A
    0x00, 0x01, // qclass: IN
};
const dns_query_len = dns_query_template.len;

fn buildProbes(
    io: std.Io,
    addrs: []const std.Io.net.Ip4Address,
    probes: []Probe,
) void {
    std.debug.assert(addrs.len == probes.len);
    for (addrs, 0..) |addr, i| {
        probes[i] = .{
            .dest = .{ .ip4 = addr },
            .query = dns_query_template,
        };
        std.Io.random(io, probes[i].query[0..2]);
    }
}

/// Retries a failed round `retries` times before giving up, so a single
/// lost reply doesn't get logged as downtime.
fn probeWithRetries(
    io: std.Io,
    probes: []Probe,
    timeout_s: u32,
    retries: u32,
) !bool {
    var remaining = retries;
    var results: [max_targets]ProbeResult = undefined;
    while (true) {
        try probeRound(io, probes, timeout_s, results[0..probes.len]);
        if (majorityUp(results[0..probes.len])) return true;
        if (remaining == 0) return false;
        remaining -= 1;
    }
}

fn probeRound(
    io: std.Io,
    probes: []Probe,
    timeout_s: u32,
    results: []ProbeResult,
) !void {
    std.debug.assert(probes.len == results.len);
    const any: std.Io.net.IpAddress =
        .{ .ip4 = try std.Io.net.Ip4Address.parse("0.0.0.0", 0) };
    const sock = try std.Io.net.IpAddress.bind(
        &any,
        io,
        .{ .mode = .dgram, .protocol = .udp },
    );
    defer sock.close(io);

    const round_start = std.Io.Timestamp.now(io, .awake);
    var pending: usize = 0;
    for (probes, 0..) |*p, i| {
        sock.send(io, &p.dest, &p.query) catch {
            results[i] = .{ .status = .send_error };
            continue;
        };
        results[i] = .{ .status = .timeout };
        pending += 1;
    }

    const timeout: std.Io.Timeout = .{
        .duration = .{
            .raw = std.Io.Duration.fromSeconds(timeout_s),
            .clock = .awake,
        },
    };
    const deadline = timeout.toDeadline(io);

    var buf: [512]u8 = undefined;
    while (pending > 0 and !majorityUp(results)) {
        const msg = sock.receiveTimeout(
            io,
            &buf,
            deadline,
        ) catch |err|
            switch (err) {
                error.Timeout => break,
                else => return err,
            };
        const i = matchReply(probes, results, &msg.from, msg.data) orelse
            continue;
        results[i] = .{
            .status = .ok,
            .rtt_ms = @intCast(round_start
                .durationTo(std.Io.Timestamp.now(io, .awake))
                .toMilliseconds()),
        };
        pending -= 1;
    }
}

fn majorityUp(results: []const ProbeResult) bool {
    var answered: usize = 0;
    for (results) |r| {
        if (r.status == .ok) answered += 1;
    }
    return 2 * answered > results.len;
}

/// Find the probe a datagram belongs to.
fn matchReply(
    probes: []const Probe,
    results: []const ProbeResult,
    from: *const std.Io.net.IpAddress,
    reply: []const u8,
) ?usize {
    std.debug.assert(probes.len == results.len);
    for (probes, 0..) |*p, i| {
        if (results[i].status != .timeout) continue;
        if (!p.dest.eql(from)) continue;
        if (!isValidReply(&p.query, reply)) continue;
        return i;
    }
    return null;
}

/// Check a DNS reply against the query sent: it must carry the same
/// transaction id, be a well-formed response (QR set, rcode NOERROR, exactly
/// one question) and echo the query's question section. Answer, authority
/// and additional records may follow, so only the question is compared.
fn isValidReply(query: []const u8, reply: []const u8) bool {
    if (reply.len < 12) return false; // full header
    if (!std.mem.eql(u8, reply[0..2], query[0..2])) return false;
    const flags = std.mem.readInt(u16, reply[2..4], .big);
    if (flags & 0x8000 == 0) return false; // QR: is a response
    if (flags & 0x000F != 0) return false; // rcode: NOERROR
    if (std.mem.readInt(u16, reply[4..6], .big) != 1) return false; // QDCOUNT
    const question_len = query.len - 12;
    if (reply.len < 12 + question_len) return false;
    return std.mem.eql(u8, reply[12 .. 12 + question_len], query[12..]);
}

const testing = std.testing;

const test_query = [_]u8{
    0xab, 0xcd, // id
    0x01, 0x00, // flags: recursion desired
    0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // one question
    0x03, 'c', 'o', 'm', 0x00, // qname: com
    0x00, 0x01, // qtype: A
    0x00, 0x01, // qclass: IN
};

/// Build a reply: header with the given txid/flags/qdcount=1, optionally the
/// question echoed from test_query, then an arbitrary trailer (e.g. answer
/// records or a mismatched question).
fn testReply(
    buf: *[64]u8,
    txid: u16,
    flags: u16,
    echo_question: bool,
    trailer: []const u8,
) []const u8 {
    std.mem.writeInt(u16, buf[0..2], txid, .big);
    std.mem.writeInt(u16, buf[2..4], flags, .big);
    std.mem.writeInt(u16, buf[4..6], 1, .big); // QDCOUNT
    @memset(buf[6..12], 0); // answer/authority/additional counts
    var n: usize = 12;
    if (echo_question) {
        const question = test_query[12..];
        @memcpy(buf[n .. n + question.len], question);
        n += question.len;
    }
    @memcpy(buf[n .. n + trailer.len], trailer);
    return buf[0 .. n + trailer.len];
}

fn testProbe(ip: []const u8) !Probe {
    return .{
        .dest = .{ .ip4 = try std.Io.net.Ip4Address.parse(ip, 53) },
        .query = test_query,
    };
}

fn testFrom(ip: []const u8) !std.Io.net.IpAddress {
    return .{ .ip4 = try std.Io.net.Ip4Address.parse(ip, 53) };
}

test "parseTargetList: splits, trims and keeps display names" {
    var names: [3][]const u8 = undefined;
    var addrs: [3]std.Io.net.Ip4Address = undefined;
    const n = try parseTargetList("8.8.8.8, 1.1.1.1 ,9.9.9.9", &names, &addrs);
    try testing.expectEqual(@as(usize, 3), n);
    try testing.expectEqualStrings("8.8.8.8", names[0]);
    try testing.expectEqualStrings("1.1.1.1", names[1]);
    try testing.expectEqualStrings("9.9.9.9", names[2]);
}

test "parseTargetList: rejects empty entries, bad addresses and overflow" {
    var names: [2][]const u8 = undefined;
    var addrs: [2]std.Io.net.Ip4Address = undefined;
    try testing.expectError(
        error.EmptyTarget,
        parseTargetList("8.8.8.8,,1.1.1.1", &names, &addrs),
    );
    try testing.expectError(error.EmptyTarget, parseTargetList("", &names, &addrs));
    try testing.expectError(
        error.BadAddress,
        parseTargetList("8.8.8.8,dns.google", &names, &addrs),
    );
    try testing.expectError(
        error.TooManyTargets,
        parseTargetList("8.8.8.8,1.1.1.1,9.9.9.9", &names, &addrs),
    );
}

test "majorityUp: strict majority of the targets must answer" {
    // one target: the historical single-probe behavior
    try testing.expect(majorityUp(&.{.{ .status = .ok }}));
    try testing.expect(!majorityUp(&.{.{ .status = .timeout }}));
    // two targets: one answer is not a majority
    try testing.expect(!majorityUp(&.{
        .{ .status = .ok, .rtt_ms = 20 },
        .{ .status = .timeout },
    }));
    // three targets: any one resolver can fail in either direction
    try testing.expect(majorityUp(&.{
        .{ .status = .ok, .rtt_ms = 20 },
        .{ .status = .ok, .rtt_ms = 31 },
        .{ .status = .timeout },
    }));
    try testing.expect(!majorityUp(&.{
        .{ .status = .ok, .rtt_ms = 20 },
        .{ .status = .timeout },
        .{ .status = .send_error },
    }));
}

test "matchReply: a valid reply matches only its own pending probe" {
    var second = try testProbe("1.1.1.1");
    second.query[0] = 0x11;
    second.query[1] = 0x11;
    const probes = [_]Probe{ try testProbe("8.8.8.8"), second };
    var results = [_]ProbeResult{
        .{ .status = .timeout },
        .{ .status = .timeout },
    };

    var buf: [64]u8 = undefined;
    const reply = testReply(&buf, 0xabcd, 0x8180, true, "");

    // right server, right transaction id, valid DNS: a match
    try testing.expectEqual(
        @as(?usize, 0),
        matchReply(&probes, &results, &(try testFrom("8.8.8.8")), reply),
    );
    // right server, wrong transaction id: no match
    try testing.expectEqual(
        @as(?usize, null),
        matchReply(&probes, &results, &(try testFrom("1.1.1.1")), reply),
    );
    // unknown server: no match
    try testing.expectEqual(
        @as(?usize, null),
        matchReply(&probes, &results, &(try testFrom("9.9.9.9")), reply),
    );

    // duplicate reply for an already answered probe: ignored
    results[0] = .{ .status = .ok, .rtt_ms = 20 };
    try testing.expectEqual(
        @as(?usize, null),
        matchReply(&probes, &results, &(try testFrom("8.8.8.8")), reply),
    );

    // reply for a probe that was never sent: ignored
    results[0] = .{ .status = .send_error };
    try testing.expectEqual(
        @as(?usize, null),
        matchReply(&probes, &results, &(try testFrom("8.8.8.8")), reply),
    );
}

test "isValidReply: accepts a well-formed reply echoing the question" {
    var buf: [64]u8 = undefined;
    const reply = testReply(&buf, 0xabcd, 0x8180, true, "");
    try testing.expect(isValidReply(&test_query, reply));
}

test "isValidReply: accepts replies carrying answer records" {
    var buf: [64]u8 = undefined;
    // compressed name -> com, type A, class IN, ttl 60, rdlength 4, 8.8.8.8
    const reply = testReply(&buf, 0xabcd, 0x8180, true, &.{
        0xc0, 0x0c, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x3c, 0x00, 0x04,
        8,    8,    8,    8,
    });
    try testing.expect(isValidReply(&test_query, reply));
}

test "isValidReply: accepts truncated replies (TC bit)" {
    var buf: [64]u8 = undefined;
    const reply = testReply(&buf, 0xabcd, 0x8280, true, "");
    try testing.expect(isValidReply(&test_query, reply));
}

test "isValidReply: rejects junk carrying the right transaction id" {
    try testing.expect(!isValidReply(&test_query, &.{ 0xab, 0xcd, 0xff }));
}

test "isValidReply: rejects a mismatched transaction id" {
    var buf: [64]u8 = undefined;
    const reply = testReply(&buf, 0x9999, 0x8180, true, "");
    try testing.expect(!isValidReply(&test_query, reply));
}

test "isValidReply: rejects error rcodes (SERVFAIL)" {
    var buf: [64]u8 = undefined;
    const reply = testReply(&buf, 0xabcd, 0x8182, true, "");
    try testing.expect(!isValidReply(&test_query, reply));
}

test "isValidReply: rejects packets that are not responses (QR clear)" {
    var buf: [64]u8 = undefined;
    const reply = testReply(&buf, 0xabcd, 0x0100, true, "");
    try testing.expect(!isValidReply(&test_query, reply));
}

test "isValidReply: rejects a question section that doesn't echo the query" {
    var buf: [64]u8 = undefined;
    const reply = testReply(&buf, 0xabcd, 0x8180, false, &.{ 0x04, 'e', 'v', 'i', 'l', 0x00 });
    try testing.expect(!isValidReply(&test_query, reply));
}

test "isValidReply: rejects an unexpected question count" {
    const reply = [_]u8{
        0xab, 0xcd, // id
        0x81, 0x80, // flags: QR, RD, RA; NOERROR
        0x00, 0x00, // QDCOUNT: 0
        0x00, 0x00,
        0x00, 0x00,
        0x00, 0x00,
    };
    try testing.expect(!isValidReply(&test_query, &reply));
}
