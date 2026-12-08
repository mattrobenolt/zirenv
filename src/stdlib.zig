//! The bash functions an `.envrc` can call.
//!
//! Embedded, not fetched: printing them from a second process is one of the
//! five processes direnv spends on an activation.

pub const text: []const u8 = @embedFile("stdlib.sh");
