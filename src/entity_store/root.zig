const dynamic_array_pages = @import("dynamic_array_pages.zig");
pub const DynamicArrayPages = dynamic_array_pages.DynamicArrayPages;
pub const PageView = dynamic_array_pages.PageView;

pub const ArrayPages = @import("array_pages.zig").ArrayPages;
pub const ComponentRegistry = @import("component_registry.zig").ComponentRegistry;

const entity_manager = @import("entity_manager.zig");
pub const EntityManager = entity_manager.EntityManager;
pub const EntityRecord = entity_manager.EntityRecord;

pub const Archetype = @import("archetype.zig").Archetype;
pub const ArchetypeStore = @import("archetype_store.zig").ArchetypeStore;
pub const ResourceStore = @import("resource_store.zig").ResourceStore;
pub const World = @import("world.zig").World;
pub const WorldCommands = @import("commands.zig").WorldCommands;
pub const WorldResources = @import("world_resources.zig").WorldResources;

test {
    _ = @import("dynamic_array_pages.zig");
    _ = @import("array_pages.zig");
    _ = @import("component_registry.zig");
    _ = @import("entity_manager.zig");
    _ = @import("archetype.zig");
    _ = @import("archetype_store.zig");
    _ = @import("resource_store.zig");
    _ = @import("world.zig");
    _ = @import("commands.zig");
    _ = @import("world_resources.zig");
}
