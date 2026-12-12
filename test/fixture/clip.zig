// SPDX-FileCopyrightText: 2026 Pooya Parsa <pooya@pi0.io>
// SPDX-License-Identifier: MPL-2.0

//! `copy` / `paste`: wl-copy and wl-paste's command lines. Prefers
//! ext_data_control_manager_v1 or zwlr_data_control_manager_v1 (no surface,
//! no focus required — matching real wl-clipboard), falling back to
//! wl_data_device / zwp_primary_selection with a 1×1 helper window when
//! neither data-control global is advertised (or with --protocol seat).
//! copy forks into the background unless --foreground, and serves the
//! selection until it is replaced (cancelled); --clear unsets it;
//! --paste-once (-o) serves one paste the way wl-copy does: a forked child
//! writes the data and the source exits at once — its connection is gone
//! before the receiver's EOF (the child waits a moment to make that certain).
//! paste prints the selection (a newline added unless --no-newline) or exits 1
//! without one.

const std = @import("std");
const linux = std.os.linux;
const wl = @import("wl.zig");
const app_mod = @import("app.zig");

const text_mimes = [_][]const u8{ "text/plain;charset=utf-8", "text/plain", "UTF8_STRING", "TEXT", "STRING" };

const Proto = enum { auto, ext, wlr, seat };

const Opts = struct {
    primary: bool = false,
    foreground: bool = false,
    clear: bool = false,
    paste_once: bool = false,
    no_newline: bool = false,
    mime_type: ?[]const u8 = null,
    proto: Proto = .auto,
    text: []const u8 = "",
};

fn parse(gpa: std.mem.Allocator, args: []const []const u8) Opts {
    var o: Opts = .{};
    var words: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--primary") or std.mem.eql(u8, a, "-p")) o.primary = true
        else if (std.mem.eql(u8, a, "--foreground") or std.mem.eql(u8, a, "-f")) o.foreground = true
        else if (std.mem.eql(u8, a, "--clear") or std.mem.eql(u8, a, "-c")) o.clear = true
        else if (std.mem.eql(u8, a, "--paste-once") or std.mem.eql(u8, a, "-o")) o.paste_once = true
        else if (std.mem.eql(u8, a, "--no-newline") or std.mem.eql(u8, a, "-n")) o.no_newline = true
        else if ((std.mem.eql(u8, a, "--type") or std.mem.eql(u8, a, "-t")) and i + 1 < args.len) {
            i += 1;
            o.mime_type = args[i];
        } else if (std.mem.eql(u8, a, "--protocol") and i + 1 < args.len) {
            i += 1;
            if (std.mem.eql(u8, args[i], "ext")) o.proto = .ext
            else if (std.mem.eql(u8, args[i], "wlr")) o.proto = .wlr
            else if (std.mem.eql(u8, args[i], "seat")) o.proto = .seat;
        } else {
            if (words.items.len > 0) words.append(gpa, ' ') catch {};
            words.appendSlice(gpa, a) catch {};
        }
    }
    o.text = words.items;
    return o;
}

const Mode = enum { ext, wlr, seat };

fn pickMode(c: *wl.Client, want: Proto) Mode {
    return switch (want) {
        .ext => .ext,
        .wlr => .wlr,
        .seat => .seat,
        .auto => if (c.global("ext_data_control_manager_v1") != null)
            .ext
        else if (c.global("zwlr_data_control_manager_v1") != null)
            .wlr
        else
            .seat,
    };
}

