//! EGL / OpenGL ES 2.0 renderer used by the DRM backend.
//!
//! Creates an EGL display/context for a GBM device + GBM surface, uploads
//! wl_shm client buffers as GL textures and draws them as textured quads.
const std = @import("std");
const c = @import("c");
const log = @import("../core/log.zig");
const software = @import("software.zig");
const egl_config = @import("egl_config.zig");

const vertex_src =
    \\attribute vec2 a_pos;
    \\attribute vec2 a_uv;
    \\varying vec2 v_uv;
    \\void main() {
    \\    v_uv = a_uv;
    \\    gl_Position = vec4(a_pos, 0.0, 1.0);
    \\}
;

const fragment_src =
    \\precision mediump float;
    \\varying vec2 v_uv;
    \\uniform sampler2D u_tex;
    \\uniform vec4 u_color;
    \\uniform float u_use_tex;
    \\void main() {
    \\    if (u_use_tex > 0.5) {
    \\        gl_FragColor = texture2D(u_tex, v_uv);
    \\    } else {
    \\        gl_FragColor = u_color;
    \\    }
    \\}
;

pub const GlesRenderer = struct {
    display: c.EGLDisplay,
    context: c.EGLContext,
    surface: c.EGLSurface,
    config: c.EGLConfig,
    program: c.GLuint = 0,
    a_pos: c.GLint = -1,
    a_uv: c.GLint = -1,
    u_tex: c.GLint = -1,
    u_color: c.GLint = -1,
    u_use_tex: c.GLint = -1,
    width: i32,
    height: i32,
    /// GBM format the EGL config was matched against.
    gbm_format: u32 = egl_config.format_xrgb8888,

    pub const InitError = error{ EglDisplay, EglInitialize, EglConfig, EglContext, EglSurface, Shader };

    /// `native_display` is a `struct gbm_device *`; `native_window` a `struct gbm_surface *`
    /// created with `gbm_format`.
    pub fn init(native_display: ?*anyopaque, native_window: ?*anyopaque, width: i32, height: i32, gbm_format: u32) InitError!GlesRenderer {
        var dpy = c.eglGetPlatformDisplay(c.EGL_PLATFORM_GBM_KHR, native_display, null);
        if (dpy == c.EGL_NO_DISPLAY) {
            log.warn("EGL: eglGetPlatformDisplay(GBM) failed (egl error 0x{x}); trying eglGetDisplay", .{@as(u32, @bitCast(c.eglGetError()))});
            dpy = c.eglGetDisplay(@ptrCast(native_display));
        }
        if (dpy == c.EGL_NO_DISPLAY) {
            log.err("EGL: no display (egl error 0x{x})", .{@as(u32, @bitCast(c.eglGetError()))});
            return error.EglDisplay;
        }
        var major: c.EGLint = 0;
        var minor: c.EGLint = 0;
        if (c.eglInitialize(dpy, &major, &minor) == 0) {
            log.err("EGL: eglInitialize failed (egl error 0x{x})", .{@as(u32, @bitCast(c.eglGetError()))});
            return error.EglInitialize;
        }
        _ = c.eglBindAPI(c.EGL_OPENGL_ES_API);
        const attribs = [_]c.EGLint{
            c.EGL_SURFACE_TYPE,    c.EGL_WINDOW_BIT,
            c.EGL_RED_SIZE,        8,
            c.EGL_GREEN_SIZE,      8,
            c.EGL_BLUE_SIZE,       8,
            c.EGL_RENDERABLE_TYPE, c.EGL_OPENGL_ES2_BIT,
            c.EGL_NONE,
        };
        var total: c.EGLint = 0;
        if (c.eglChooseConfig(dpy, &attribs, null, 0, &total) == 0 or total < 1) {
            log.err("EGL: no window configs (egl error 0x{x})", .{@as(u32, @bitCast(c.eglGetError()))});
            return error.EglConfig;
        }
        var configs: [256]c.EGLConfig = undefined;
        const want: c.EGLint = @min(total, @as(c.EGLint, configs.len));
        var n: c.EGLint = 0;
        if (c.eglChooseConfig(dpy, &attribs, &configs, want, &n) == 0 or n < 1) {
            log.err("EGL: eglChooseConfig failed (egl error 0x{x})", .{@as(u32, @bitCast(c.eglGetError()))});
            return error.EglConfig;
        }
        var visuals: [256]u32 = undefined;
        var i: usize = 0;
        while (i < @as(usize, @intCast(n))) : (i += 1) {
            var v: c.EGLint = 0;
            _ = c.eglGetConfigAttrib(dpy, configs[i], c.EGL_NATIVE_VISUAL_ID, &v);
            visuals[i] = @bitCast(v);
        }
        const count: usize = @intCast(n);
        log.info("EGL {d}.{d}: {d} window configs; GBM format {s} (0x{x})", .{ major, minor, n, egl_config.formatName(gbm_format), gbm_format });
        const idx = egl_config.findConfigForFormat(visuals[0..count], gbm_format) orelse {
            var j: usize = 0;
            while (j < count) : (j += 1) log.info("EGL: config {d} native visual 0x{x}", .{ j, visuals[j] });
            log.warn("EGL: no config with EGL_NATIVE_VISUAL_ID == GBM format {s} (0x{x})", .{ egl_config.formatName(gbm_format), gbm_format });
            return error.EglConfig;
        };
        const config = configs[idx];
        log.info("EGL: chose config {d} with EGL_NATIVE_VISUAL_ID 0x{x} for GBM format {s}", .{ idx, visuals[idx], egl_config.formatName(gbm_format) });
        const ctx_attribs = [_]c.EGLint{ c.EGL_CONTEXT_CLIENT_VERSION, 2, c.EGL_NONE };
        const ctx = c.eglCreateContext(dpy, config, c.EGL_NO_CONTEXT, &ctx_attribs);
        if (ctx == c.EGL_NO_CONTEXT) {
            log.err("EGL: eglCreateContext failed (egl error 0x{x})", .{@as(u32, @bitCast(c.eglGetError()))});
            return error.EglContext;
        }
        const surf = createWindowSurface(dpy, config, native_window) orelse {
            _ = c.eglDestroyContext(dpy, ctx);
            return error.EglSurface;
        };
        var self = GlesRenderer{ .display = dpy, .context = ctx, .surface = surf, .config = config, .width = width, .height = height, .gbm_format = gbm_format };
        if (c.eglMakeCurrent(dpy, surf, surf, ctx) == 0) {
            log.err("EGL: eglMakeCurrent failed (egl error 0x{x})", .{@as(u32, @bitCast(c.eglGetError()))});
            return error.EglContext;
        }
        try self.buildProgram();
        log.info("EGL {d}.{d} initialised, GL_RENDERER={s}", .{ major, minor, glString(c.GL_RENDERER) });
        return self;
    }

    /// Create an EGL window surface for another GBM surface with the chosen config.
    pub fn createSurfaceFor(self: *GlesRenderer, native_window: ?*anyopaque) ?c.EGLSurface {
        return createWindowSurface(self.display, self.config, native_window);
    }

    fn glString(name: c.GLenum) []const u8 {
        const s = c.glGetString(name) orelse return "unknown";
        return std.mem.span(@as([*:0]const u8, @ptrCast(s)));
    }

    fn compile(kind: c.GLenum, src: [*:0]const u8) InitError!c.GLuint {
        const sh = c.glCreateShader(kind);
        const ptrs = [_][*c]const c.GLchar{src};
        c.glShaderSource(sh, 1, &ptrs, null);
        c.glCompileShader(sh);
        var ok: c.GLint = 0;
        c.glGetShaderiv(sh, c.GL_COMPILE_STATUS, &ok);
        if (ok == 0) {
            var buf: [512]u8 = undefined;
            c.glGetShaderInfoLog(sh, buf.len, null, &buf);
            log.err("shader compile failed: {s}", .{std.mem.sliceTo(&buf, 0)});
            return error.Shader;
        }
        return sh;
    }

    fn buildProgram(self: *GlesRenderer) InitError!void {
        const vs = try compile(c.GL_VERTEX_SHADER, vertex_src);
        const fs = try compile(c.GL_FRAGMENT_SHADER, fragment_src);
        const p = c.glCreateProgram();
        c.glAttachShader(p, vs);
        c.glAttachShader(p, fs);
        c.glLinkProgram(p);
        var ok: c.GLint = 0;
        c.glGetProgramiv(p, c.GL_LINK_STATUS, &ok);
        c.glDeleteShader(vs);
        c.glDeleteShader(fs);
        if (ok == 0) return error.Shader;
        self.program = p;
        self.a_pos = c.glGetAttribLocation(p, "a_pos");
        self.a_uv = c.glGetAttribLocation(p, "a_uv");
        self.u_tex = c.glGetUniformLocation(p, "u_tex");
        self.u_color = c.glGetUniformLocation(p, "u_color");
        self.u_use_tex = c.glGetUniformLocation(p, "u_use_tex");
    }

    pub fn deinit(self: *GlesRenderer) void {
        _ = c.eglMakeCurrent(self.display, c.EGL_NO_SURFACE, c.EGL_NO_SURFACE, c.EGL_NO_CONTEXT);
        _ = c.eglDestroySurface(self.display, self.surface);
        _ = c.eglDestroyContext(self.display, self.context);
        _ = c.eglTerminate(self.display);
    }

    pub fn makeCurrent(self: *GlesRenderer) void {
        _ = c.eglMakeCurrent(self.display, self.surface, self.surface, self.context);
    }

    pub fn begin(self: *GlesRenderer, background: u32) void {
        self.makeCurrent();
        c.glViewport(0, 0, self.width, self.height);
        c.glClearColor(
            @as(f32, @floatFromInt((background >> 16) & 0xff)) / 255.0,
            @as(f32, @floatFromInt((background >> 8) & 0xff)) / 255.0,
            @as(f32, @floatFromInt(background & 0xff)) / 255.0,
            1.0,
        );
        c.glClear(c.GL_COLOR_BUFFER_BIT);
        c.glUseProgram(self.program);
        c.glEnable(c.GL_BLEND);
        c.glBlendFunc(c.GL_ONE, c.GL_ONE_MINUS_SRC_ALPHA);
    }

    fn quad(self: *GlesRenderer, x: i32, y: i32, w: i32, h: i32) void {
        const fw: f32 = @floatFromInt(self.width);
        const fh: f32 = @floatFromInt(self.height);
        const x0 = @as(f32, @floatFromInt(x)) / fw * 2.0 - 1.0;
        const x1 = @as(f32, @floatFromInt(x + w)) / fw * 2.0 - 1.0;
        // GL origin is bottom-left; our coordinates are top-left.
        const y0 = 1.0 - @as(f32, @floatFromInt(y)) / fh * 2.0;
        const y1 = 1.0 - @as(f32, @floatFromInt(y + h)) / fh * 2.0;
        const verts = [_]f32{
            x0, y0, 0, 0,
            x1, y0, 1, 0,
            x0, y1, 0, 1,
            x1, y1, 1, 1,
        };
        const pos: c.GLuint = @intCast(self.a_pos);
        const uv: c.GLuint = @intCast(self.a_uv);
        c.glEnableVertexAttribArray(pos);
        c.glEnableVertexAttribArray(uv);
        c.glVertexAttribPointer(pos, 2, c.GL_FLOAT, 0, 16, &verts);
        c.glVertexAttribPointer(uv, 2, c.GL_FLOAT, 0, 16, @as([*]const f32, &verts) + 2);
        c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, 4);
    }

    pub fn drawRect(self: *GlesRenderer, x: i32, y: i32, w: i32, h: i32, argb: u32) void {
        c.glUniform1f(self.u_use_tex, 0.0);
        c.glUniform4f(
            self.u_color,
            @as(f32, @floatFromInt((argb >> 16) & 0xff)) / 255.0,
            @as(f32, @floatFromInt((argb >> 8) & 0xff)) / 255.0,
            @as(f32, @floatFromInt(argb & 0xff)) / 255.0,
            1.0,
        );
        self.quad(x, y, w, h);
    }

    pub fn createTexture() c.GLuint {
        var t: c.GLuint = 0;
        c.glGenTextures(1, &t);
        c.glBindTexture(c.GL_TEXTURE_2D, t);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);
        return t;
    }

    pub fn destroyTexture(t: c.GLuint) void {
        var tt = t;
        c.glDeleteTextures(1, &tt);
    }

    /// Upload a wl_shm buffer (BGRA byte order == GL_BGRA_EXT).
    pub fn uploadShm(texture: c.GLuint, src: software.Source) void {
        c.glBindTexture(c.GL_TEXTURE_2D, texture);
        c.glPixelStorei(c.GL_UNPACK_ALIGNMENT, 4);
        if (src.stride == src.width * 4) {
            c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGBA, src.width, src.height, 0, c.GL_BGRA_EXT, c.GL_UNSIGNED_BYTE, src.data);
        } else {
            c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGBA, src.width, src.height, 0, c.GL_BGRA_EXT, c.GL_UNSIGNED_BYTE, null);
            var y: i32 = 0;
            while (y < src.height) : (y += 1) {
                const row = src.data + @as(usize, @intCast(y * src.stride));
                c.glTexSubImage2D(c.GL_TEXTURE_2D, 0, 0, y, src.width, 1, c.GL_BGRA_EXT, c.GL_UNSIGNED_BYTE, row);
            }
        }
    }

    pub fn drawTexture(self: *GlesRenderer, texture: c.GLuint, x: i32, y: i32, w: i32, h: i32) void {
        c.glActiveTexture(c.GL_TEXTURE0);
        c.glBindTexture(c.GL_TEXTURE_2D, texture);
        c.glUniform1i(self.u_tex, 0);
        c.glUniform1f(self.u_use_tex, 1.0);
        self.quad(x, y, w, h);
    }

    pub fn swap(self: *GlesRenderer) bool {
        return c.eglSwapBuffers(self.display, self.surface) != 0;
    }
};

/// Prefer EGL 1.5 eglCreatePlatformWindowSurface (GBM surfaces must be passed
/// as pointers, which the legacy entry point does not guarantee on every
/// platform), falling back to eglCreateWindowSurface.
fn createWindowSurface(dpy: c.EGLDisplay, config: c.EGLConfig, native_window: ?*anyopaque) ?c.EGLSurface {
    const surf = c.eglCreatePlatformWindowSurface(dpy, config, native_window, null);
    if (surf != c.EGL_NO_SURFACE) return surf;
    const e1: u32 = @bitCast(c.eglGetError());
    const legacy = c.eglCreateWindowSurface(dpy, config, native_window, null);
    if (legacy != c.EGL_NO_SURFACE) {
        log.info("EGL: eglCreatePlatformWindowSurface failed (0x{x}); eglCreateWindowSurface succeeded", .{e1});
        return legacy;
    }
    const e2: u32 = @bitCast(c.eglGetError());
    log.err("EGL: window surface creation failed: eglCreatePlatformWindowSurface error 0x{x}, eglCreateWindowSurface error 0x{x}", .{ e1, e2 });
    return null;
}
