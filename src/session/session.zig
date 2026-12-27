//! Session modes: --session (normal desktop session hosting AZS) and
//! --greeter (azgd launches `azc --greeter`, which hosts AZG).
//! AZC never performs authentication itself; azgd owns PAM.

pub const Mode = enum {
    session,
    greeter,

    pub fn name(self: Mode) []const u8 {
        return switch (self) {
            .session => "session",
            .greeter => "greeter",
        };
    }
};