const Ctx = struct {
    c: *wl.Client = undefined,
    opts: Opts,
    mode: Mode = .seat,
    source: u32 = 0,
    cancelled: bool = false,
    /// offers by id: their mime types
    offer_mimes: std.AutoHashMapUnmanaged(u32, std.ArrayList([]const u8)) = .empty,
    selection: ?u32 = null,
    got_selection: bool = false,
    focused: bool = false,
    /// seat-mode copy: the serial of the keyboard enter
    enter_serial: ?u32 = null,
    /// seat-mode fallback only: 1×1 helper window
    app: ?*app_mod.App = null,
    win: app_mod.Window = undefined,
    gpa: std.mem.Allocator,

    pub fn onEvent(ctx: *Ctx, ev: wl.Event) void {
        if (ctx.app) |app| {
            if (ev.is("wl_keyboard", "enter")) {
                ctx.focused = true;
                if (ctx.enter_serial == null) ctx.enter_serial = ev.uint(0);
            }
            if (ev.is("wl_keyboard", "enter") or ev.is("wl_keyboard", "leave") or ev.iface == (comptime wl.iface("wl_pointer"))) return;
            if (app.handle(ev)) return;
            if (ev.is("wl_buffer", "release")) return;
            _ = ctx.win.handle(app, ev);
        }
        if (ev.is("wl_data_source", "send") or
            ev.is("zwp_primary_selection_source_v1", "send") or
            ev.is("ext_data_control_source_v1", "send") or
            ev.is("zwlr_data_control_source_v1", "send"))
        {
            if (ctx.opts.paste_once) {
                // wl-copy -o: a child writes, the source leaves at once
                const pid = linux.fork();
                if (pid == 0) {
                    _ = linux.close(ctx.c.fd); // only the parent is the client
                    var ts: linux.timespec = .{ .sec = 0, .nsec = 100 * std.time.ns_per_ms };
                    _ = linux.nanosleep(&ts, null); // the conn is gone first
                    wl.writeFd(ev.fd, ctx.opts.text);
                    linux.exit_group(0);
                }
                std.process.exit(0); // the fd's last holder is the child
            }
            wl.writeFd(ev.fd, ctx.opts.text);
            _ = linux.close(ev.fd);
        } else if (ev.is("wl_data_source", "cancelled") or
            ev.is("zwp_primary_selection_source_v1", "cancelled") or
            ev.is("ext_data_control_source_v1", "cancelled") or
            ev.is("zwlr_data_control_source_v1", "cancelled"))
        {
            ctx.cancelled = true;
        } else if (ev.is("wl_data_device", "data_offer") or
            ev.is("zwp_primary_selection_device_v1", "data_offer") or
            ev.is("ext_data_control_device_v1", "data_offer") or
            ev.is("zwlr_data_control_device_v1", "data_offer"))
        {
            ctx.offer_mimes.put(ctx.gpa, ev.uint(0), .empty) catch {};
        } else if (ev.is("wl_data_offer", "offer") or
            ev.is("zwp_primary_selection_offer_v1", "offer") or
            ev.is("ext_data_control_offer_v1", "offer") or
            ev.is("zwlr_data_control_offer_v1", "offer"))
        {
            if (ctx.offer_mimes.getPtr(ev.id)) |l| l.append(ctx.gpa, ctx.gpa.dupe(u8, ev.str(0)) catch return) catch {};
        } else if ((!ctx.opts.primary and (ev.is("wl_data_device", "selection") or
            ev.is("ext_data_control_device_v1", "selection") or
            ev.is("zwlr_data_control_device_v1", "selection"))) or
            (ctx.opts.primary and (ev.is("zwp_primary_selection_device_v1", "selection") or
                ev.is("ext_data_control_device_v1", "primary_selection") or
                ev.is("zwlr_data_control_device_v1", "primary_selection"))))
        {
            const id = ev.uint(0);
            ctx.selection = if (id == 0) null else id;
            ctx.got_selection = true;
        }
    }
};

fn seatDeviceOn(c: *wl.Client, seat: u32, primary: bool) u32 {
    if (primary) {
        const mgr = c.mustBind("zwp_primary_selection_device_manager_v1", 1);
        const dev = c.new("zwp_primary_selection_device_v1");
        c.send(mgr, "zwp_primary_selection_device_manager_v1", "get_device", &.{ .{ .new_id = dev }, .{ .object = seat } });
        return dev;
    }
    const mgr = c.mustBind("wl_data_device_manager", 3);
    const dev = c.new("wl_data_device");
    c.send(mgr, "wl_data_device_manager", "get_data_device", &.{ .{ .new_id = dev }, .{ .object = seat } });
    return dev;
}

fn offerMimes(c: *wl.Client, src: u32, comptime iface_name: []const u8, custom: ?[]const u8) void {
    if (custom) |m| {
        c.send(src, iface_name, "offer", &.{.{ .string = m }});
        return;
    }
    for (text_mimes) |m| c.send(src, iface_name, "offer", &.{.{ .string = m }});
}

