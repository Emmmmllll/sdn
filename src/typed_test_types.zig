//! A type in another file, to check that `sdn.eval` skips private declarations.

pub const WithPrivate = struct {
    x: u8,

    const hidden: WithPrivate = .{ .x = 0 };
    fn helper(x: u8) WithPrivate {
        return .{ .x = x * 2 };
    }

    pub fn make(x: u8) WithPrivate {
        return helper(x);
    }
};
