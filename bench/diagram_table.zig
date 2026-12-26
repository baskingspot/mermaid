//! One row per Mermaid diagram kind: its `detect.Kind`, the stable row name,
//! and its module for phase benchmarks. Adding a kind for benchmark coverage
//! is one entry here; rows for modules without `parse`/`layout` skip
//! themselves, and render rows skip `error.UnsupportedDiagram`.

const mermaid = @import("mermaid");

pub const Diagram = struct {
    kind: mermaid.detect.Kind,
    name: []const u8,
    mod: type,
};

pub const all = [_]Diagram{
    .{ .kind = .agentflow, .name = "agentflow", .mod = mermaid.diagrams.agentflow },
    .{
        .kind = .architecture,
        .name = "architecture",
        .mod = mermaid.diagrams.architecture,
    },
    .{ .kind = .block, .name = "block", .mod = mermaid.diagrams.block },
    .{ .kind = .c4, .name = "c4", .mod = mermaid.diagrams.c4 },
    .{ .kind = .class, .name = "class", .mod = mermaid.diagrams.class },
    .{ .kind = .cynefin, .name = "cynefin", .mod = mermaid.diagrams.cynefin },
    .{ .kind = .er, .name = "er", .mod = mermaid.diagrams.er },
    .{
        .kind = .eventmodeling,
        .name = "eventmodeling",
        .mod = mermaid.diagrams.eventmodeling,
    },
    .{ .kind = .flowchart, .name = "flowchart", .mod = mermaid.diagrams.flowchart },
    .{ .kind = .gantt, .name = "gantt", .mod = mermaid.diagrams.gantt },
    .{ .kind = .git, .name = "git", .mod = mermaid.diagrams.git },
    .{ .kind = .info, .name = "info", .mod = mermaid.diagrams.info },
    .{ .kind = .ishikawa, .name = "ishikawa", .mod = mermaid.diagrams.ishikawa },
    .{ .kind = .journey, .name = "journey", .mod = mermaid.diagrams.journey },
    .{ .kind = .kanban, .name = "kanban", .mod = mermaid.diagrams.kanban },
    .{ .kind = .mindmap, .name = "mindmap", .mod = mermaid.diagrams.mindmap },
    .{ .kind = .packet, .name = "packet", .mod = mermaid.diagrams.packet },
    .{ .kind = .pie, .name = "pie", .mod = mermaid.diagrams.pie },
    .{ .kind = .quadrant, .name = "quadrant", .mod = mermaid.diagrams.quadrant },
    .{ .kind = .radar, .name = "radar", .mod = mermaid.diagrams.radar },
    .{ .kind = .railroad, .name = "railroad", .mod = mermaid.diagrams.railroad },
    .{ .kind = .requirement, .name = "requirement", .mod = mermaid.diagrams.requirement },
    .{ .kind = .sankey, .name = "sankey", .mod = mermaid.diagrams.sankey },
    .{ .kind = .sequence, .name = "sequence", .mod = mermaid.diagrams.sequence },
    .{ .kind = .state, .name = "state", .mod = mermaid.diagrams.state },
    .{ .kind = .swimlane, .name = "swimlane", .mod = mermaid.diagrams.swimlane },
    .{ .kind = .timeline, .name = "timeline", .mod = mermaid.diagrams.timeline },
    .{ .kind = .treemap, .name = "treemap", .mod = mermaid.diagrams.treemap },
    .{ .kind = .treeview, .name = "treeview", .mod = mermaid.diagrams.treeview },
    .{ .kind = .usecase, .name = "usecase", .mod = mermaid.diagrams.usecase },
    .{ .kind = .venn, .name = "venn", .mod = mermaid.diagrams.venn },
    .{ .kind = .wardley, .name = "wardley", .mod = mermaid.diagrams.wardley },
    .{ .kind = .xychart, .name = "xychart", .mod = mermaid.diagrams.xychart },
};