pub fn runCopy(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, args: []const []const u8) !void {
    const opts = parse(gpa, args);
    if (!opts.foreground and !opts.clear) {
        // wl-copy's default: the parent returns at once, a child serves
        const pid = linux.fork();
        if (pid != 0) return;
        // detach from the caller's pipes (a test waiting for EOF must not wait on us)
        const devnull = linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
        if (linux.errno(devnull) == .SUCCESS) {
            _ = linux.dup2(@intCast(devnull), 0);
            _ = linux.dup2(@intCast(devnull), 1);
            _ = linux.dup2(@intCast(devnull), 2);
        }
    }
    var ctx: Ctx = .{ .opts = opts, .gpa = gpa };
    const c = try wl.Client.connect(gpa, env);
    ctx.c = c;
    c.start(&ctx);
    ctx.mode = pickMode(c, opts.proto);

    if (ctx.mode != .seat) {
        // Data-control path: no surface, no helper window, no focus needed!
        const seat = c.mustBind("wl_seat", 1);
        if (ctx.mode == .ext) {
            const mgr = c.mustBind("ext_data_control_manager_v1", 1);
            const dev = c.new("ext_data_control_device_v1");
            c.send(mgr, "ext_data_control_manager_v1", "get_data_device", &.{ .{ .new_id = dev }, .{ .object = seat } });
            var src: u32 = 0;
            if (!opts.clear) {
                src = c.new("ext_data_control_source_v1");
                c.send(mgr, "ext_data_control_manager_v1", "create_data_source", &.{.{ .new_id = src }});
                offerMimes(c, src, "ext_data_control_source_v1", opts.mime_type);
            }
            if (opts.primary) {
                c.send(dev, "ext_data_control_device_v1", "set_primary_selection", &.{.{ .object = src }});
            } else {
                c.send(dev, "ext_data_control_device_v1", "set_selection", &.{.{ .object = src }});
            }
        } else {
            const mgr = c.mustBind("zwlr_data_control_manager_v1", 2);
            const dev = c.new("zwlr_data_control_device_v1");
            c.send(mgr, "zwlr_data_control_manager_v1", "get_data_device", &.{ .{ .new_id = dev }, .{ .object = seat } });
            var src: u32 = 0;
            if (!opts.clear) {
                src = c.new("zwlr_data_control_source_v1");
                c.send(mgr, "zwlr_data_control_manager_v1", "create_data_source", &.{.{ .new_id = src }});
                offerMimes(c, src, "zwlr_data_control_source_v1", opts.mime_type);
            }
            if (opts.primary) {
                c.send(dev, "zwlr_data_control_device_v1", "set_primary_selection", &.{.{ .object = src }});
            } else {
                c.send(dev, "zwlr_data_control_device_v1", "set_selection", &.{.{ .object = src }});
            }
        }
        c.roundtrip(&ctx);
        if (opts.clear) return;
        while (!ctx.cancelled) {
            if (!c.dispatch(&ctx, -1)) break;
        }
        return;
    }

    // Fallback path (no data-control global): 1×1 window takes keyboard focus
    var app = app_mod.App.init(gpa, env, &ctx);
    ctx.app = &app;
    ctx.c = app.c;
    const ac = ctx.c;
    const dev = seatDeviceOn(ac, app.seat, opts.primary);
    var src: u32 = 0;
    if (!opts.clear) {
        if (opts.primary) {
            const mgr = ac.mustBind("zwp_primary_selection_device_manager_v1", 1);
            src = ac.new("zwp_primary_selection_source_v1");
            ac.send(mgr, "zwp_primary_selection_device_manager_v1", "create_source", &.{.{ .new_id = src }});
            offerMimes(ac, src, "zwp_primary_selection_source_v1", opts.mime_type);
        } else {
            const mgr = ac.mustBind("wl_data_device_manager", 3);
            src = ac.new("wl_data_source");
            ac.send(mgr, "wl_data_device_manager", "create_data_source", &.{.{ .new_id = src }});
            offerMimes(ac, src, "wl_data_source", opts.mime_type);
        }
    }
    ac.roundtrip(&ctx);
    var pool = wl.Pool.create(ac, app.shm, 1, 1, 1, wl.ARGB8888, 0);
    pool.buffers[0].pixels[0] = 0;
    ctx.win = app_mod.Window.create(&app, "wland-fixture copy", "wland-fixture", 1, 1);
    const deadline = wl.nowMs() + 5000;
    var attached = false;
    while (ctx.enter_serial == null) {
        if (wl.nowMs() > deadline) wl.fail("no keyboard focus: the selection can't be set", .{});
        if (ctx.win.configured and !attached) {
            ac.send(ctx.win.surface, "wl_surface", "attach", &.{ .{ .object = pool.buffers[0].id }, .{ .int = 0 }, .{ .int = 0 } });
            ac.send(ctx.win.surface, "wl_surface", "commit", &.{});
            attached = true;
        }
        if (!ac.dispatch(&ctx, 100)) std.process.exit(1);
    }
    const serial = ctx.enter_serial.?;
    if (opts.primary) {
        ac.send(dev, "zwp_primary_selection_device_v1", "set_selection", &.{ .{ .object = src }, .{ .uint = serial } });
    } else {
        ac.send(dev, "wl_data_device", "set_selection", &.{ .{ .object = src }, .{ .uint = serial } });
    }
    ac.destroy(ctx.win.toplevel, "xdg_toplevel");
    ac.destroy(ctx.win.xdg_surface, "xdg_surface");
    ac.destroy(ctx.win.surface, "wl_surface");
    ac.roundtrip(&ctx);
    if (opts.clear) return;
    while (!ctx.cancelled) {
        if (!ac.dispatch(&ctx, -1)) break;
    }
}

