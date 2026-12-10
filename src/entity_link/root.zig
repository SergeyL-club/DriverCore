const link = @import("link.zig");
pub const LinkPolicy = link.LinkPolicy;
pub const EntityLink = link.EntityLink;
pub const LinkAccess = link.LinkAccess;
pub const LinkRule = link.LinkRule;
pub const LinkRules = link.LinkRules;
pub const registerLink = link.registerLink;
pub const deinitRules = link.deinitRules;
pub const setLink = link.setLink;
pub const getLiveTarget = link.getLiveTarget;
pub const clearLink = link.clearLink;
pub const cleanupDeadTargets = link.cleanupDeadTargets;

test {
    _ = @import("link.zig");
}