pub fn runPaste(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, args: []const []const u8) !void {
    const opts = parse(gpa, args);
    var ctx: Ctx = .{ .opts = opts, .gpa = gpa };
    const c0 = try wl.Client.connect(gpa, env);
    ctx.c = c0;
    c0.start(&ctx);
    ctx.mode = pickMode(c0, opts.proto);

    var c = c0;
    var app_storage: app_mod.App = undefined;
    if (ctx.mode != .seat) {
        const seat = c.mustBind("wl_seat", 1);
        if (ctx.mode == .ext) {
            const mgr = c.mustBind("ext_data_control_manager_v1", 1);
            const dev = c.new("ext_data_control_device_v1");
            c.send(mgr, "ext_data_control_manager_v1", "get_data_device", &.{ .{ .new_id = dev }, .{ .object = seat } });
        } else {
            const mgr = c.mustBind("zwlr_data_control_manager_v1", 2);
            const dev = c.new("zwlr_data_control_device_v1");
            c.send(mgr, "zwlr_data_control_manager_v1", "get_data_device", &.{ .{ .new_id = dev }, .{ .object = seat } });
        }
        c.roundtrip(&ctx);
    } else {
        app_storage = app_mod.App.init(gpa, env, &ctx);
        ctx.app = &app_storage;
        ctx.c = app_storage.c;
        c = ctx.c;
        _ = seatDeviceOn(c, app_storage.seat, opts.primary);
        c.roundtrip(&ctx);
        var pool = wl.Pool.create(c, app_storage.shm, 1, 1, 1, wl.ARGB8888, 0);
        pool.buffers[0].pixels[0] = 0;
        ctx.win = app_mod.Window.create(&app_storage, "wland-fixture paste", "wland-fixture", 1, 1);
        const deadline = wl.nowMs() + 5000;
        var attached = false;
        while (!(ctx.focused and ctx.got_selection)) {
            if (wl.nowMs() > deadline) break;
            if (ctx.win.configured and !attached) {
                c.send(ctx.win.surface, "wl_surface", "attach", &.{ .{ .object = pool.buffers[0].id }, .{ .int = 0 }, .{ .int = 0 } });
                c.send(ctx.win.surface, "wl_surface", "commit", &.{});
                attached = true;
            }
            if (!c.dispatch(&ctx, 100)) std.process.exit(1);
        }
    }
    const offer = ctx.selection orelse {
        wl.writeFd(2, "No selection\n");
        std.process.exit(1);
    };
    const offered = ctx.offer_mimes.get(offer).?.items;
    var mime: []const u8 = if (offered.len > 0) offered[0] else wl.fail("the selection offers no type", .{});
    if (opts.mime_type) |want| {
        var found = false;
        for (offered) |m| if (std.mem.eql(u8, m, want)) {
            mime = m;
            found = true;
            break;
        };
        if (!found) {
            wl.writeFd(2, "No matching type\n");
            std.process.exit(1);
        }
    } else {
        outer: for (text_mimes) |want| for (offered) |m| if (std.mem.eql(u8, m, want)) {
            mime = m;
            break :outer;
        };
    }
    var fds: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) wl.fail("pipe2 failed", .{});
    switch (ctx.mode) {
        .ext => c.sendFds(offer, "ext_data_control_offer_v1", "receive", &.{ .{ .string = mime }, .fd }, &.{fds[1]}),
        .wlr => c.sendFds(offer, "zwlr_data_control_offer_v1", "receive", &.{ .{ .string = mime }, .fd }, &.{fds[1]}),
        .seat => if (opts.primary) {
            c.sendFds(offer, "zwp_primary_selection_offer_v1", "receive", &.{ .{ .string = mime }, .fd }, &.{fds[1]});
        } else {
            c.sendFds(offer, "wl_data_offer", "receive", &.{ .{ .string = mime }, .fd }, &.{fds[1]});
        },
    }
    c.flush();
    _ = linux.close(fds[1]);
    var data: std.ArrayList(u8) = .empty;
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = linux.read(fds[0], &buf, buf.len);
        if (linux.errno(n) == .INTR) continue;
        if (linux.errno(n) != .SUCCESS or n == 0) break;
        try data.appendSlice(gpa, buf[0..n]);
    }
    wl.writeFd(1, data.items);
    if (!opts.no_newline and (data.items.len == 0 or data.items[data.items.len - 1] != '\n')) wl.writeFd(1, "\n");
}
